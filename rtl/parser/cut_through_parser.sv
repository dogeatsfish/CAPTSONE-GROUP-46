//==============================================================================
// Cut-through Stream Parser  (Section 3.1.2)
//
// Strips UDP / MoldUDP64 encapsulation, decodes ITCH messages, and resolves
// them into price-level updates the Order Book Array can apply directly.
//
// ITCH is order-by-order: only Add Order (A) carries price/side/symbol.
// Executed (E), Cancel (X), Delete (D) and Replace (U) identify the order only
// by its Order Reference Number, so the parser maintains an Order Reference
// Table (direct-indexed BRAM) mapping ref -> {symbol, side, price, shares}.
//
// Emits one update per ITCH message as it completes -- never buffers the packet.
// The checksum is computed in PARALLEL and does not gate forwarding.
//
// FS-1 (cut-through), FS-2 (field tracking), FS-4 (integrity), FS-5 (timing)
//------------------------------------------------------------------------------
// EXPECTED INGRESS BYTE FORMAT (the RX MAC has already stripped the 14-byte
// Ethernet L2 header, so the first byte here is IPv4 byte 0):
//
//   IPv4 header (20 B, IHL=5 assumed)
//   UDP  header ( 8 B)
//   MoldUDP64 header (20 B): Session(10) SeqNum(8) MessageCount(2)
//   repeated MessageCount times:  MsgLen(2 B, big-endian) | ITCH message
//
// ITCH 5.0 message layouts implemented (offsets relative to the type byte):
//   'A' Add Order      36 B: 1 Locate(2) Track(2) Time(6) Ref(8) Side(1)
//                            Shares(4) Stock(8) Price(4)
//   'E' Order Executed 31 B: 1 Locate(2) Track(2) Time(6) Ref(8) ExecShares(4)
//                            MatchNum(8)
//   'X' Order Cancel   23 B: 1 Locate(2) Track(2) Time(6) Ref(8) CancShares(4)
//   'D' Order Delete   19 B: 1 Locate(2) Track(2) Time(6) Ref(8)
//   'U' Order Replace  35 B: 1 Locate(2) Track(2) Time(6) OrigRef(8) NewRef(8)
//                            Shares(4) Price(4)
//
// STRUCTURAL NOTE (deviation from the stub's single sequential FSM):
//   s_axis_tready is tied high and MoldUDP64 packs messages back-to-back, so
//   the byte stream CANNOT be stalled. A single FSM that walked
//   FIELD_EXTRACT -> REF_RESOLVE -> EMIT would drop the bytes arriving during
//   the resolve/emit cycles. This design therefore splits into:
//     (1) an INGEST FSM that consumes exactly one byte per cycle, never stalls,
//         and pulses msg_done when a message's final byte lands, and
//     (2) a RESOLVE/EMIT pipeline that runs concurrently with ingest.
//   The shortest ITCH message (Delete, 19 B) plus its 2-byte MoldUDP length
//   gives 21 cycles between msg_done pulses. The resolve FSM is ready for the
//   next msg_done 6 cycles after the previous one (R_IDLE capture, R_WAIT,
//   R_WAIT2, R_WAIT3, R_WAIT4, R_EMIT1) and 7 for a Replace (extra R_EMIT2), so
//   it always retires before the next message completes.
//
// PACKET FILTER (PKT_FILTER_EN):
//   The RX MAC forwards every IPv4 frame, so the parser itself must reject
//   anything that is not ITCH-over-MoldUDP64. A packet is ACCEPTED only if
//     byte 0  == 8'h45        IPv4, IHL = 5 (the fixed offsets assume it)
//     byte 9  == 8'd17        protocol UDP
//     bytes 22..23 == ITCH_UDP_PORT   UDP destination port (big-endian)
//   Each byte is compared on its own cycle and folded into the registered flag
//   pf_ok, so no wide compare sits in front of a clock enable. The verdict is
//   acted on at byte 24 (a registered flag, well before the MoldUDP64 count at
//   bytes 46-47). A rejected packet is swallowed in DRAIN until tlast: no
//   message is parsed, no book update is emitted and parser_error stays low.
//   The UDP destination-port check is also the hook where a future OUCH-ingress
//   path (Owen's) would branch off for its own port. No ingress logic exists
//   here; a different port is simply rejected.
//
// PARSER_ERROR / R_VALID:
//   parser_error is a one-cycle registered pulse for an ACCEPTED packet whose
//   UDP checksum failed. It is registered on the edge after the tlast beat is
//   sampled (seen two cycles after tlast), together with r_valid, which holds
//   the last packet's checksum verdict and is updated for every packet. For a
//   REJECTED packet the verdict is meaningless (the checksum field is not
//   captured once the packet is in DRAIN), which is why the gateway uses
//   parser_error and r_valid has no load at the top level. See UDP CHECKSUM
//   below for the pipelining.
//
// SYMBOL MAPPING:
//   book_update_t.symbol_id is 8 bits, but ITCH carries an 8-byte ASCII Stock
//   field. The 2-byte Stock Locate field is the exchange's own integer handle
//   for the security, so the low byte of Stock Locate is used as symbol_id.
//   This avoids an 8-byte ASCII CAM and is valid because the in-house Market
//   Simulation assigns locates 0..NUM_ASSETS-1.
//
// LEVEL SEMANTICS:
//   The Order Book applies ADD as an aggregate (+qty), MODIFY as an absolute
//   quantity, DELETE as a level removal. Executed/Cancel therefore emit MODIFY
//   carrying the order's REMAINING shares (or DELETE when it reaches zero).
//   This assumes the in-house simulator keeps one live order per price level
//   per asset, which holds for the generated feed.
//==============================================================================

