//==============================================================================
// rx_mac_core
//
// Receives Ethernet frames from the PHY and streams their payload downstream.
//
// It turns the RGMII double data rate pins into one byte per clock, removes the
// preamble and the 14 byte L2 header, and passes the payload on as it arrives
// (cut-through). The CRC-32 is computed on the fly. Frames whose EtherType is
// not ETHERTYPE_ACCEPT are dropped, and a frame too short to carry a payload byte
// (a runt) is dropped with no output.
//
// The logic relies on three rules.
//   The last 4 bytes of a frame are the FCS. A 5 byte window delays the data so
//   the FCS never reaches m_axis_tdata.
//   A frame is bad if its CRC residue is wrong or the PHY flagged RXER during it.
//   RXER only counts while RXDV is high. Otherwise it is carrier extension.
//
// The state machine looks for the preamble and the start frame delimiter, then
// skips the header and streams. A frame ends when RXDV drops. The verdict goes
// out on the tlast beat as m_axis_tuser, 1 for a bad frame and 0 on every other
// beat.
//
// Clock is rgmii_rx_clk, 125 MHz from the PHY. There is no back-pressure.
// A byte reaches m_axis_tdata 6 cycles after the pins, 1 in the DDR stage and 5 in the window.
// See setup/README.md, "Ethernet pin timing".
//==============================================================================

module rx_mac_core
  import ct_pkg::*;
#(
  // EtherType filter. When enabled, only frames whose EtherType (header bytes 12 and 13)
  // is ETHERTYPE_ACCEPT are forwarded. The rest are dropped with no output.
  parameter bit          ETHERTYPE_FILTER_EN = 1'b1,
  parameter logic [15:0] ETHERTYPE_ACCEPT    = 16'h0800,  // IPv4, the only consumer is the market data parser

  // Delay of each RX input in IDELAYE2 taps, 0 to 31, 78 ps a tap. Synthesis only.
  parameter int          RX_IDELAY_TAPS      = 11
)
(
  // RGMII from the PHY
  input  logic       rgmii_rx_clk_io,  // clock for the IDDRs, from a fast I/O buffer
  input  logic       rgmii_rx_clk,     // clock for the logic, from a global buffer
  input  logic       rgmii_rst_n,
  input  logic [3:0] rgmii_rxd,        // DDR data
  input  logic       rgmii_rx_ctl,     // DDR control, RXDV on rising and RXDV^RXER on falling

  // AXI-Stream master to the RX CDC FIFO, with no tready because the PHY cannot be stopped
  output logic [7:0] m_axis_tdata,
  output logic       m_axis_tvalid,
  output logic       m_axis_tlast,
  output logic       m_axis_tuser      // 1 on the tlast beat of a bad frame, else 0
);

  // Frame format
  localparam logic [7:0]  PREAMBLE_BYTE        = 8'h55;  // preamble byte
  localparam logic [7:0]  SFD_BYTE             = 8'hD5;  // start frame delimiter byte
  localparam logic [4:0]  ETHERTYPE_SEEN_COUNT = 5'd14;  // header_count_q, EtherType in the window
  localparam int          STREAM_START_COUNT   = 18;     // header_count_q, last before streaming

  // CRC-32
  localparam logic [31:0] CRC_INIT             = 32'hFFFFFFFF;  // CRC register start value
  localparam logic [31:0] CRC_GOOD_RESIDUE     = 32'hDEBB20E3;  // CRC register after a good frame

  // DDR to SDR, one byte plus its control bits per clock
  logic [7:0] sdr_data;
  logic       sdr_data_valid;  // RXDV
  logic       sdr_error;       // RXDV ^ RXER

  logic phy_error;  // RXER on a byte of the frame, see in_frame

  // The IDDRs are only in the SYNTHESIS branch. The other branch behaves the same,
  // so the rest of the MAC runs in simulation without the vendor libraries.
