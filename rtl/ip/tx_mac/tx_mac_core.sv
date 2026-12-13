//==============================================================================
// tx_mac_core
//
// Ethernet transmit MAC for RGMII at 125 MHz.
//
// The input starts at IPv4 byte 0, like the RX MAC output. This module adds the Ethernet
// framing, the mirror image of what the RX MAC strips.
//   7 preamble bytes (0x55), SFD (0xD5), destination MAC, source MAC, ethertype, the payload,
//   zero padding up to 60 bytes, the FCS, then 12 bytes of gap.
//
// The logic relies on three rules.
//   The CRC covers the header, payload and padding, not the preamble, SFD or FCS.
//   A frame is at least 64 bytes with the FCS, so header plus payload is padded to 60.
//   The FCS is sent least significant byte first.
//
// The CRC is IEEE 802.3 (polynomial 0xEDB88320, start and final XOR 0xFFFF_FFFF), from
// rtl/rx_mac/crc.sv, shared with rx_mac_core. A DDR stage makes RGMII (ODDR under ifdef
// SYNTHESIS). The forwarded clock is edge aligned, and the PHY's TX delay (JL2121 RGMII-ID
// strap) supplies the centring shift.
//
// Clock is gmii_tx_clk. One byte goes out per cycle. A FIFO underrun in the payload sends
// TX_ER, so the peer drops the frame.
// See TODO.md, "Latency measurement on the board", and setup/README.md, "Ethernet pin timing".
//==============================================================================

