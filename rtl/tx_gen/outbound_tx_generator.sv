//==============================================================================
// outbound_tx_generator
//
// Turns an approved trade into a frame that carries an OUCH Enter Order over UDP and IPv4.
//
// It is the mirror of the cut-through parser. The parser turns bytes into fields and this
// turns fields into bytes. The frame is the IPv4 header, the UDP header, the 47 byte OUCH 5.0
// Enter Order and a 2 byte latency trailer. It is sent one byte per cycle to the TX CDC FIFO.
// The TX MAC adds the Ethernet header and the FCS.
//
// The logic relies on three rules.
//   Every number is sent big-endian. The chip and OUCH both give prices 4 implied decimals, so
//   the price is only zero-extended to 8 bytes.
//   A frame is started only when the FIFO can hold all of it, as m_axis has no tready and a
//   frame never pauses.
//   The latency is timestamp_now minus the trade timestamp, which the parser stamped on the
//   book update behind the trade. Both come from the same free-running counter.
//
// The frame is not built in a buffer. The fields are latched on accept, and a byte-select
// multiplexer indexed by a byte counter picks the byte to send each cycle. The alpha engine sends
// only new orders, so Enter Order is the only message type. The trade carries no message type.
//
// Clock is core_clk. A frame takes 77 cycles from accept to the last byte, and the output register
// adds one more. A trade that arrives while the FIFO is too full waits in the risk gateway.
// See TODO.md, "Latency trailer is ignored" and "PCIe register file and OUCH ingress".
//==============================================================================

module outbound_tx_generator
  import ct_pkg::*;