`ifdef SYNTHESIS
  // Every RX input has a fixed IDELAYE2, because the BUFIO clock reaches the IDDRs later
  // than the data and hold would fail. The IDELAYCTRL is in commontrader_top.
  logic [4:0] rx_pin;          // {rx_ctl, rxd[3:0]} straight from the pads
  logic [4:0] rx_pin_delayed;  // the same, after the IDELAYE2s
  logic [3:0] rxd_delayed;
  logic       rx_ctl_delayed;

  assign rx_pin         = {rgmii_rx_ctl, rgmii_rxd};
  assign rxd_delayed    = rx_pin_delayed[3:0];
  assign rx_ctl_delayed = rx_pin_delayed[4];

  localparam int RX_IDELAY_VALUE = (RX_IDELAY_TAPS < 0)  ? 0  :
                                   (RX_IDELAY_TAPS > 31) ? 31 : RX_IDELAY_TAPS;

  genvar pin;

  generate
    for (pin = 0; pin < 5; pin = pin + 1) begin : RGMII_RX_IDELAY
      IDELAYE2 #(
        .IDELAY_TYPE           ("FIXED"),
        .IDELAY_VALUE          (RX_IDELAY_VALUE),
        .DELAY_SRC             ("IDATAIN"),
        .HIGH_PERFORMANCE_MODE ("TRUE"),
        .REFCLK_FREQUENCY      (200.0),
        .SIGNAL_PATTERN        ("DATA"),
        .CINVCTRL_SEL          ("FALSE"),
        .PIPE_SEL              ("FALSE")
      ) u_idelay (
        .IDATAIN     (rx_pin[pin]),
        .DATAOUT     (rx_pin_delayed[pin]),
        .DATAIN      (1'b0),
        .C           (1'b0),
        .CE          (1'b0),
        .INC         (1'b0),
        .LD          (1'b0),
        .LDPIPEEN    (1'b0),
        .REGRST      (1'b0),
        .CINVCTRL    (1'b0),
        .CNTVALUEIN  (5'd0),
        .CNTVALUEOUT ()
      );
    end
  endgenerate

  // Data IDDRs, low nibble on the rising edge and high nibble on the falling edge. R is tied
  // off. The flops they feed reset, and a reset on R would add a recovery check across clock trees.
  generate
    for (pin = 0; pin < 4; pin = pin + 1) begin : RGMII_RX_DATA
      IDDR #(
        .DDR_CLK_EDGE ("SAME_EDGE_PIPELINED"),
        .SRTYPE       ("ASYNC")
      ) IDDR_inst (
        .Q1 (sdr_data[pin]),
        .Q2 (sdr_data[pin+4]),
        .C  (rgmii_rx_clk_io),
        .CE (1'b1),
        .D  (rxd_delayed[pin]),
        .R  (1'b0),
        .S  (1'b0)
      );
    end
  endgenerate

  // Control IDDR, RXDV on the rising edge and RXDV^RXER on the falling edge
  IDDR #(
    .DDR_CLK_EDGE ("SAME_EDGE_PIPELINED"),
    .SRTYPE       ("ASYNC")
  ) IDDR_CTRL (
    .Q1 (sdr_data_valid),
    .Q2 (sdr_error),
    .C  (rgmii_rx_clk_io),
    .CE (1'b1),
    .D  (rx_ctl_delayed),
    .R  (1'b0),
    .S  (1'b0)
  );

`else
  // Behaves like an IDDR in SAME_EDGE_PIPELINED mode. The rising edge nibble and
  // the falling edge nibble that follows it come out together one cycle later.
  logic [3:0] rx_nibble_rise_q;  // low nibble
  logic [3:0] rx_nibble_fall_q;  // high nibble
  logic       rx_ctl_rise_q;
  logic       rx_ctl_fall_q;

  always_ff @(posedge rgmii_rx_clk or negedge rgmii_rst_n) begin
    if (!rgmii_rst_n) begin
      rx_nibble_rise_q <= 4'h0;
      rx_ctl_rise_q    <= 1'b0;
    end else begin
      rx_nibble_rise_q <= rgmii_rxd;
      rx_ctl_rise_q    <= rgmii_rx_ctl;
    end
  end

  always_ff @(negedge rgmii_rx_clk or negedge rgmii_rst_n) begin
    if (!rgmii_rst_n) begin
      rx_nibble_fall_q <= 4'h0;
      rx_ctl_fall_q    <= 1'b0;
    end else begin
      rx_nibble_fall_q <= rgmii_rxd;
      rx_ctl_fall_q    <= rgmii_rx_ctl;
    end
  end

  always_ff @(posedge rgmii_rx_clk or negedge rgmii_rst_n) begin
    if (!rgmii_rst_n) begin
      sdr_data       <= 8'h00;
      sdr_data_valid <= 1'b0;
      sdr_error      <= 1'b0;
    end else begin
      sdr_data       <= {rx_nibble_fall_q, rx_nibble_rise_q};
      sdr_data_valid <= rx_ctl_rise_q;
      sdr_error      <= rx_ctl_fall_q;
    end
  end