module tx_mac_core #(
  parameter logic [47:0] DST_MAC   = 48'h8C_51_09_20_8A_75,
  parameter logic [47:0] SRC_MAC   = 48'h00_0A_35_01_02_03,  // Xilinx OUI
  parameter logic [15:0] ETHERTYPE = 16'h0800                // IPv4
)(
  input  logic       gmii_tx_clk,
  input  logic       rst_n,

  // Payload from the TX CDC FIFO
  input  logic [7:0] s_axis_tdata,
  input  logic       s_axis_tvalid,
  input  logic       s_axis_tlast,
  output logic       s_axis_tready,  // high only in PAYLOAD

  // RGMII to the PHY
  output logic       rgmii_txc,      // forwarded transmit clock
  output logic [3:0] rgmii_txd,      // DDR data
  output logic       rgmii_tx_ctl    // DDR control, TX_EN rising and TX_EN ^ TX_ER falling
);

  // One state per frame part, in transmit order
  typedef enum logic [2:0] {
    IDLE,       // wait for a payload byte in the FIFO, then send the first preamble byte
    PREAMBLE,   // the rest of the preamble, then the SFD
    L2_HEADER,  // destination MAC, source MAC and ethertype, the CRC starts here
    PAYLOAD,    // bytes from the FIFO
    PAD,        // zero fill up to the minimum frame size
    SEND_FCS,   // 4 CRC bytes, least significant first
    IFG         // idle bytes with TX_EN low
  } tx_state_e;

  localparam int PREAMBLE_LEN = 8;   // 7 bytes of 0x55 and the SFD
  localparam int L2_HDR_LEN   = 14;  // destination 6, source 6, ethertype 2
  localparam int MIN_FRAME    = 60;  // minimum header plus payload
  localparam int FCS_LEN      = 4;
  localparam int IFG_LEN      = 12;  // inter-frame gap in byte times

  localparam logic [7:0] PREAMBLE_BYTE = 8'h55;
  localparam logic [7:0] SFD_BYTE      = 8'hD5;

  localparam logic [31:0] CRC_INIT = 32'hFFFF_FFFF;  // CRC start value, all ones

  tx_state_e   state;
  logic [3:0]  preamble_count_q;  // preamble bytes sent
  logic [3:0]  header_count_q;    // L2 header bytes sent
  logic [15:0] frame_count_q;     // bytes sent since the start of the L2 header
  logic [1:0]  fcs_count_q;       // FCS bytes sent
  logic [3:0]  ifg_count_q;       // gap bytes sent

  logic [7:0] gmii_txd;    // GMII byte, registered
  logic       gmii_tx_en;  // GMII transmit enable, registered
  logic       gmii_tx_er;  // GMII transmit error, registered

  logic [31:0] crc_q;  // running CRC, reset to all ones in IDLE
  logic [31:0] crc_d;  // crc_q after the byte on crc_data

  // CRC input. It follows what goes out on gmii_txd, so the CRC covers exactly that.
  logic [7:0] crc_data;
  logic       crc_en;
  logic [7:0] header_byte;  // L2 header byte for header_count_q

  crc u_crc (
    .crcIn  (crc_q),
    .data   (crc_data),
    .crcOut (crc_d)
  );

  always_comb begin
    crc_data = 8'h00;
    crc_en   = 1'b0;
    case (state)
      L2_HEADER: begin
        crc_data = header_byte;
        crc_en   = 1'b1;
      end
      PAYLOAD: begin
        crc_data = s_axis_tvalid ? s_axis_tdata : 8'h00;
        crc_en   = 1'b1;
      end
      PAD: begin
        crc_data = 8'h00;
        crc_en   = 1'b1;
      end
      default: ;  // preamble, SFD and the FCS itself are not covered
    endcase
  end

  always_ff @(posedge gmii_tx_clk or negedge rst_n) begin
    if (!rst_n) begin
      crc_q <= CRC_INIT;
    end else if (state == IDLE) begin
      crc_q <= CRC_INIT;
    end else if (crc_en) begin
      crc_q <= crc_d;
    end
  end

  // L2 header byte select
  always_comb begin
    case (header_count_q)
      4'd0:    header_byte = DST_MAC[47:40];
      4'd1:    header_byte = DST_MAC[39:32];
      4'd2:    header_byte = DST_MAC[31:24];
      4'd3:    header_byte = DST_MAC[23:16];
      4'd4:    header_byte = DST_MAC[15:8];
      4'd5:    header_byte = DST_MAC[7:0];
      4'd6:    header_byte = SRC_MAC[47:40];
      4'd7:    header_byte = SRC_MAC[39:32];
      4'd8:    header_byte = SRC_MAC[31:24];
      4'd9:    header_byte = SRC_MAC[23:16];
      4'd10:   header_byte = SRC_MAC[15:8];
      4'd11:   header_byte = SRC_MAC[7:0];
      4'd12:   header_byte = ETHERTYPE[15:8];
      default: header_byte = ETHERTYPE[7:0];
    endcase
  end

  // FCS byte select, least significant byte first
  logic [31:0] fcs;       // CRC after the final XOR
  logic [7:0]  fcs_byte;  // FCS byte for fcs_count_q

  assign fcs = ~crc_q;

  always_comb begin
    case (fcs_count_q)
      2'd0:    fcs_byte = fcs[7:0];
      2'd1:    fcs_byte = fcs[15:8];
      2'd2:    fcs_byte = fcs[23:16];
      default: fcs_byte = fcs[31:24];
    endcase
  end

  // The state machine
  always_ff @(posedge gmii_tx_clk or negedge rst_n) begin
    if (!rst_n) begin
      state            <= IDLE;
      preamble_count_q <= '0;
      header_count_q   <= '0;
      frame_count_q    <= '0;
      fcs_count_q      <= '0;
      ifg_count_q      <= '0;
      gmii_txd         <= 8'h00;
      gmii_tx_en       <= 1'b0;
      gmii_tx_er       <= 1'b0;
    end else begin
      // Idle by default, a state below drives the frame bytes
      gmii_tx_en <= 1'b0;
      gmii_tx_er <= 1'b0;
      gmii_txd   <= 8'h00;

      case (state)

        IDLE: begin
          frame_count_q  <= '0;
          header_count_q <= '0;
          fcs_count_q    <= '0;
          if (s_axis_tvalid) begin  // a packet is waiting in the FIFO
            gmii_txd         <= PREAMBLE_BYTE;
            gmii_tx_en       <= 1'b1;
            preamble_count_q <= 4'd1;
            state            <= PREAMBLE;
          end
        end

        PREAMBLE: begin
          gmii_tx_en <= 1'b1;
          gmii_txd   <= (preamble_count_q == 4'(PREAMBLE_LEN - 1)) ? SFD_BYTE : PREAMBLE_BYTE;
          if (preamble_count_q == 4'(PREAMBLE_LEN - 1)) begin
            state <= L2_HEADER;
          end
          preamble_count_q <= preamble_count_q + 4'd1;
        end

        L2_HEADER: begin
          gmii_tx_en    <= 1'b1;
          gmii_txd      <= header_byte;
          frame_count_q <= frame_count_q + 16'd1;
          if (header_count_q == 4'(L2_HDR_LEN - 1)) begin
            state <= PAYLOAD;
          end
          header_count_q <= header_count_q + 4'd1;
        end

        // The FIFO fills faster than this drains it, so it cannot run dry once a frame
        // has started. If it does, a 0x00 byte goes out with TX_ER so the peer drops the frame.
        PAYLOAD: begin
          gmii_tx_en    <= 1'b1;
          frame_count_q <= frame_count_q + 16'd1;
          if (s_axis_tvalid) begin
            gmii_txd <= s_axis_tdata;
            if (s_axis_tlast) begin
              state <= (frame_count_q + 16'd1 < 16'(MIN_FRAME)) ? PAD : SEND_FCS;
            end
          end else begin
            gmii_txd   <= 8'h00;  // underrun, corrupt the frame on purpose
            gmii_tx_er <= 1'b1;
          end
        end

        PAD: begin
          gmii_tx_en    <= 1'b1;
          gmii_txd      <= 8'h00;
          frame_count_q <= frame_count_q + 16'd1;
          if (frame_count_q + 16'd1 >= 16'(MIN_FRAME)) begin
            state <= SEND_FCS;
          end
        end

        SEND_FCS: begin
          gmii_tx_en <= 1'b1;
          gmii_txd   <= fcs_byte;
          if (fcs_count_q == 2'(FCS_LEN - 1)) begin
            ifg_count_q <= '0;
            state       <= IFG;
          end
          fcs_count_q <= fcs_count_q + 2'd1;
        end

        IFG: begin
          if (ifg_count_q == 4'(IFG_LEN - 1)) begin
            state <= IDLE;
          end
          ifg_count_q <= ifg_count_q + 4'd1;
        end

        // Unreachable as state 7 is not used
        // verilator coverage_off
        default: state <= IDLE;
        // verilator coverage_on
      endcase
    end
  end

  // Outputs
  assign s_axis_tready = (state == PAYLOAD);

  // GMII to RGMII DDR output stage
`ifdef SYNTHESIS
  genvar bit_idx;
  generate
    for (bit_idx = 0; bit_idx < 4; bit_idx++) begin : g_oddr_data
      ODDR #(
        .DDR_CLK_EDGE ("SAME_EDGE"),
        .INIT         (1'b0),
        .SRTYPE       ("SYNC")
      ) u_oddr (
        .Q  (rgmii_txd[bit_idx]),
        .C  (gmii_tx_clk),
        .CE (1'b1),
        .D1 (gmii_txd[bit_idx]),    // rising edge, low nibble
        .D2 (gmii_txd[bit_idx+4]),  // falling edge, high nibble
        .R  (~rst_n),
        .S  (1'b0)
      );
    end
  endgenerate

  ODDR #(
    .DDR_CLK_EDGE ("SAME_EDGE"),
    .INIT         (1'b0),
    .SRTYPE       ("SYNC")
  ) u_oddr_ctl (
    .Q  (rgmii_tx_ctl),
    .C  (gmii_tx_clk),
    .CE (1'b1),
    .D1 (gmii_tx_en),               // rising edge, TX_EN
    .D2 (gmii_tx_en ^ gmii_tx_er),  // falling edge, TX_EN ^ TX_ER
    .R  (~rst_n),
    .S  (1'b0)
  );

  // Forwarded clock, high on the rising edge and low on the falling edge
  ODDR #(
    .DDR_CLK_EDGE ("SAME_EDGE"),
    .INIT         (1'b0),
    .SRTYPE       ("SYNC")
  ) u_oddr_clk (
    .Q  (rgmii_txc),
    .C  (gmii_tx_clk),
    .CE (1'b1),
    .D1 (1'b1),
    .D2 (1'b0),
    .R  (~rst_n),
    .S  (1'b0)
  );

`else
  // Behavioural DDR so the block simulates without the vendor libraries
  logic [3:0] nibble_rise_q;  // low nibble, sent while the clock is high
  logic [3:0] nibble_fall_q;  // high nibble, sent while the clock is low
  logic       ctl_rise_q;     // TX_EN
  logic       ctl_fall_q;     // TX_EN ^ TX_ER

  always_ff @(posedge gmii_tx_clk or negedge rst_n) begin
    if (!rst_n) begin
      nibble_rise_q <= 4'h0;
      nibble_fall_q <= 4'h0;
      ctl_rise_q    <= 1'b0;
      ctl_fall_q    <= 1'b0;
    end else begin
      nibble_rise_q <= gmii_txd[3:0];
      nibble_fall_q <= gmii_txd[7:4];
      ctl_rise_q    <= gmii_tx_en;
      // Excluded from expression coverage, tx_er is only set while tx_en is high, so tx_en low with tx_er high cannot happen
      // verilator coverage_off
      ctl_fall_q    <= gmii_tx_en ^ gmii_tx_er;
      // verilator coverage_on
    end
  end

  assign rgmii_txd    = gmii_tx_clk ? nibble_rise_q : nibble_fall_q;
  assign rgmii_tx_ctl = gmii_tx_clk ? ctl_rise_q : ctl_fall_q;
  assign rgmii_txc    = gmii_tx_clk;
`endif

endmodule
