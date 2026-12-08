//==============================================================================
// RX MAC Core  (Section 3.1.1)
//
// Ingress point for market data. Converts RGMII DDR to SDR, strips the Ethernet
// preamble/SFD and the 14-byte L2 header, and streams payload bytes downstream
// in cut-through mode. CRC-32 is computed in parallel. rx_error is a registered
// single-cycle pulse, raised once per streamed frame on the cycle after tlast
// (bad CRC residue, or the PHY flagged RXER while the frame was in flight), and
// routed directly to the Risk Gateway. It is never asserted outside a frame.
//
// Frames whose EtherType is not ETHERTYPE_ACCEPT are dropped silently, and
// frames that end inside the L2 header (runts) are discarded with no output.
//
// Runs in the 125 MHz PHY clock domain.
//
//==============================================================================

module rx_mac_core
  import ct_pkg::*;
#(
  // EtherType filter. When enabled, only frames whose EtherType (header bytes
  // 12 and 13) equals ETHERTYPE_ACCEPT are forwarded; every other frame is
  // consumed silently (no tvalid, no tlast, no rx_error). Today the only
  // consumer is the IPv4/UDP market-data parser, so only 0x0800 is accepted.
  parameter bit         ETHERTYPE_FILTER_EN = 1'b1,
  parameter logic [15:0] ETHERTYPE_ACCEPT   = 16'h0800,
  // IDELAYE2 tap count (0-31, 78 ps/tap at the 200 MHz IDELAYCTRL reference)
  // on rgmii_rxd / rgmii_rx_ctl. See "RX input delay" below. Synthesis only.
  parameter int         RX_IDELAY_TAPS      = 8
)
(
  // --- RGMII from PHY (125 MHz domain) --------------------------------------
  input  logic       rgmii_rx_clk_io, // For IDDRs (fast I/O buffer)
  input  logic       rgmii_rx_clk,   // 125 MHz receive clock from PHY (global buffer)
  input  logic       rgmii_rst_n,
  input  logic [3:0] rgmii_rxd,      // DDR data bus
  input  logic       rgmii_rx_ctl,   // DDR control: RXDV on rising, RXDV^RXER on falling

  // --- AXI4-Stream master to RX CDC FIFO ------------------------------------
  // tready is intentionally omitted: the PHY runs at line rate and cannot be
  // back-pressured.
  output logic [7:0] m_axis_tdata,
  output logic       m_axis_tvalid,
  output logic       m_axis_tlast,

  // --- Parallel error flag, routed directly to Pre-Trade Risk Gateway -------
  output logic       rx_error
);

  //--------------------------------------------------------------------------
  // Stage 1: DDR to SDR conversion (IDDR primitives)
  //--------------------------------------------------------------------------
  logic [7:0] sdr_data;
  logic       sdr_data_valid;
  logic       sdr_error;
  logic       phy_error;

  // The IDDR primitives are `ifdef`-guarded with a behavioural equivalent so the
  // whole RX MAC still elaborates without vendor libraries -- the same pattern
  // tx_mac_core uses for its ODDR stage. Everything below the DDR stage is plain
  // RTL and is what the unit and integration testbenches exercise.