`endif

  // State and next state, one state per part of a frame
  enum {
    IDLE,            // wait for a preamble byte
    PREAMBLE_SYNC,   // wait for the start frame delimiter
    STRIP_HEADER,    // skip the header and fill the window
    STREAM_PAYLOAD,  // send the window's oldest byte, tlast when RXDV drops
    DROP_FCS,        // the frame ended, the window still holds the FCS
    DROP_FRAME       // wrong EtherType, wait for RXDV to drop
  } state, state_d;

  logic [4:0][7:0] window_q;        // last 5 valid bytes, window_q[4] is the oldest
  logic [4:0]      header_count_q;  // valid bytes in STRIP_HEADER, the 14 header bytes and the 5 window fill

  // RXER only counts while a frame is being received. With RXDV low it is
  // carrier extension or a false carrier and not an error.
  logic in_frame;

  assign in_frame  = sdr_data_valid && (state == STRIP_HEADER || state == STREAM_PAYLOAD);
  // Excluded from expression coverage, in_frame needs sdr_data_valid, so data valid low with the error bit high cannot happen here
  // verilator coverage_off
  assign phy_error = in_frame && (sdr_data_valid ^ sdr_error);
  // verilator coverage_on

  logic rxer_seen_q;  // RXER seen in this frame, cleared while hunting for the next preamble
  logic frame_bad;    // frame verdict, set at the end of the file

  always_ff @(posedge rgmii_rx_clk or negedge rgmii_rst_n) begin : Rxer_Sticky
    if (~rgmii_rst_n) begin
      rxer_seen_q <= 1'b0;
    end else if (state == IDLE || state == PREAMBLE_SYNC) begin
      rxer_seen_q <= 1'b0;
    end else if (phy_error) begin
      rxer_seen_q <= 1'b1;
    end
  end

  // EtherType filter. At header_count_q 14, window_q[1] and window_q[0] hold header bytes 12
  // and 13. Registered so the next state logic sees one bit, a cycle later but before STREAM_PAYLOAD.
  logic ethertype_drop_q;  // this frame has a wrong EtherType

  always_ff @(posedge rgmii_rx_clk or negedge rgmii_rst_n) begin : EtherType_Filter
    if (~rgmii_rst_n) begin
      ethertype_drop_q <= 1'b0;
    end else if (state == IDLE || state == PREAMBLE_SYNC) begin
      ethertype_drop_q <= 1'b0;
    end else if (state == STRIP_HEADER && sdr_data_valid
               && header_count_q == ETHERTYPE_SEEN_COUNT) begin
      // Excluded from expression coverage, ETHERTYPE_FILTER_EN is a parameter that no instance sets to 0
      // verilator coverage_off
      ethertype_drop_q <= ETHERTYPE_FILTER_EN && ({window_q[1], window_q[0]} != ETHERTYPE_ACCEPT);
      // verilator coverage_on
    end
  end

  // State register and header byte counter
  always_ff @(posedge rgmii_rx_clk or negedge rgmii_rst_n) begin : State_Transitions
    if (rgmii_rst_n == 0) begin
      state          <= IDLE;
      header_count_q <= 0;
    end else begin
      state <= state_d;
      if (state == STRIP_HEADER && sdr_data_valid) begin
        header_count_q <= header_count_q + 1;
      end else begin
        header_count_q <= 0;
      end
    end
  end

  // Next state logic
  always_comb begin : State_Decoder
    case (state)

      IDLE: begin
        // Preamble bytes only count while RXDV is high
        if (sdr_data_valid && sdr_data == PREAMBLE_BYTE) begin
          state_d = PREAMBLE_SYNC;
        end else begin
          state_d = IDLE;
        end
      end

      PREAMBLE_SYNC: begin
        if (sdr_data_valid && sdr_data == SFD_BYTE) begin
          state_d = STRIP_HEADER;
        end else if (sdr_data_valid && sdr_data == PREAMBLE_BYTE) begin
          state_d = PREAMBLE_SYNC;
        end else begin
          state_d = IDLE;
        end
      end

      STRIP_HEADER: begin
        if (!sdr_data_valid) begin
          state_d = IDLE;  // a runt, too short to carry a payload byte
        end else if (ethertype_drop_q) begin
          state_d = DROP_FRAME;
        end else if (32'(header_count_q) < STREAM_START_COUNT) begin
          state_d = STRIP_HEADER;  // 19 valid bytes, the 14 header bytes and the 5 window fill
        end else begin
          state_d = STREAM_PAYLOAD;
        end
      end

      STREAM_PAYLOAD: begin
        if (sdr_data_valid == 0) begin
          state_d = DROP_FCS;
        end else begin
          state_d = STREAM_PAYLOAD;
        end
      end

      DROP_FCS: begin
        state_d = IDLE;
      end

      DROP_FRAME: begin
        if (sdr_data_valid == 0) begin
          state_d = IDLE;
        end else begin
          state_d = DROP_FRAME;
        end
      end

      // Unused encodings go to IDLE, which also keeps state_d from becoming a latch
      // verilator coverage_off
      default: state_d = IDLE;
      // verilator coverage_on
    endcase
  end

  // Output logic. The window's oldest byte is sent so the FCS stays inside it.
  always_comb begin : Output_Decoder
    case (state)
      STREAM_PAYLOAD: begin
        m_axis_tvalid = 1;
        if (sdr_data_valid == 1) begin
          m_axis_tlast = 0;
          m_axis_tuser = 0;
        end else begin
          m_axis_tlast = 1;
          m_axis_tuser = frame_bad;
        end
        m_axis_tdata = window_q[4];
      end

      default: begin
        m_axis_tvalid = 0;
        m_axis_tlast  = 0;
        m_axis_tuser  = 0;
        m_axis_tdata  = 8'h00;
      end
    endcase
  end

  always_ff @(posedge rgmii_rx_clk or negedge rgmii_rst_n) begin : Shift_Register
    if (~rgmii_rst_n) begin
      window_q <= '0;
    end else if (sdr_data_valid) begin
      window_q <= {window_q[3:0], sdr_data};
    end
  end

  // CRC-32 of the IEEE 802.3 polynomial, LSB first
  logic [31:0] crc_q;
  logic [31:0] crc_d;

  crc crc_inst (
    .crcIn  (crc_q),
    .data   (sdr_data),
    .crcOut (crc_d)
  );

  always_ff @(posedge rgmii_rx_clk or negedge rgmii_rst_n) begin
    if (~rgmii_rst_n) begin
      crc_q <= CRC_INIT;
    end else if (state == IDLE || state == PREAMBLE_SYNC) begin
      crc_q <= CRC_INIT;
    end else if (sdr_data_valid) begin
      crc_q <= crc_d;
    end
  end

  // Frame verdict, sent as m_axis_tuser on the tlast beat. The last valid byte
  // is already in crc_q and rxer_seen_q, so the verdict is final on that cycle.
  assign frame_bad = (crc_q != CRC_GOOD_RESIDUE) || rxer_seen_q;

endmodule