(
  input  logic                   core_clk,
  input  logic                   core_rst_n,

  // Approved trades from the risk gateway
  input  logic [TRADE_W-1:0]     s_axis_trade_tdata,   // trade_t
  input  logic                   s_axis_trade_tuser,   // 1 = Buy, 0 = Sell
  input  logic                   s_axis_trade_tvalid,
  output logic                   s_axis_trade_tready,  // high only in IDLE and with FIFO room

  // Room in the TX CDC FIFO
  input  logic                   fifo_has_room,        // the FIFO can hold a whole frame

  // Shared free-running timestamp counter
  input  logic [TIMESTAMP_W-1:0] timestamp_now,

  // Frame bytes to the TX CDC FIFO
  output logic [7:0]             m_axis_tdata,
  output logic                   m_axis_tvalid,
  output logic                   m_axis_tlast
);

  // One state per frame part. The byte counter walks the frame in the three streaming states.
  typedef enum logic [1:0] {
    IDLE,            // wait for a trade and FIFO room, then latch the trade and the latency
    BUILD_HEADER,    // send the IP and UDP header bytes
    STREAM_PAYLOAD,  // send the OUCH message and the latency trailer
    FINALIZE         // send the last byte with tlast, then back to IDLE
  } tx_state_e;

  // Frame layout in bytes
  localparam int OUCH_LEN_O  = 47;               // Enter Order message
  localparam int IP_HDR_LEN  = 20;               // IPv4 header, no options
  localparam int UDP_HDR_LEN = 8;                // UDP header
  localparam int TRAILER_LEN = TIMESTAMP_W / 8;  // latency trailer
  localparam int PKT_LEN     = IP_HDR_LEN + UDP_HDR_LEN + OUCH_LEN_O + TRAILER_LEN;

  // Byte counter milestones
  localparam logic [7:0] HDR_LAST_IDX = 8'(IP_HDR_LEN + UDP_HDR_LEN - 1);  // last header byte
  localparam logic [7:0] LAST_IDX     = 8'(PKT_LEN - 1);                   // last frame byte

  // Network constants. They are placeholders and could become module parameters.
  localparam logic [31:0] SRC_IP      = 32'hC0A8_0001;  // 192.168.0.1
  localparam logic [31:0] DST_IP      = 32'hC0A8_0002;  // 192.168.0.2
  localparam logic [15:0] SRC_PORT    = 16'd50000;      // UDP source port
  localparam logic [15:0] DST_PORT    = 16'd50001;      // UDP destination port
  localparam logic [7:0]  IP_TTL      = 8'd64;          // time to live
  localparam logic [7:0]  IP_PROTO    = 8'd17;          // UDP
  localparam logic [7:0]  IP_VER_IHL  = 8'h45;          // version 4, IHL 5
  localparam logic [7:0]  IP_FLAGS_DF = 8'h40;          // flags, Don't Fragment

  // OUCH Enter Order constants. The Enter Order layout is
  //   byte  0 type, 1 UserRefNum (4), 5 side, 6 quantity (4), 10 symbol (8), 18 price (8),
  //   26 TimeInForce, 27 Display, 28 Capacity, 29 ISE, 30 CrossType, 31 ClOrdID (14),
  //   45 AppendageLen (2).
  localparam logic [7:0] OUCH_TYPE_O   = 8'h4F;  // 'O', Enter Order
  localparam logic [7:0] SIDE_BUY      = 8'h42;  // 'B'
  localparam logic [7:0] SIDE_SELL     = 8'h53;  // 'S'
  localparam logic [7:0] OUCH_SPACE    = 8'h20;  // alpha fields are padded with spaces
  localparam logic [7:0] DEF_TIF       = 8'h00;  // TimeInForce placeholder
  localparam logic [7:0] DEF_DISPLAY   = 8'h00;  // Display placeholder
  localparam logic [7:0] DEF_CAPACITY  = 8'h00;  // Capacity placeholder
  localparam logic [7:0] DEF_ISE       = 8'h00;  // intermarket sweep eligibility placeholder
  localparam logic [7:0] DEF_CROSSTYPE = 8'h00;  // CrossType placeholder

  // ClOrdID byte range in the frame
  localparam logic [7:0] CLORDID_FIRST_IDX = 8'd59;  // first ClOrdID byte
  localparam logic [7:0] CLORDID_LAST_IDX  = 8'd72;  // last ClOrdID byte

  // The IPv4 header checksum is the inverted one's-complement sum of the header words, with the
  // checksum word as 0. Only the Identification varies, so the other words are summed here.
  localparam logic [31:0] IP_CSUM_CONST =
        32'h0000_4500                // version, IHL, DSCP and ECN
      + 32'h0000_4000                // flags, Don't Fragment
      + {16'h0, IP_TTL, IP_PROTO}    // TTL and protocol
      + {16'h0, SRC_IP[31:16]}       // source address, high half
      + {16'h0, SRC_IP[15:0]}        // source address, low half
      + {16'h0, DST_IP[31:16]}       // destination address, high half
      + {16'h0, DST_IP[15:0]};       // destination address, low half
  localparam logic [31:0] IP_CSUM_BASE = IP_CSUM_CONST + 32'(PKT_LEN);  // plus the total length

  trade_t trade;  // s_axis_trade_tdata as a struct
  assign trade = trade_t'(s_axis_trade_tdata);

  // Control
  tx_state_e  state;
  logic [7:0] byte_idx_q;  // index of the byte being chosen in the frame

  // Counters that stamp each frame
  logic [USERREF_W-1:0] user_ref_num_q;  // OUCH UserRefNum, unique and increasing from 1
  logic [15:0]          ip_ident_q;      // IPv4 Identification, one more per frame

  // The frame's fields, latched in IDLE and held for the whole frame
  logic [7:0]  frame_side_q;
  logic [31:0] frame_qty_q;
  logic [63:0] frame_symbol_q;
  logic [31:0] frame_price_q;
  logic [15:0] frame_latency_q;
  logic [31:0] frame_user_ref_q;
  logic [15:0] frame_ident_q;
  logic [15:0] frame_ip_len_q;   // IPv4 total length
  logic [15:0] frame_udp_len_q;  // UDP length
  logic [15:0] frame_ip_csum_q;  // IPv4 header checksum

  // The checksum pipeline for the current ip_ident_q, read by IDLE.
  // It is registered because the add and the two folds in one cycle were too slow.
  // The Identification changes once per frame, so the pipeline has time to settle.
  logic [17:0] ip_csum_raw_q;    // stage 1, base plus identification before folding
  logic [16:0] ip_csum_fold1_q;  // stage 2, the two overflow bits folded back in
  logic [15:0] ip_csum_pre_q;    // stage 3, the last carry folded in and inverted

  // Byte-select multiplexer. Picks the frame byte at byte_idx_q.
  logic [7:0] tdata_d;

  always_comb begin
    tdata_d = 8'h00;

    case (byte_idx_q)
      // IPv4 header
      8'd0:  tdata_d = IP_VER_IHL;
      8'd2:  tdata_d = frame_ip_len_q[15:8];     // total length, high
      8'd3:  tdata_d = frame_ip_len_q[7:0];      // total length, low
      8'd4:  tdata_d = frame_ident_q[15:8];      // identification, high
      8'd5:  tdata_d = frame_ident_q[7:0];       // identification, low
      8'd6:  tdata_d = IP_FLAGS_DF;
      8'd8:  tdata_d = IP_TTL;
      8'd9:  tdata_d = IP_PROTO;
      8'd10: tdata_d = frame_ip_csum_q[15:8];    // header checksum, high
      8'd11: tdata_d = frame_ip_csum_q[7:0];     // header checksum, low
      8'd12: tdata_d = SRC_IP[31:24];
      8'd13: tdata_d = SRC_IP[23:16];
      8'd14: tdata_d = SRC_IP[15:8];
      8'd15: tdata_d = SRC_IP[7:0];
      8'd16: tdata_d = DST_IP[31:24];
      8'd17: tdata_d = DST_IP[23:16];
      8'd18: tdata_d = DST_IP[15:8];
      8'd19: tdata_d = DST_IP[7:0];

      // UDP header. Bytes 26 and 27 are the checksum, left at 0.
      8'd20: tdata_d = SRC_PORT[15:8];
      8'd21: tdata_d = SRC_PORT[7:0];
      8'd22: tdata_d = DST_PORT[15:8];
      8'd23: tdata_d = DST_PORT[7:0];
      8'd24: tdata_d = frame_udp_len_q[15:8];    // UDP length, high
      8'd25: tdata_d = frame_udp_len_q[7:0];     // UDP length, low

      // OUCH Enter Order
      8'd28: tdata_d = OUCH_TYPE_O;
      8'd29: tdata_d = frame_user_ref_q[31:24];
      8'd30: tdata_d = frame_user_ref_q[23:16];
      8'd31: tdata_d = frame_user_ref_q[15:8];
      8'd32: tdata_d = frame_user_ref_q[7:0];
      8'd33: tdata_d = frame_side_q;
      8'd34: tdata_d = frame_qty_q[31:24];
      8'd35: tdata_d = frame_qty_q[23:16];
      8'd36: tdata_d = frame_qty_q[15:8];
      8'd37: tdata_d = frame_qty_q[7:0];
      8'd38: tdata_d = frame_symbol_q[63:56];    // symbol, first character first
      8'd39: tdata_d = frame_symbol_q[55:48];
      8'd40: tdata_d = frame_symbol_q[47:40];
      8'd41: tdata_d = frame_symbol_q[39:32];
      8'd42: tdata_d = frame_symbol_q[31:24];
      8'd43: tdata_d = frame_symbol_q[23:16];
      8'd44: tdata_d = frame_symbol_q[15:8];
      8'd45: tdata_d = frame_symbol_q[7:0];

      // Price, zero-extended. Bytes 46 to 49 are left at 0.
      8'd50: tdata_d = frame_price_q[31:24];
      8'd51: tdata_d = frame_price_q[23:16];
      8'd52: tdata_d = frame_price_q[15:8];
      8'd53: tdata_d = frame_price_q[7:0];

      // Control fields. ClOrdID (59 to 72) is set after the case, and AppendageLen (73, 74) is 0.
      8'd54: tdata_d = DEF_TIF;
      8'd55: tdata_d = DEF_DISPLAY;
      8'd56: tdata_d = DEF_CAPACITY;
      8'd57: tdata_d = DEF_ISE;
      8'd58: tdata_d = DEF_CROSSTYPE;

      // Latency trailer
      8'd75: tdata_d = frame_latency_q[15:8];
      8'd76: tdata_d = frame_latency_q[7:0];

      default: tdata_d = 8'h00;
    endcase

    // ClOrdID is sent empty, and an empty alpha field is all spaces
    if (byte_idx_q >= CLORDID_FIRST_IDX && byte_idx_q <= CLORDID_LAST_IDX) begin
      tdata_d = OUCH_SPACE;
    end
  end

  // Framing of the byte being chosen
  logic tvalid_d;
  logic tlast_d;

  assign tvalid_d = (state == BUILD_HEADER) || (state == STREAM_PAYLOAD) || (state == FINALIZE);
  assign tlast_d  = (state == FINALIZE);

  // The state machine
  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      state            <= IDLE;
      byte_idx_q       <= 8'd0;
      user_ref_num_q   <= 32'd1;
      ip_ident_q       <= 16'd0;
      frame_side_q     <= 8'd0;
      frame_qty_q      <= 32'd0;
      frame_symbol_q   <= 64'd0;
      frame_price_q    <= 32'd0;
      frame_latency_q  <= 16'd0;
      frame_user_ref_q <= 32'd0;
      frame_ident_q    <= 16'd0;
      frame_ip_len_q   <= 16'd0;
      frame_udp_len_q  <= 16'd0;
      frame_ip_csum_q  <= 16'd0;
    end else begin
      unique case (state)

        // A frame starts only when the FIFO can hold all of it.
        // Until then the trade is not taken, and the risk gateway holds it.
        IDLE: begin
          if (s_axis_trade_tvalid && fifo_has_room) begin
            frame_side_q     <= s_axis_trade_tuser ? SIDE_BUY : SIDE_SELL;
            frame_qty_q      <= trade.quantity;
            frame_symbol_q   <= trade.ticker;
            frame_price_q    <= trade.price;
            frame_latency_q  <= timestamp_now - trade.timestamp;  // 16 bits, wraps
            frame_user_ref_q <= user_ref_num_q;
            frame_ident_q    <= ip_ident_q;
            frame_ip_len_q   <= 16'(PKT_LEN);
            frame_udp_len_q  <= 16'(PKT_LEN - IP_HDR_LEN);
            frame_ip_csum_q  <= ip_csum_pre_q;

            user_ref_num_q <= user_ref_num_q + 32'd1;
            ip_ident_q     <= ip_ident_q + 16'd1;

            byte_idx_q <= 8'd0;
            state      <= BUILD_HEADER;
          end
        end

        // Bytes 0 to 27
        BUILD_HEADER: begin
          byte_idx_q <= byte_idx_q + 8'd1;
          if (byte_idx_q == HDR_LAST_IDX) begin
            state <= STREAM_PAYLOAD;
          end
        end

        // Bytes 28 to the one before the last
        STREAM_PAYLOAD: begin
          byte_idx_q <= byte_idx_q + 8'd1;
          if (byte_idx_q == LAST_IDX - 8'd1) begin
            state <= FINALIZE;
          end
        end

        // The last byte, at LAST_IDX
        FINALIZE: begin
          state <= IDLE;
        end

        // Unreachable as every state has an arm
        // verilator coverage_off
        default: state <= IDLE;
        // verilator coverage_on
      endcase
    end
  end

  // Checksum pipeline
  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      ip_csum_raw_q   <= 18'd0;
      ip_csum_fold1_q <= 17'd0;
      ip_csum_pre_q   <= 16'd0;
    end else begin
      ip_csum_raw_q   <= IP_CSUM_BASE[17:0] + 18'(ip_ident_q);
      ip_csum_fold1_q <= 17'(ip_csum_raw_q[15:0]) + 17'(ip_csum_raw_q[17:16]);
      ip_csum_pre_q   <= ~(ip_csum_fold1_q[15:0] + 16'(ip_csum_fold1_q[16]));
    end
  end

  // Output register, so the multiplexer does not drive the TX FIFO directly
  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      m_axis_tdata  <= 8'h00;
      m_axis_tvalid <= 1'b0;
      m_axis_tlast  <= 1'b0;
    end else begin
      m_axis_tdata  <= tdata_d;
      m_axis_tvalid <= tvalid_d;
      m_axis_tlast  <= tlast_d;
    end
  end

  // Outputs
  assign s_axis_trade_tready = (state == IDLE) && fifo_has_room;

endmodule