`ifdef SYNTHESIS
  //--------------------------------------------------------------------------
  // RX input delay (TIMING, H1 run: RX input hold -1.00 ns).
  //
  // The IDDRs are clocked through BUFIO. At the slow corner that clock reaches
  // the IDDR about 2.0 ns after the pad, while the data takes 1.3 ns, so the
  // capture edge sits late in the JL2121's +-1.2 ns data window and hold fails;
  // setup has +1.74 ns to spare. A fixed IDELAYE2 on every RX input moves the
  // data later by the same amount on all five lines. RX_IDELAY_TAPS is chosen
  // from STA so setup and hold slack are balanced (see the sweep in the H1
  // notes); the IDELAYCTRL that calibrates the taps is in commontrader_top.
  //
  // The IDDR reset pins are tied off. The IDDR only samples the pins; every
  // flop it feeds is reset by rgmii_rst_n, and a reset on R put a recovery arc
  // between the BUFG and BUFIO clock trees (-0.07 ns in the H1 run).
  //--------------------------------------------------------------------------
  logic [4:0] rx_pin;    // {rx_ctl, rxd[3:0]} straight from the pads
  logic [4:0] rx_dly;    // the same, after the IDELAYE2s
  logic [3:0] rxd_dly;
  logic       rx_ctl_dly;
  assign rx_pin     = {rgmii_rx_ctl, rgmii_rxd};
  assign rxd_dly    = rx_dly[3:0];
  assign rx_ctl_dly = rx_dly[4];

  localparam int RX_IDELAY_VALUE = (RX_IDELAY_TAPS < 0)  ? 0  :
                                   (RX_IDELAY_TAPS > 31) ? 31 : RX_IDELAY_TAPS;

  genvar i;
  generate
    for (i = 0; i < 5; i = i + 1) begin: RGMII_RX_IDELAY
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
        .IDATAIN     (rx_pin[i]),
        .DATAOUT     (rx_dly[i]),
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

  // Input Data IDDR
  generate
    for (i = 0; i < 4; i = i + 1) begin: RGMII_RX_DATA
      IDDR #(
        .DDR_CLK_EDGE("SAME_EDGE_PIPELINED"),
        .SRTYPE("ASYNC")
      ) IDDR_inst (
        // Output
        .Q1(sdr_data[i]),
        .Q2(sdr_data[i+4]),
        // Input
        .C(rgmii_rx_clk_io),
        .CE(1'b1),
        .D(rxd_dly[i]),
        .R(1'b0),
        .S(1'b0)
      );
    end
  endgenerate
  // Control Signal IDDR
  IDDR #(
    .DDR_CLK_EDGE("SAME_EDGE_PIPELINED"),
    .SRTYPE("ASYNC")
  ) IDDR_CTRL (
    // Output
    .Q1(sdr_data_valid),
    .Q2(sdr_error),
    // Input
    .C(rgmii_rx_clk_io),
    .CE(1'b1),
    .D(rx_ctl_dly),
    .R(1'b0),
    .S(1'b0)
  );

`else
  //--------------------------------------------------------------------------
  // Behavioural DDR-to-SDR. Mirrors IDDR in SAME_EDGE_PIPELINED mode: the
  // rising-edge nibble and the falling-edge nibble that FOLLOWS it are paired
  // and presented together one full cycle later.
  //
  // RGMII sends the low nibble on the rising edge and the high nibble on the
  // falling edge, which is exactly the ordering tx_mac_core emits.
  //--------------------------------------------------------------------------
  logic [3:0] rx_nib_rise, rx_nib_fall;
  logic       rx_ctl_rise, rx_ctl_fall;

  always_ff @(posedge rgmii_rx_clk or negedge rgmii_rst_n) begin
    if (!rgmii_rst_n) begin
      rx_nib_rise <= 4'h0;
      rx_ctl_rise <= 1'b0;
    end else begin
      rx_nib_rise <= rgmii_rxd;
      rx_ctl_rise <= rgmii_rx_ctl;
    end
  end

  always_ff @(negedge rgmii_rx_clk or negedge rgmii_rst_n) begin
    if (!rgmii_rst_n) begin
      rx_nib_fall <= 4'h0;
      rx_ctl_fall <= 1'b0;
    end else begin
      rx_nib_fall <= rgmii_rxd;
      rx_ctl_fall <= rgmii_rx_ctl;
    end
  end

  always_ff @(posedge rgmii_rx_clk or negedge rgmii_rst_n) begin
    if (!rgmii_rst_n) begin
      sdr_data       <= 8'h00;
      sdr_data_valid <= 1'b0;
      sdr_error      <= 1'b0;
    end else begin
      sdr_data       <= {rx_nib_fall, rx_nib_rise};
      sdr_data_valid <= rx_ctl_rise;
      sdr_error      <= rx_ctl_fall;
    end
  end