module cut_through_parser
  import ct_pkg::*;
#(
  // Reject packets that are not IPv4 / UDP / ITCH_UDP_PORT (see PACKET FILTER).
  parameter bit         PKT_FILTER_EN  = 1'b1,
  // UDP destination port the host sends ITCH to.
  parameter logic [15:0] ITCH_UDP_PORT = 16'd50001
)
(
  input  logic                     core_clk,     // 225 MHz (post CDC FIFO)
  input  logic                     core_rst_n,

  // --- AXI4-Stream slave from RX CDC FIFO -----------------------------------
  input  logic [7:0]               s_axis_tdata,
  input  logic                     s_axis_tvalid,
  input  logic                     s_axis_tlast,
  output logic                     s_axis_tready,  // held high; see QTA

  // --- Shared free-running timestamp counter (top level) --------------------
  input  logic [TIMESTAMP_W-1:0]   timestamp_now,

  // --- AXI4-Stream master to Order Book Array -------------------------------
  output logic [BOOK_UPDATE_W-1:0] m_axis_tdata,   // book_update_t, 91 bits
  output logic                     m_axis_tvalid,

  // --- Integrity flag to Pre-Trade Risk Gateway -----------------------------
  output logic                     r_valid,

  // --- One-cycle pulse: accepted packet whose UDP checksum failed -----------
  output logic                     parser_error
);

  //--------------------------------------------------------------------------
  // Output packing
  //--------------------------------------------------------------------------
  book_update_t upd;
  assign m_axis_tdata = upd;

  // The parser never back-pressures: ingest capacity (1 B/cycle @ 225 MHz =
  // 1.8 Gbps) exceeds the 1 Gbps line rate by 1.8x.
  assign s_axis_tready = 1'b1;

  //--------------------------------------------------------------------------
  // ITCH message types (subset)
  //--------------------------------------------------------------------------
  localparam logic [7:0] ITCH_ADD_ORDER = "A";
  localparam logic [7:0] ITCH_EXECUTED  = "E";
  localparam logic [7:0] ITCH_CANCEL    = "X";
  localparam logic [7:0] ITCH_DELETE    = "D";
  localparam logic [7:0] ITCH_REPLACE   = "U";

  // Encapsulation geometry
  localparam int IP_HDR_LEN   = 20;
  localparam int UDP_HDR_LEN  = 8;
  localparam int MOLD_HDR_LEN = 20;
  localparam int ENCAP_LEN    = IP_HDR_LEN + UDP_HDR_LEN + MOLD_HDR_LEN;  // 48

  // ITCH field offsets shared by every supported message
  localparam int OFF_LOCATE_HI = 1;
  localparam int OFF_LOCATE_LO = 2;
  localparam int OFF_REF_FIRST = 11;
  localparam int OFF_REF_LAST  = 18;

  //--------------------------------------------------------------------------
  // Order Reference Table
  // Direct-indexed by the low bits of the Order Reference Number. This is only
  // possible because the Market Simulation is in-house and issues bounded,
  // non-colliding refs. An external ITCH feed would require a hash or CAM.
  //--------------------------------------------------------------------------
  ref_entry_t  ref_table [NUM_LIVE_ORDERS];   // inferred as BRAM
  logic [REF_ADDR_W-1:0] ref_raddr;
  logic [REF_ADDR_W-1:0] ref_waddr;
  ref_entry_t            ref_rdata;
  ref_entry_t            ref_wdata;
  logic                  ref_we;

  always_ff @(posedge core_clk) begin
    if (ref_we) ref_table[ref_waddr] <= ref_wdata;
    ref_rdata <= ref_table[ref_raddr];        // synchronous read, 1-cycle
  end

  //--------------------------------------------------------------------------
  // Ingest state
  //--------------------------------------------------------------------------
  typedef enum logic [2:0] {
    IDLE,           // wait for start of packet
    STRIP,          // discard IP/UDP header; read MoldUDP64 message count
    MSG_LEN,        // 2-byte MoldUDP64 per-message length
    MSG_TYPE,       // read the 1-byte ITCH message type
    FIELD_EXTRACT,  // stream message bytes into field registers (big-endian)
    DRAIN           // all messages consumed; swallow padding until tlast
  } parse_state_e;

  parse_state_e state;

  logic [15:0] pkt_idx;      // byte offset within the packet (checksum + strip)
  logic [15:0] msg_count;    // ITCH messages remaining in this UDP packet
  logic [15:0] wire_msg_len; // MoldUDP64 length of the current message
  // wire_msg_len - 1, precomputed when the length lands (TIMING -- ROUND 12).
  // FIELD_EXTRACT's end-of-message test used to evaluate `wire_msg_len - 16'd1`
  // inline, putting a 16-bit subtract (5x CARRY4) in front of a clock-enable --
  // the -0.624 ns WNS. The subtract now happens once, in the shallow MSG_LEN
  // state, and the hot path is a plain equality compare.
  logic [15:0] wire_msg_len_m1;
  logic        mlen_phase;   // 0 = high length byte, 1 = low length byte
  logic [7:0]  msg_off;      // byte offset within the current ITCH message
  logic [7:0]  msg_type;
  logic [63:0] order_ref;    // 8-byte ITCH order reference number
  logic [63:0] new_ref;      // Replace: new order reference number

  // Full field widths are required to shift in the big-endian bytes, but only
  // the low byte of the locate (symbol_id) is consumed downstream.
  logic [15:0] stock_locate;

  // Extracted field registers
  logic [PRICE_W-1:0]  f_price;
  logic [QTY_W-1:0]    f_shares;
  logic                f_side;

  // symbol_id is the low byte of Stock Locate (see header note).
  logic [SYMBOL_W-1:0] f_symbol;
  assign f_symbol = stock_locate[SYMBOL_W-1:0];

  // UDP checksum field (zero = no checksum, RFC 768)
  logic [15:0] udp_csum_field;

  logic msg_done;            // pulses on the final byte of an ITCH message

  // Packet filter state (see PACKET FILTER in the header)
  localparam logic [7:0] IPV4_VER_IHL  = 8'h45;
  localparam logic [7:0] IPV4_PROTO_UDP = 8'd17;
  logic pf_ok;               // every header byte checked so far matched
  logic pkt_acc;             // filter passed (set at byte 24, cleared at tlast)
  logic fin_pend;            // tlast was sampled last cycle: publish the verdict
  logic fin_acc;             // ... and that packet was accepted

  //--------------------------------------------------------------------------
  // Parallel UDP checksum (does NOT gate forwarding -- see note at bottom)
  //
  // UDP CHECKSUM (TIMING, H1 run, -7.53 ns). The checksum used to be finalised
  // combinationally in the tlast cycle: FIFO LUTRAM read -> last word + five
  // pseudo-header words -> two end-around-carry folds -> compare, 27 logic
  // levels into r_valid. It is now spread over the packet:
  //   - The pseudo-header is summed IN-STREAM. Source and destination address
  //     (IPv4 bytes 12-19) are 16-bit aligned, so the accumulator simply starts
  //     at byte 12 instead of byte 20. protocol (0x0011) is the accumulator's
  //     start value. The UDP length (bytes 24-25) appears in both the pseudo-
  //     header and the UDP header, so that one word is added twice (shifted
  //     left by one).
  //   - On the tlast beat the last byte (paired or zero-padded) is added like
  //     any other word, so csum_acc holds the complete sum one cycle later.
  //   - That cycle folds and compares from the csum_acc flops and registers
  //     r_valid and parser_error.
  // The sum is identical to the old one (addition is commutative and a 1500 B
  // datagram stays far below 2^32). parser_error keeps its timing; r_valid
  // updates one cycle later than before (it has no load at the top level).
  //--------------------------------------------------------------------------
  logic [31:0] csum_acc;
  logic [7:0]  csum_hold;
  logic        csum_odd;     // a high byte is held, waiting for its low byte

  localparam int CSUM_START  = 12;   // IPv4 source address, first pseudo-header byte
  localparam int UDP_LEN_LO  = 25;   // low byte of the UDP length field

  logic [15:0] csum_word;    // the 16-bit word completed by the current byte
  logic [16:0] csum_add;     // what gets added to csum_acc this beat
  assign csum_word = csum_odd ? {csum_hold, s_axis_tdata} : {s_axis_tdata, 8'h00};
  assign csum_add  = (pkt_idx == 16'(UDP_LEN_LO)) ? {csum_word, 1'b0}   // UDP length x2
                                                  : {1'b0, csum_word};

  // Verdict, from flops only: fold16(csum_acc) == 16'hFFFF. One fold of a
  // 32-bit sum is at most 17'h1_FFFE, so the second fold (adding the carry back)
  // gives 16'hFFFF exactly when the first gave 17'h0_FFFF or 17'h1_FFFE. A zero
  // checksum field means "no checksum" and is accepted (RFC 768).
  logic [16:0] csum_fold;
  logic        csum_ok;
  assign csum_fold = {1'b0, csum_acc[15:0]} + {1'b0, csum_acc[31:16]};
  assign csum_ok   = (udp_csum_field == 16'h0000) ||
                     (csum_fold == 17'h0_FFFF) || (csum_fold == 17'h1_FFFE);

  //--------------------------------------------------------------------------
  // Ingest FSM -- consumes exactly one byte per cycle, never stalls.
  //
  // SYNCHRONOUS reset (DRC REQP-1839/1840): registers in this module drive the
  // ref_table BRAM address pins (ADDRARDADDR/ADDRBWRADDR). Vivado flags an
  // ASYNC reset on any register feeding a BRAM address pin -- on reset assertion
  // it can corrupt RAM contents and it is not covered by default STA. A
  // synchronous reset removes the warning class and the corruption risk. Reset
  // is held for many cycles at startup, so async->sync is behaviourally moot.
  //--------------------------------------------------------------------------
  always_ff @(posedge core_clk) begin
    if (!core_rst_n) begin
      state          <= IDLE;
      pkt_idx        <= 16'd0;
      msg_count      <= 16'd0;
      wire_msg_len    <= 16'd0;
      wire_msg_len_m1 <= 16'd0;
      mlen_phase     <= 1'b0;
      msg_off        <= 8'd0;
      msg_type       <= 8'd0;
      order_ref      <= 64'd0;
      new_ref        <= 64'd0;
      stock_locate   <= 16'd0;
      f_price        <= '0;
      f_shares       <= '0;
      f_side         <= 1'b0;
      udp_csum_field <= 16'd0;
      csum_acc       <= 32'd0;
      csum_hold      <= 8'd0;
      csum_odd       <= 1'b0;
      msg_done       <= 1'b0;
      r_valid        <= 1'b1;
      pf_ok          <= 1'b0;
      pkt_acc        <= 1'b0;
      fin_pend       <= 1'b0;
      fin_acc        <= 1'b0;
      parser_error   <= 1'b0;
    end else begin
      msg_done     <= 1'b0;
      fin_pend     <= 1'b0;
      parser_error <= 1'b0;

      // Cycle after tlast: csum_acc holds the complete sum (see UDP CHECKSUM).
      // A new packet's first byte may arrive in this same cycle; its IDLE reset
      // of csum_acc lands on this edge, after the verdict has read the old sum.
      if (fin_pend) begin
        r_valid      <= csum_ok;
        parser_error <= fin_acc && !csum_ok;
      end

      if (s_axis_tvalid) begin

        //--------------------------------------------------------------------
        // Parallel checksum over the pseudo-header source/destination address
        // and the UDP datagram, accumulated as 16-bit big-endian words. The
        // last byte of an odd-length datagram is zero-padded on its tlast beat.
        //--------------------------------------------------------------------
        if (pkt_idx >= 16'(CSUM_START)) begin
          if (!csum_odd && !s_axis_tlast) begin
            csum_hold <= s_axis_tdata;
            csum_odd  <= 1'b1;
          end else begin
            csum_acc <= csum_acc + {15'h0, csum_add};
            csum_odd <= 1'b0;
          end
        end

        pkt_idx <= pkt_idx + 16'd1;

        //--------------------------------------------------------------------
        case (state)

          //------------------------------------------------------------------
          // First byte of a new packet: IPv4 byte 0. Reset per-packet state.
          //------------------------------------------------------------------
          IDLE: begin
            pkt_idx   <= 16'd1;
            csum_acc  <= 32'h0000_0011;   // pseudo-header: zero || protocol (UDP)
            csum_odd  <= 1'b0;
            csum_hold <= 8'd0;
            pf_ok     <= (s_axis_tdata == IPV4_VER_IHL);
            state     <= STRIP;
          end

          //------------------------------------------------------------------
          // IP(20) + UDP(8) + MoldUDP64(20). Capture only what is needed.
          //------------------------------------------------------------------
          STRIP: begin
            // Packet filter: one byte per cycle, result registered in pf_ok.
            if (pkt_idx == 16'd9)  pf_ok <= pf_ok && (s_axis_tdata == IPV4_PROTO_UDP);
            if (pkt_idx == 16'd22) pf_ok <= pf_ok && (s_axis_tdata == ITCH_UDP_PORT[15:8]);
            if (pkt_idx == 16'd23) pf_ok <= pf_ok && (s_axis_tdata == ITCH_UDP_PORT[7:0]);
            if (pkt_idx == 16'd24) begin
              // Hook for a future OUCH-ingress path: a different UDP port would
              // be routed to that path here instead of being dropped.
              if (PKT_FILTER_EN && !pf_ok) state <= DRAIN;   // reject: swallow to tlast
              else                         pkt_acc <= 1'b1;
            end

            case (pkt_idx)
              16'd26, 16'd27: udp_csum_field <= {udp_csum_field[7:0], s_axis_tdata};
              16'd46, 16'd47: msg_count      <= {msg_count[7:0],      s_axis_tdata};
              default: ;
            endcase

            if (pkt_idx == 16'(ENCAP_LEN - 1)) begin
              wire_msg_len <= 16'd0;
              mlen_phase   <= 1'b0;
              state        <= MSG_LEN;
            end
          end

          //------------------------------------------------------------------
          // MoldUDP64 per-message length (2 bytes, big-endian).
          //------------------------------------------------------------------
          MSG_LEN: begin
            wire_msg_len    <= {wire_msg_len[7:0], s_axis_tdata};
            wire_msg_len_m1 <= {wire_msg_len[7:0], s_axis_tdata} - 16'd1;
            mlen_phase   <= ~mlen_phase;
            if (mlen_phase) state <= MSG_TYPE;   // low byte just consumed
          end

          //------------------------------------------------------------------
          // ITCH message type byte (offset 0 of the message).
          //------------------------------------------------------------------
          MSG_TYPE: begin
            msg_type     <= s_axis_tdata;
            msg_off      <= 8'd1;
            order_ref    <= 64'd0;
            new_ref      <= 64'd0;
            stock_locate <= 16'd0;
            f_price      <= '0;
            f_shares     <= '0;
            f_side       <= 1'b0;

            if (wire_msg_len <= 16'd1) begin
              // Degenerate 1-byte message: complete immediately.
              msg_done   <= 1'b1;
              msg_count  <= msg_count - 16'd1;
              mlen_phase <= 1'b0;
              state      <= (msg_count > 16'd1) ? MSG_LEN : DRAIN;
            end else begin
              state <= FIELD_EXTRACT;
            end
          end

          //------------------------------------------------------------------
          // Steer each byte into its field register. Multi-byte fields are
          // assembled MSB-first (ITCH is big-endian) by shift-in.
          //------------------------------------------------------------------
          FIELD_EXTRACT: begin
            msg_off <= msg_off + 8'd1;

            // Fields common to every supported message
            if (msg_off == 8'(OFF_LOCATE_HI) || msg_off == 8'(OFF_LOCATE_LO))
              stock_locate <= {stock_locate[7:0], s_axis_tdata};
            else if (msg_off >= 8'(OFF_REF_FIRST) && msg_off <= 8'(OFF_REF_LAST))
              order_ref <= {order_ref[55:0], s_axis_tdata};

            // Type-specific fields
            case (msg_type)
              ITCH_ADD_ORDER: begin
                if (msg_off == 8'd19)
                  f_side <= (s_axis_tdata == "B") ? SIDE_BID : SIDE_ASK;
                else if (msg_off >= 8'd20 && msg_off <= 8'd23)
                  f_shares <= {f_shares[23:0], s_axis_tdata};
                else if (msg_off >= 8'd32 && msg_off <= 8'd35)
                  f_price <= {f_price[23:0], s_axis_tdata};
                // 24..31 Stock ASCII: unused, symbol comes from Stock Locate
              end

              ITCH_EXECUTED, ITCH_CANCEL: begin
                if (msg_off >= 8'd19 && msg_off <= 8'd22)
                  f_shares <= {f_shares[23:0], s_axis_tdata};
              end

              ITCH_REPLACE: begin
                if (msg_off >= 8'd19 && msg_off <= 8'd26)
                  new_ref <= {new_ref[55:0], s_axis_tdata};
                else if (msg_off >= 8'd27 && msg_off <= 8'd30)
                  f_shares <= {f_shares[23:0], s_axis_tdata};
                else if (msg_off >= 8'd31 && msg_off <= 8'd34)
                  f_price <= {f_price[23:0], s_axis_tdata};
              end

              default: ;   // Delete carries nothing past the order reference
            endcase

            // Final byte of this ITCH message?
            if ({8'h0, msg_off} == wire_msg_len_m1) begin
              msg_done     <= 1'b1;
              msg_count    <= msg_count - 16'd1;
              wire_msg_len <= 16'd0;
              mlen_phase   <= 1'b0;
              state        <= (msg_count > 16'd1) ? MSG_LEN : DRAIN;
            end
          end

          // All messages consumed; swallow any trailing padding.
          DRAIN: ;

          default: state <= IDLE;
        endcase

        //--------------------------------------------------------------------
        // End of packet: the verdict is published next cycle (fin_pend).
        //--------------------------------------------------------------------
        if (s_axis_tlast) begin
          state     <= IDLE;
          pkt_idx   <= 16'd0;
          fin_pend  <= 1'b1;
          fin_acc   <= pkt_acc;
          pkt_acc   <= 1'b0;
        end
      end
    end
  end

  //--------------------------------------------------------------------------
  // Resolve / Emit pipeline (runs concurrently with ingest)
  //--------------------------------------------------------------------------
  // TIMING (run 6, -2.128 ns): the ref_table is block RAM, and a REGISTERED BRAM
  // read has ~2.1 ns of clock-to-out (CLKBWRCLK -> DOBDO). R_EMIT1 read that
  // output AND did the 32-bit `shares` subtract + valid decode in the same cycle
  // -- 6.0 ns. A fabric pipeline register (ref_rdata_q, captured in R_WAIT2)
  // starts the arithmetic from a fast flop instead. Costs one resolve cycle
  // (R_IDLE->R_WAIT->R_WAIT2->R_WAIT3->R_WAIT4->R_EMIT1[->R_EMIT2], still well inside the 21-cycle
  // minimum message gap).
  typedef enum logic [2:0] { R_IDLE, R_WAIT, R_WAIT2, R_WAIT3, R_WAIT4, R_EMIT1, R_EMIT2 } res_state_e;
  res_state_e res_state;

  // Fabric copy of the BRAM read output (ref_rdata), one cycle later.
  ref_entry_t          ref_rdata_q;
  logic [QTY_W-1:0]    rem_q_diff;
  logic                rem_q_is_greater;
  logic [QTY_W-1:0]    rem_q;

  // Snapshot of the completed message
  logic [7:0]          p_type;
  logic [SYMBOL_W-1:0] p_symbol;
  logic [PRICE_W-1:0]  p_price;
  logic [QTY_W-1:0]    p_shares;
  logic                p_side;

  // ITCH order references are 8 bytes; only the low REF_ADDR_W bits index the
  // direct-mapped table (see the Order Reference Table note above).
  logic [63:0]         p_ref, p_new_ref;

  // Capture the BRAM output into a flop in R_WAIT2 so R_WAIT3's arithmetic does
  // not start from the slow BRAM DOBDO pin (TIMING, see enum note). NO reset:
  // it is always written before it is read, and a reset here was absorbed into
  // the BRAM output register, putting the reset flop on its RSTREGB pin (DRC
  // REQP-1839/1840 in the H1 run).
  always_ff @(posedge core_clk) begin
    if (res_state == R_WAIT2) ref_rdata_q <= ref_rdata;
  end

  // SYNCHRONOUS reset (DRC REQP-1839/1840): ref_waddr / ref_raddr / p_ref here
  // drive the ref_table BRAM address pins, so they must not be async-reset.
  always_ff @(posedge core_clk) begin
    if (!core_rst_n) begin
      res_state     <= R_IDLE;
      m_axis_tvalid <= 1'b0;
      upd           <= '0;
      ref_we        <= 1'b0;
      ref_waddr     <= '0;
      ref_wdata     <= '0;
      ref_raddr     <= '0;
      rem_q_diff    <= '0;
      rem_q_is_greater <= 1'b0;
      rem_q         <= '0;
      p_type        <= 8'd0;
      p_symbol      <= '0;
      p_price       <= '0;
      p_shares      <= '0;
      p_side        <= 1'b0;
      p_ref         <= 64'd0;
      p_new_ref     <= 64'd0;
    end else begin
      m_axis_tvalid <= 1'b0;      // single-cycle strobe
      ref_we        <= 1'b0;

      case (res_state)

        R_IDLE: begin
          if (msg_done) begin
            p_type    <= msg_type;
            p_symbol  <= f_symbol;
            p_price   <= f_price;
            p_shares  <= f_shares;
            p_side    <= f_side;
            p_ref     <= order_ref;
            p_new_ref <= new_ref;
            ref_raddr <= order_ref[REF_ADDR_W-1:0];
            res_state <= R_WAIT;
          end
        end

        // BRAM read in flight; ref_rdata (the BRAM output register) is valid in
        // the next state.
        R_WAIT: res_state <= R_WAIT2;

        // ref_rdata_q captures the BRAM output on this edge (block below).
        R_WAIT2: res_state <= R_WAIT3;

        R_WAIT3: begin
          rem_q_diff  <= ref_rdata_q.shares - p_shares;
          rem_q_is_greater <= (ref_rdata_q.shares > p_shares);
          res_state   <= R_WAIT4;
        end

        R_WAIT4: begin
          rem_q     <= rem_q_is_greater ? rem_q_diff : '0;
          res_state <= R_EMIT1;
        end

        //--------------------------------------------------------------------
        R_EMIT1: begin
          automatic logic [QTY_W-1:0] rem = rem_q;

          res_state <= R_IDLE;

          case (p_type)

            //---- Add: brand new order, all fields present -------------------
            ITCH_ADD_ORDER: begin
              upd.symbol_id <= p_symbol;
              upd.price     <= p_price;
              upd.quantity  <= p_shares;
              upd.side      <= p_side;
              upd.msg_type  <= MSG_ADD;
              upd.timestamp <= timestamp_now;
              m_axis_tvalid <= 1'b1;

              ref_we    <= 1'b1;
              ref_waddr <= p_ref[REF_ADDR_W-1:0];
              ref_wdata <= '{valid: 1'b1, symbol_id: p_symbol, side: p_side,
                             price: p_price, shares: p_shares};
            end

            //---- Executed / Cancel: reduce the order's remaining shares -----
            ITCH_EXECUTED, ITCH_CANCEL: begin
              if (ref_rdata_q.valid) begin
                upd.symbol_id <= ref_rdata_q.symbol_id;
                upd.price     <= ref_rdata_q.price;
                upd.side      <= ref_rdata_q.side;
                upd.quantity  <= rem;
                upd.msg_type  <= (rem == '0) ? MSG_DELETE : MSG_MODIFY;
                upd.timestamp <= timestamp_now;
                m_axis_tvalid <= 1'b1;

                ref_we    <= 1'b1;
                ref_waddr <= p_ref[REF_ADDR_W-1:0];
                ref_wdata <= '{valid: (rem != '0), symbol_id: ref_rdata_q.symbol_id,
                               side: ref_rdata_q.side, price: ref_rdata_q.price,
                               shares: rem};
              end
            end

            //---- Delete: remove the whole order ----------------------------
            ITCH_DELETE: begin
              if (ref_rdata_q.valid) begin
                upd.symbol_id <= ref_rdata_q.symbol_id;
                upd.price     <= ref_rdata_q.price;
                upd.side      <= ref_rdata_q.side;
                upd.quantity  <= ref_rdata_q.shares;
                upd.msg_type  <= MSG_DELETE;
                upd.timestamp <= timestamp_now;
                m_axis_tvalid <= 1'b1;

                ref_we    <= 1'b1;
                ref_waddr <= p_ref[REF_ADDR_W-1:0];
                ref_wdata <= '{valid: 1'b0, symbol_id: ref_rdata_q.symbol_id,
                               side: ref_rdata_q.side, price: ref_rdata_q.price,
                               shares: '0};
              end
            end

            //---- Replace: beat 1 removes the old price level ---------------
            // Side and symbol are INHERITED from the original entry; ITCH does
            // not repeat them on a replace.
            ITCH_REPLACE: begin
              if (ref_rdata_q.valid) begin
                upd.symbol_id <= ref_rdata_q.symbol_id;
                upd.price     <= ref_rdata_q.price;
                upd.side      <= ref_rdata_q.side;
                upd.quantity  <= ref_rdata_q.shares;
                upd.msg_type  <= MSG_DELETE;
                upd.timestamp <= timestamp_now;
                m_axis_tvalid <= 1'b1;

                // retire the original reference
                ref_we    <= 1'b1;
                ref_waddr <= p_ref[REF_ADDR_W-1:0];
                ref_wdata <= '{valid: 1'b0, symbol_id: ref_rdata_q.symbol_id,
                               side: ref_rdata_q.side, price: ref_rdata_q.price,
                               shares: '0};

                // inherit identity for beat 2
                p_symbol  <= ref_rdata_q.symbol_id;
                p_side    <= ref_rdata_q.side;
                res_state <= R_EMIT2;
              end
            end

            default: ;   // unsupported type: silently skipped
          endcase
        end

        //--------------------------------------------------------------------
        // Replace beat 2: add the new price level under the new reference.
        //--------------------------------------------------------------------
        R_EMIT2: begin
          upd.symbol_id <= p_symbol;
          upd.price     <= p_price;
          upd.quantity  <= p_shares;
          upd.side      <= p_side;
          upd.msg_type  <= MSG_ADD;
          upd.timestamp <= timestamp_now;
          m_axis_tvalid <= 1'b1;

          ref_we    <= 1'b1;
          ref_waddr <= p_new_ref[REF_ADDR_W-1:0];
          ref_wdata <= '{valid: 1'b1, symbol_id: p_symbol, side: p_side,
                         price: p_price, shares: p_shares};

          res_state <= R_IDLE;
        end

        default: res_state <= R_IDLE;
      endcase
    end
  end

  //--------------------------------------------------------------------------
  // NOTE: r_valid must NOT gate m_axis_tvalid. Updates are forwarded
  //       optimistically; the Risk Gateway suppresses any trade derived from a
  //       corrupted packet. Buffering to check the checksum first would cost
  //       ~5.89 us and violate FS-1.
  //--------------------------------------------------------------------------

endmodule