`endif

  //--------------------------------------------------------------------------
  // Stage 2: Cut-through FSM
  //--------------------------------------------------------------------------

  enum {IDLE, PREAMBLE_SYNC, STRIP_HEADER, STREAM_PAYLOAD, DROP_FCS, DROP_FRAME} state, next; 
  logic [4:0][7:0] shift_reg; // Sliding Window Shift reg to drop last 4 bytes
  logic [4:0] hdr_cnt;   // counts the 14 header bytes + 5 cycle shift register

  // RGMII encodes RXDV on the rising edge and RXDV ^ RXER on the falling edge,
  // so RXER = sdr_data_valid ^ sdr_error. With RXDV low, RXER=1 is carrier
  // extension / false carrier and is NOT an error, so RXER only counts while a
  // frame is actually being received (valid byte in STRIP_HEADER/STREAM_PAYLOAD).
  logic in_frame;
  assign in_frame  = sdr_data_valid && (state == STRIP_HEADER || state == STREAM_PAYLOAD);
  assign phy_error = in_frame && (sdr_data_valid ^ sdr_error);

  // Per-frame sticky RXER flag, cleared while hunting for the next preamble.
  logic rxer_seen;
  always_ff @(posedge rgmii_rx_clk or negedge rgmii_rst_n) begin : Rxer_Sticky
    if (~rgmii_rst_n) begin
      rxer_seen <= 1'b0;
    end else if (state == IDLE || state == PREAMBLE_SYNC) begin
      rxer_seen <= 1'b0;
    end else if (phy_error) begin
      rxer_seen <= 1'b1;
    end
  end

  // EtherType filter. The decision is registered: while hdr_cnt == 14 the
  // sliding window holds header byte 12 in shift_reg[1] and byte 13 in
  // shift_reg[0] (sdr_data is byte 14), so the 16-bit compare runs on flops and
  // only the 1-bit et_drop feeds the next-state logic, one cycle later
  // (hdr_cnt == 15). Deciding here, before the window has filled, is safe
  // because nothing is emitted until STREAM_PAYLOAD, so an accepted frame still
  // streams from byte 14 exactly as it did without the filter.
  //
  // This is the single place future ingress paths (e.g. an OUCH ingress path)
  // would add further accepted EtherTypes.
  logic et_drop;
  always_ff @(posedge rgmii_rx_clk or negedge rgmii_rst_n) begin : EtherType_Filter
    if (~rgmii_rst_n) begin
      et_drop <= 1'b0;
    end else if (state == IDLE || state == PREAMBLE_SYNC) begin
      et_drop <= 1'b0;
    end else if (state == STRIP_HEADER && sdr_data_valid && hdr_cnt == 5'd14) begin
      et_drop <= ETHERTYPE_FILTER_EN && ({shift_reg[1], shift_reg[0]} != ETHERTYPE_ACCEPT);
    end
  end

  always_ff @ (posedge rgmii_rx_clk or negedge rgmii_rst_n) begin : State_Transitions
    if (rgmii_rst_n == 0) begin
      state <= IDLE; 
      hdr_cnt <= 0; 
    end else begin
      state <= next; 
      if (state == STRIP_HEADER && sdr_data_valid) begin
        hdr_cnt <= hdr_cnt + 1; 
      end else begin
        hdr_cnt <= 0; 
      end
    end
  end

  always_comb begin : State_Decoder
    case (state)

      IDLE: begin
        if (sdr_data == 8'h55) begin
          next = PREAMBLE_SYNC;
        end else begin
          next = IDLE; 
        end
      end

      PREAMBLE_SYNC: begin
        if (sdr_data == 8'hD5) begin
          next = STRIP_HEADER;
        end else if (sdr_data == 8'h55) begin
          next = PREAMBLE_SYNC;
        end else begin
          next = IDLE; 
        end
      end

      STRIP_HEADER: begin
        if (!sdr_data_valid) begin // Frame ended inside the header (runt): discard silently
          next = IDLE;
        end else if (et_drop) begin // EtherType not accepted: consume the rest of the frame
          next = DROP_FRAME;
        end else if (hdr_cnt < 18) begin // Count 19 valid bytes to strip Ethernet header (14 bytes) and 5 cycle shift register
          next = STRIP_HEADER;
        end else begin
          next = STREAM_PAYLOAD;
        end 
        // hdr_cnt is incremented (on valid bytes only) in State_Transitions
      end

      STREAM_PAYLOAD: begin
        if (sdr_data_valid == 0) begin
          next = DROP_FCS;
        end else begin
          next = STREAM_PAYLOAD;
        end
      end

      DROP_FCS: begin
        next = IDLE; 
      end

      // Filtered-out frame: swallow bytes until the PHY drops RXDV.
      DROP_FRAME: begin
        if (sdr_data_valid == 0) begin
          next = IDLE;
        end else begin
          next = DROP_FRAME;
        end
      end

      // Illegal/unused state encodings recover to IDLE. Also makes the case
      // fully specified so 'next' is always assigned -> no inferred latch
      // (fixes Vivado INFER-1 / INFER-2 on this decoder).
      default: next = IDLE;
    endcase
  end

  always_comb begin: Output_Decoder

    case (state)
      STREAM_PAYLOAD: begin
        // Handle Handshake flags
        m_axis_tvalid = 1; 
        if (sdr_data_valid == 1) begin
          m_axis_tlast = 0; 
        end else begin
          m_axis_tlast = 1; 
        end
        // Stream Data into window
        m_axis_tdata = shift_reg[4]; 
      end
      default: begin
        m_axis_tvalid = 0; 
        m_axis_tlast = 0; 
        m_axis_tdata = 8'h00; 
      end
    endcase

  end

  always_ff @ (posedge rgmii_rx_clk or negedge rgmii_rst_n) begin: Shift_Register
    if (~rgmii_rst_n) begin
      shift_reg <= '0; 
    end else if (sdr_data_valid) begin
      shift_reg <= {shift_reg[3:0], sdr_data}; 
    end
  end

  //--------------------------------------------------------------------------
  // Stage 3: Parallel CRC-32 (IEEE 802.3 polynomial)
  //--------------------------------------------------------------------------
  logic [31:0] crc_reg, crc_next;

  crc crc_inst (
    .crcIn (crc_reg),
    .data  (sdr_data),
    .crcOut(crc_next)
  );

  always_ff @(posedge rgmii_rx_clk or negedge rgmii_rst_n) begin
    if (~rgmii_rst_n) begin
      crc_reg <= 32'hFFFFFFFF;
    end else if (state == IDLE || state == PREAMBLE_SYNC) begin
      crc_reg <= 32'hFFFFFFFF;
    end else if (sdr_data_valid) begin
      crc_reg <= crc_next; 
    end
  end
  
  // Differs from design doc since using LSB-first CRC-32 (doc "used" MSB-first which is standard)
  //
  // rx_error is a registered one-cycle pulse. It is evaluated on the cycle that
  // sdr_data_valid drops while streaming (the same cycle m_axis_tlast is
  // asserted) and therefore appears on the following cycle (DROP_FCS). It is
  // high only then: never in idle, never for filtered or runt frames.
  // rxer_seen already includes RXER on the last data byte because that byte was
  // valid on the previous cycle.
  always_ff @(posedge rgmii_rx_clk or negedge rgmii_rst_n) begin : Rx_Error_Pulse
    if (~rgmii_rst_n) begin
      rx_error <= 1'b0;
    end else begin
      rx_error <= (state == STREAM_PAYLOAD) && !sdr_data_valid &&
                  ((crc_reg != 32'hDEBB20E3) || rxer_seen);
    end
  end

endmodule