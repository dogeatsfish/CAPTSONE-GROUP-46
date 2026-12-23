//==============================================================================
// cut_through_parser
//
// Turns the UDP packets of an ITCH feed into book updates for the order book.
//
// It strips the IPv4, UDP and MoldUDP64 headers and decodes ITCH 5.0. Only Add has price,
// side and symbol, so a block RAM table indexed by the low order reference bits holds them
// for Executed, Cancel, Delete and Replace.
//
// The logic relies on six rules.
//   The byte stream cannot be stalled, s_axis_tready is always high.
//   No byte arrives between a reset and table_ready.
//   An IPv4 header is 20 bytes (IHL is 5), so the fixed offsets hold.
//   The shortest message (Delete, 19 bytes plus a 2 byte length) takes 21 cycles.
//   The resolve FSM needs about 14 cycles at most (a Replace, busy book).
//   Order references are bounded and do not collide in the table.
//
// The ingest FSM takes one byte per cycle and pulses msg_done on a message's last byte. The
// resolve FSM then reads the table and sends ADD or REDUCE updates. Replace is a REDUCE then
// an ADD, and a Cancel or Executed is cut to the shares left. The symbol id is Stock Locate,
// or 255 when it does not fit in a byte. Packets not IPv4, UDP and ITCH_UDP_PORT are dropped.
// A bad checksum pulses frame_bad and never stalls an update.
//
// A reset clears the table, one entry per cycle, and table_ready rises when it is done.
//
// Clock is core_clk. An update leaves 2 cycles after the last byte of an Add, 4 for a Delete
// or the first half of a Replace, 5 for Cancel or Executed. A rejected packet is dropped to tlast.
// See TODO.md, "PCIe register file and OUCH ingress" and "Symbol identity".
//==============================================================================

module cut_through_parser
  import ct_pkg::*;
#(
  parameter bit          PKT_FILTER_EN = 1'b1,       // reject packets that are not IPv4, UDP and ITCH_UDP_PORT
  parameter logic [15:0] ITCH_UDP_PORT = 16'd50001   // UDP destination port the host sends ITCH to
)
(
  input  logic                     core_clk,
  input  logic                     core_rst_n,

  // Byte stream from the RX CDC FIFO
  input  logic [7:0]               s_axis_tdata,
  input  logic                     s_axis_tvalid,
  input  logic                     s_axis_tlast,
  // Tied high, so it never falls.
  // verilator coverage_off
  output logic                     s_axis_tready,    // always high, the stream cannot be stalled
  // verilator coverage_on

  // Shared free-running timestamp counter
  input  logic [TIMESTAMP_W-1:0]   timestamp_now,

  // Updates to the order book (book_update_t)
  output logic [BOOK_UPDATE_W-1:0] m_axis_tdata,
  output logic                     m_axis_tvalid,    // held until m_axis_tready
  input  logic                     m_axis_tready,    // the book is idle

  // Checksum verdict of the last packet
  output logic                     r_valid,          // unused at the top, meaningless for a rejected packet

  // Bad frame flag from the RX MAC
  input  logic                     s_axis_tuser,     // valid on tlast

  // Frame verdict to the pre-trade risk gateway
  output logic                     frame_open,       // accepted packet in progress
  output logic                     frame_good,       // pulse, the frame ended good
  output logic                     frame_bad,        // pulse, the frame ended bad

  // Order table status
  output logic                     table_ready       // the table is clear, bytes may arrive
);

  // Ingest FSM states
  typedef enum logic [2:0] {
    IDLE,           // wait for the first byte of a packet
    STRIP,          // skip the IP and UDP headers and read the MoldUDP64 message count
    MSG_LEN,        // read the 2 byte MoldUDP64 length of a message
    MSG_TYPE,       // read the ITCH message type
    FIELD_EXTRACT,  // shift the message bytes into the field registers
    DRAIN           // packet done or rejected, swallow the rest until tlast
  } parse_state_e;

  // Resolve FSM states. E0 is the edge that samples the last byte of the message.
  typedef enum logic [2:0] {
    R_CLEAR,  // after a reset, write 0 to every entry of the table
    R_IDLE,   // E1  copy the message, an Add is sent and written to the table here
    R_WAIT,   // E2  the table read lands in ref_rdata_q
    R_READ,   // E3  Delete and Replace send their REDUCE, Executed and Cancel register diff
    R_XE,     // E4  Executed and Cancel send their REDUCE
    R_U_NEW,  // E4  Replace writes the new reference and may send its ADD
    R_U2      // Replace sends its ADD once the REDUCE is taken
  } res_state_e;

  // ITCH message types
  localparam logic [7:0] ITCH_ADD_ORDER = "A";
  localparam logic [7:0] ITCH_EXECUTED  = "E";
  localparam logic [7:0] ITCH_CANCEL    = "X";
  localparam logic [7:0] ITCH_DELETE    = "D";
  localparam logic [7:0] ITCH_REPLACE   = "U";

  // Packet layout. The RX MAC removed the Ethernet header, so byte 0 is the IPv4 byte 0.
  localparam int IP_HDR_LEN   = 20;
  localparam int UDP_HDR_LEN  = 8;
  localparam int MOLD_HDR_LEN = 20;
  localparam int ENCAP_LEN    = IP_HDR_LEN + UDP_HDR_LEN + MOLD_HDR_LEN;

  // ITCH field offsets shared by every supported message
  localparam int OFF_LOCATE_HI = 1;
  localparam int OFF_LOCATE_LO = 2;
  localparam int OFF_REF_FIRST = 11;
  localparam int OFF_REF_LAST  = 18;

  // Packet filter values
  localparam logic [7:0] IPV4_VER_IHL   = 8'h45;  // IPv4 with a 20 byte header
  localparam logic [7:0] IPV4_PROTO_UDP = 8'd17;

  // Checksum geometry
  localparam int CSUM_START = 12;  // IPv4 source address, first pseudo-header byte
  localparam int UDP_LEN_LO = 25;  // low byte of the UDP length field
  localparam logic [31:0] CSUM_SEED          = 32'h0000_0011;  // zero byte and UDP protocol
  localparam logic [15:0] UDP_CSUM_NONE      = 16'h0000;       // UDP checksum field, none sent
  localparam logic [16:0] CSUM_FOLD_ZERO_SUM = 17'h0_FFFF;     // folded sum that is a good checksum
  localparam logic [16:0] CSUM_FOLD_MAX      = 17'h1_FFFE;     // largest fold, also a good checksum
  localparam logic [15:0] PKT_IDX_MAX        = 16'hFFFF;       // pkt_idx after a wrap, no byte

  // Packet byte indexes, from IPv4 byte 0
  localparam logic [15:0] IP_PROTO_IDX       = 16'd9;   // IPv4 protocol field
  localparam logic [15:0] UDP_PORT_HI_IDX    = 16'd22;  // UDP destination port, high byte
  localparam logic [15:0] UDP_PORT_LO_IDX    = 16'd23;  // UDP destination port, low byte
  localparam logic [15:0] FILTER_VERDICT_IDX = 16'd24;  // filter_ok is final, accept or drop
  localparam logic [15:0] UDP_CSUM_HI_IDX    = 16'd26;  // UDP checksum field, high byte
  localparam logic [15:0] UDP_CSUM_LO_IDX    = 16'd27;  // UDP checksum field, low byte
  localparam logic [15:0] MOLD_COUNT_HI_IDX  = 16'd46;  // MoldUDP64 message count, high byte
  localparam logic [15:0] MOLD_COUNT_LO_IDX  = 16'd47;  // MoldUDP64 message count, low byte

  // ITCH byte offsets within a message, each field is first to last
  localparam logic [7:0] ADD_SIDE_OFF         = 8'd19;  // Add, buy or sell
  localparam logic [7:0] ADD_SHARES_FIRST_OFF = 8'd20;  // Add, shares
  localparam logic [7:0] ADD_SHARES_LAST_OFF  = 8'd23;
  localparam logic [7:0] ADD_PRICE_FIRST_OFF  = 8'd32;  // Add, price
  localparam logic [7:0] ADD_PRICE_LAST_OFF   = 8'd35;
  localparam logic [7:0] CUT_SHARES_FIRST_OFF = 8'd19;  // Executed and Cancel, shares
  localparam logic [7:0] CUT_SHARES_LAST_OFF  = 8'd22;
  localparam logic [7:0] NEW_REF_FIRST_OFF    = 8'd19;  // Replace, new order reference
  localparam logic [7:0] NEW_REF_LAST_OFF     = 8'd26;
  localparam logic [7:0] REP_SHARES_FIRST_OFF = 8'd27;  // Replace, shares
  localparam logic [7:0] REP_SHARES_LAST_OFF  = 8'd30;
  localparam logic [7:0] REP_PRICE_FIRST_OFF  = 8'd31;  // Replace, price
  localparam logic [7:0] REP_PRICE_LAST_OFF   = 8'd34;

  // Order reference table, inferred as block RAM. Direct indexing works because the
  // market simulation issues bounded references. A real feed would need a hash or CAM.
  ref_entry_t            ref_table [NUM_LIVE_ORDERS];
  logic [REF_ADDR_W-1:0] ref_waddr;  // write address
  ref_entry_t            ref_wdata;  // write data
  logic                  ref_we;     // write enable
  ref_entry_t            ref_rdata;  // read data, 1 cycle after the address

  // Ingest registers
  parse_state_e state;
  logic [15:0]  pkt_idx;          // byte offset within the packet
  logic [15:0]  msg_count;        // ITCH messages still to come in this packet
  logic [15:0]  wire_msg_len;     // MoldUDP64 length of the current message
  logic [15:0]  wire_msg_len_m1;  // wire_msg_len - 1, registered so the end test is a plain compare
  logic         length_phase;     // 0 for the high length byte, 1 for the low one
  logic [7:0]   msg_offset;       // byte offset within the current ITCH message
  logic [7:0]   msg_type;
  logic         msg_done;         // pulses on the last byte of an ITCH message

  // Fields of the current message, shifted in big-endian
  logic [63:0]         order_ref;     // order reference number
  logic [63:0]         new_ref;       // Replace, the new order reference number
  logic [15:0]         stock_locate;
  logic [PRICE_W-1:0]  field_price;
  logic [QTY_W-1:0]    field_shares;
  logic                field_side;

  // A Stock Locate too large for the symbol id gives the highest id, which has no book. Its low
  // byte alone would put another stock's orders into one of ours.
  logic [SYMBOL_W-1:0] field_symbol;
  assign field_symbol = (stock_locate[15:SYMBOL_W] == '0) ? stock_locate[SYMBOL_W-1:0] : '1;

  // Packet filter and end of packet
  logic        filter_ok;         // every header byte checked so far matched
  logic        pkt_accepted;      // filter passed at byte 24, cleared at tlast
  logic        end_pending;       // tlast was sampled last cycle, so publish the verdict
  logic        end_accepted;      // and that packet was accepted
  logic        tlast_bad;         // s_axis_tuser on the tlast beat
  logic [15:0] udp_csum_field;    // UDP checksum field, zero means no checksum

  // Byte 24 of a packet the filter accepts. A packet ending on byte 24 is not accepted.
  logic accept_now;
  assign accept_now = s_axis_tvalid && state == STRIP && pkt_idx == FILTER_VERDICT_IDX
                      && !(PKT_FILTER_EN && !filter_ok) && !s_axis_tlast;

  // UDP checksum, summed while the packet streams. It starts at byte 12 to take in the pseudo-header
  // addresses, and the UDP length is added twice because the pseudo-header repeats it.
  logic [31:0] csum_acc;       // running sum, ends the tightest timing path (rtl/README.md, Timing)
  logic [7:0]  csum_hold;      // high byte waiting for its low byte
  logic        csum_odd;       // csum_hold is full
  logic        csum_len_lo;    // pkt_idx == UDP_LEN_LO, one byte ahead so the add starts from a flop
  logic        csum_on;        // pkt_idx >= CSUM_START, one byte ahead for the same reason
  logic [15:0] csum_word;      // word completed by this byte, or an odd last byte padded with zero
  logic [16:0] csum_add;       // what is added to csum_acc this beat
  assign csum_word = csum_odd ? {csum_hold, s_axis_tdata} : {s_axis_tdata, 8'h00};
  assign csum_add  = csum_len_lo ? {csum_word, 1'b0} : {1'b0, csum_word};

  // Checksum verdict, from flops so no fold follows the adder in the same cycle. One fold of a
  // 32 bit sum is at most 17'h1_FFFE, so only 17'h0_FFFF and 17'h1_FFFE fold again to 16'hFFFF.
  logic [16:0] csum_fold;
  logic        csum_ok;
  assign csum_fold = {1'b0, csum_acc[15:0]} + {1'b0, csum_acc[31:16]};
  assign csum_ok   = (udp_csum_field == UDP_CSUM_NONE) || (csum_fold == CSUM_FOLD_ZERO_SUM)
                     // Never true. A fold of 17'h1_FFFE needs a sum over 4 GB, a UDP datagram holds 64 KB.
                     // verilator coverage_off
                     || (csum_fold == CSUM_FOLD_MAX);
                     // verilator coverage_on

  // Order table. The write port is used by the resolve FSM.
  always_ff @(posedge core_clk) begin
    if (ref_we) begin
      ref_table[ref_waddr] <= ref_wdata;
    end

    // Read straight from the order reference, there is no address register
    ref_rdata <= ref_table[order_ref[REF_ADDR_W-1:0]];
  end

  // Ingest FSM. Takes one byte per cycle and never stalls. It resets synchronously because these
  // registers drive the table address pins, and an asynchronous reset there can corrupt the RAM.
  always_ff @(posedge core_clk) begin
    if (!core_rst_n) begin
      state           <= IDLE;
      pkt_idx         <= 16'd0;
      csum_len_lo     <= 1'b0;
      csum_on         <= 1'b0;
      msg_count       <= 16'd0;
      wire_msg_len    <= 16'd0;
      wire_msg_len_m1 <= 16'd0;
      length_phase    <= 1'b0;
      msg_offset      <= 8'd0;
      msg_type        <= 8'd0;
      order_ref       <= 64'd0;
      new_ref         <= 64'd0;
      stock_locate    <= 16'd0;
      field_price     <= '0;
      field_shares    <= '0;
      field_side      <= 1'b0;
      udp_csum_field  <= 16'd0;
      csum_acc        <= 32'd0;
      csum_hold       <= 8'd0;
      csum_odd        <= 1'b0;
      msg_done        <= 1'b0;
      r_valid         <= 1'b1;
      filter_ok       <= 1'b0;
      pkt_accepted    <= 1'b0;
      end_pending     <= 1'b0;
      end_accepted    <= 1'b0;
      tlast_bad       <= 1'b0;
    end else begin
      msg_done    <= 1'b0;
      end_pending <= 1'b0;

      // The cycle after tlast. csum_acc holds the complete sum. A new packet may start
      // in this cycle, its IDLE reset of csum_acc lands after the verdict has read the old sum.
      if (end_pending) begin
        r_valid <= csum_ok;
      end

      if (s_axis_tvalid) begin

        // Checksum over the addresses and the UDP datagram, as 16 bit big-endian words
        if (csum_on) begin
          if (!csum_odd && !s_axis_tlast) begin
            csum_hold <= s_axis_tdata;
            csum_odd  <= 1'b1;
          end else begin
            csum_acc <= csum_acc + {15'h0, csum_add};
            csum_odd <= 1'b0;
          end
        end

        pkt_idx     <= pkt_idx + 16'd1;
        csum_len_lo <= (pkt_idx == 16'(UDP_LEN_LO - 1));
        // pkt_idx is 16'hFFFF only on the 65536th byte, longer than any IPv4 packet.
        // verilator coverage_off
        csum_on     <= (pkt_idx >= 16'(CSUM_START - 1)) && (pkt_idx != PKT_IDX_MAX);
        // verilator coverage_on

        case (state)

          // First byte of a packet, IPv4 byte 0. Resets the per-packet state.
          IDLE: begin
            pkt_idx     <= 16'd1;
            csum_len_lo <= 1'b0;
            csum_on     <= 1'b0;
            csum_acc    <= CSUM_SEED;
            csum_odd    <= 1'b0;
            csum_hold   <= 8'd0;
            filter_ok   <= (s_axis_tdata == IPV4_VER_IHL);
            state       <= STRIP;
          end

          // IP, UDP and MoldUDP64 headers. Keeps only the checksum field and the message count.
          STRIP: begin
            // Packet filter, one byte per cycle into filter_ok so no wide compare feeds a clock enable
            if (pkt_idx == IP_PROTO_IDX) begin
              filter_ok <= filter_ok && (s_axis_tdata == IPV4_PROTO_UDP);
            end

            if (pkt_idx == UDP_PORT_HI_IDX) begin
              filter_ok <= filter_ok && (s_axis_tdata == ITCH_UDP_PORT[15:8]);
            end

            if (pkt_idx == UDP_PORT_LO_IDX) begin
              filter_ok <= filter_ok && (s_axis_tdata == ITCH_UDP_PORT[7:0]);
            end

            // A future OUCH ingress path would branch off here for its own UDP port
            if (pkt_idx == FILTER_VERDICT_IDX) begin
              if (PKT_FILTER_EN && !filter_ok) begin
                state <= DRAIN;  // reject, swallow to tlast
              end else begin
                pkt_accepted <= 1'b1;
              end
            end

            case (pkt_idx)
              UDP_CSUM_HI_IDX, UDP_CSUM_LO_IDX:
                udp_csum_field <= {udp_csum_field[7:0], s_axis_tdata};
              MOLD_COUNT_HI_IDX, MOLD_COUNT_LO_IDX:
                msg_count <= {msg_count[7:0], s_axis_tdata};
              default: ;
            endcase

            if (pkt_idx == 16'(ENCAP_LEN - 1)) begin
              wire_msg_len <= 16'd0;
              length_phase <= 1'b0;
              state        <= MSG_LEN;
            end
          end

          // MoldUDP64 length of the next message, 2 bytes big-endian
          MSG_LEN: begin
            wire_msg_len    <= {wire_msg_len[7:0], s_axis_tdata};
            wire_msg_len_m1 <= {wire_msg_len[7:0], s_axis_tdata} - 16'd1;
            length_phase    <= ~length_phase;
            if (length_phase) begin
              state <= MSG_TYPE;  // the low byte was just read
            end
          end

          // ITCH message type, offset 0 of the message
          MSG_TYPE: begin
            msg_type     <= s_axis_tdata;
            msg_offset   <= 8'd1;
            order_ref    <= 64'd0;
            new_ref      <= 64'd0;
            stock_locate <= 16'd0;
            field_price  <= '0;
            field_shares <= '0;
            field_side   <= 1'b0;

            if (wire_msg_len <= 16'd1) begin
              // A 1 byte message is complete at once
              msg_done     <= 1'b1;
              msg_count    <= msg_count - 16'd1;
              length_phase <= 1'b0;
              state        <= (msg_count > 16'd1) ? MSG_LEN : DRAIN;
            end else begin
              state <= FIELD_EXTRACT;
            end
          end

          // Message body. Each byte goes into its field register, multi-byte fields by shift-in.
          FIELD_EXTRACT: begin
            msg_offset <= msg_offset + 8'd1;

            // Fields common to every supported message
            if (msg_offset == 8'(OFF_LOCATE_HI) || msg_offset == 8'(OFF_LOCATE_LO)) begin
              stock_locate <= {stock_locate[7:0], s_axis_tdata};
            end else if (msg_offset >= 8'(OFF_REF_FIRST) && msg_offset <= 8'(OFF_REF_LAST)) begin
              order_ref <= {order_ref[55:0], s_axis_tdata};
            end

            // Fields of one message type
            case (msg_type)
              ITCH_ADD_ORDER: begin
                // Offsets 24 to 31 are the stock name, unused because the symbol is the locate
                if (msg_offset == ADD_SIDE_OFF) begin
                  field_side <= (s_axis_tdata == "B") ? SIDE_BID : SIDE_ASK;
                end else if (msg_offset >= ADD_SHARES_FIRST_OFF
                         && msg_offset <= ADD_SHARES_LAST_OFF) begin
                  field_shares <= {field_shares[23:0], s_axis_tdata};
                end else if (msg_offset >= ADD_PRICE_FIRST_OFF
                         && msg_offset <= ADD_PRICE_LAST_OFF) begin
                  field_price <= {field_price[23:0], s_axis_tdata};
                end
              end

              ITCH_EXECUTED, ITCH_CANCEL: begin
                if (msg_offset >= CUT_SHARES_FIRST_OFF && msg_offset <= CUT_SHARES_LAST_OFF) begin
                  field_shares <= {field_shares[23:0], s_axis_tdata};
                end
              end

              ITCH_REPLACE: begin
                if (msg_offset >= NEW_REF_FIRST_OFF && msg_offset <= NEW_REF_LAST_OFF) begin
                  new_ref <= {new_ref[55:0], s_axis_tdata};
                end else if (msg_offset >= REP_SHARES_FIRST_OFF
                         && msg_offset <= REP_SHARES_LAST_OFF) begin
                  field_shares <= {field_shares[23:0], s_axis_tdata};
                end else if (msg_offset >= REP_PRICE_FIRST_OFF
                         && msg_offset <= REP_PRICE_LAST_OFF) begin
                  field_price <= {field_price[23:0], s_axis_tdata};
                end
              end

              default: ;  // Delete has nothing after the order reference
            endcase

            // Last byte of the message
            if ({8'h0, msg_offset} == wire_msg_len_m1) begin
              msg_done     <= 1'b1;
              msg_count    <= msg_count - 16'd1;
              wire_msg_len <= 16'd0;
              length_phase <= 1'b0;
              state        <= (msg_count > 16'd1) ? MSG_LEN : DRAIN;
            end
          end

          // Packet done or rejected, swallow the rest
          DRAIN: ;

          // Unreachable as states 6 and 7 are not used
          // verilator coverage_off
          default: state <= IDLE;
          // verilator coverage_on
        endcase

        // End of packet. The verdict is published next cycle through end_pending.
        if (s_axis_tlast) begin
          state           <= IDLE;
          pkt_idx         <= 16'd0;
          csum_len_lo     <= 1'b0;
          csum_on         <= 1'b0;
          end_pending     <= 1'b1;
          end_accepted    <= pkt_accepted;
          tlast_bad       <= s_axis_tuser;
          pkt_accepted    <= 1'b0;
        end
      end
    end
  end

  // Resolve registers
  res_state_e          res_state;
  book_update_t        update_q;          // output register, the update waiting for the book
  ref_entry_t          ref_rdata_q;       // table read data in a fabric flop, the RAM output is slow
  logic [QTY_W-1:0]    shares_diff_q;     // table shares minus message shares, registered for the E4 mux
  logic                shares_greater_q;  // table shares above message shares, registered for the E4 mux

  logic [REF_ADDR_W-1:0] clear_addr_q;  // table entry that R_CLEAR writes next

  // The message being resolved, copied at E1
  logic [7:0]          pending_type;
  logic [SYMBOL_W-1:0] pending_symbol;
  logic [PRICE_W-1:0]  pending_price;
  logic [QTY_W-1:0]    pending_shares;
  logic                pending_side;
  logic [63:0]         pending_ref;      // only the low REF_ADDR_W bits index the table
  logic [63:0]         pending_new_ref;

  // The output register is free when empty or being taken on this edge
  logic out_free;
  assign out_free = !m_axis_tvalid || m_axis_tready;

  // Packs a book update, the timestamp is sampled on the edge the register is loaded
  function automatic book_update_t make_update(input logic [SYMBOL_W-1:0] update_symbol,
                                               input logic [PRICE_W-1:0]  update_price,
                                               input logic [QTY_W-1:0]    update_quantity,
                                               input logic                update_side,
                                               input msg_type_e           update_type);
    book_update_t update;
    update.symbol_id = update_symbol;
    update.price     = update_price;
    update.quantity  = update_quantity;
    update.side      = update_side;
    update.msg_type  = update_type;
    update.timestamp = timestamp_now;
    return update;
  endfunction

  // Copy of the table read data. It has no reset because it is always written before
  // it is read, and a reset would land on the RAM output register pin.
  always_ff @(posedge core_clk) begin
    if (res_state == R_WAIT) begin
      ref_rdata_q <= ref_rdata;
    end
  end

  // Resolve FSM. Runs beside the ingest FSM. It resets synchronously because ref_waddr and
  // pending_ref drive the table address pins.
  always_ff @(posedge core_clk) begin
    if (!core_rst_n) begin
      res_state        <= R_CLEAR;
      clear_addr_q     <= '0;
      table_ready      <= 1'b0;
      m_axis_tvalid    <= 1'b0;
      update_q         <= '0;
      ref_we           <= 1'b0;
      ref_waddr        <= '0;
      ref_wdata        <= '0;
      shares_diff_q    <= '0;
      shares_greater_q <= 1'b0;
      pending_type     <= 8'd0;
      pending_symbol   <= '0;
      pending_price    <= '0;
      pending_shares   <= '0;
      pending_side     <= 1'b0;
      pending_ref      <= 64'd0;
      pending_new_ref  <= 64'd0;
    end else begin
      // The output register is held until the book takes it. A load below overrides this clear.
      if (m_axis_tready) begin
        m_axis_tvalid <= 1'b0;
      end
      ref_we <= 1'b0;

      case (res_state)

        R_CLEAR: begin
          ref_we       <= 1'b1;
          ref_waddr    <= clear_addr_q;
          ref_wdata    <= '0;
          clear_addr_q <= clear_addr_q + 1'b1;
          if (clear_addr_q == '1) begin
            table_ready <= 1'b1;
            res_state   <= R_IDLE;
          end
        end

        R_IDLE: begin
          if (msg_done) begin
            pending_type    <= msg_type;
            pending_symbol  <= field_symbol;
            pending_price   <= field_price;
            pending_shares  <= field_shares;
            pending_side    <= field_side;
            pending_ref     <= order_ref;
            pending_new_ref <= new_ref;

            if (msg_type == ITCH_ADD_ORDER) begin
              // An Add needs no table read. It is sent and written to the table on this
              // edge. The output register is always free here (see a_msg_done_out_free).
              update_q      <= make_update(field_symbol, field_price, field_shares, field_side, MSG_ADD);
              m_axis_tvalid <= 1'b1;
              ref_we        <= 1'b1;
              ref_waddr     <= order_ref[REF_ADDR_W-1:0];
              ref_wdata     <= '{valid: 1'b1, symbol_id: field_symbol, side: field_side,
                                 price: field_price, shares: field_shares};
            end else begin
              res_state <= R_WAIT;  // the table samples the address on this edge
            end
          end
        end

        // ref_rdata_q captures the table read on this edge
        R_WAIT: res_state <= R_READ;

        // ref_rdata_q is valid
        R_READ: begin
          case (pending_type)

            // Delete and Replace beat 1 reduce by the whole order. A Replace inherits
            // its side and symbol from the table, the message does not repeat them.
            ITCH_DELETE, ITCH_REPLACE: begin
              if (ref_rdata_q.valid) begin
                // Unreachable as msg_done needs a free output register (a_msg_done_out_free)
                // verilator coverage_off
                if (out_free) begin  // else wait here for the book
                // verilator coverage_on
                  update_q      <= make_update(ref_rdata_q.symbol_id, ref_rdata_q.price,
                                               ref_rdata_q.shares, ref_rdata_q.side, MSG_REDUCE);
                  m_axis_tvalid <= 1'b1;

                  // Retire the original reference
                  ref_we        <= 1'b1;
                  ref_waddr     <= pending_ref[REF_ADDR_W-1:0];
                  ref_wdata     <= '{valid: 1'b0, symbol_id: ref_rdata_q.symbol_id,
                                     side: ref_rdata_q.side, price: ref_rdata_q.price,
                                     shares: '0};

                  if (pending_type == ITCH_REPLACE) begin
                    pending_symbol <= ref_rdata_q.symbol_id;  // for beat 2
                    pending_side   <= ref_rdata_q.side;
                    res_state      <= R_U_NEW;
                  end else begin
                    res_state <= R_IDLE;
                  end
                end
              end else begin
                res_state <= R_IDLE;  // unknown order, send nothing
              end
            end

            // Executed and Cancel register the difference and the compare for E4
            ITCH_EXECUTED, ITCH_CANCEL: begin
              if (ref_rdata_q.valid) begin
                shares_diff_q    <= ref_rdata_q.shares - pending_shares;
                shares_greater_q <= (ref_rdata_q.shares > pending_shares);
                res_state        <= R_XE;
              end else begin
                res_state <= R_IDLE;  // unknown order, send nothing
              end
            end

            default: res_state <= R_IDLE;  // unsupported type, skipped
          endcase
        end

        // Executed and Cancel reduce by the smaller of the message shares and the shares
        // left, so an over-cancel removes only what the order had. The entry is invalid at 0.
        R_XE: begin
          // Unreachable as msg_done needs a free output register (a_msg_done_out_free)
          // verilator coverage_off
          if (out_free) begin
          // verilator coverage_on
            update_q      <= make_update(ref_rdata_q.symbol_id, ref_rdata_q.price,
                                         shares_greater_q ? pending_shares : ref_rdata_q.shares,
                                         ref_rdata_q.side, MSG_REDUCE);
            m_axis_tvalid <= 1'b1;

            ref_we        <= 1'b1;
            ref_waddr     <= pending_ref[REF_ADDR_W-1:0];
            ref_wdata     <= '{valid: shares_greater_q, symbol_id: ref_rdata_q.symbol_id,
                               side: ref_rdata_q.side, price: ref_rdata_q.price,
                               shares: shares_greater_q ? shares_diff_q : '0};
            res_state     <= R_IDLE;
          end
        end

        // Replace writes the new reference now, the old one used the write port on the last edge.
        // Beat 2, the ADD at the new price, goes out once beat 1 is taken. The write does not wait.
        R_U_NEW: begin
          ref_we    <= 1'b1;
          ref_waddr <= pending_new_ref[REF_ADDR_W-1:0];
          ref_wdata <= '{valid: 1'b1, symbol_id: pending_symbol, side: pending_side,
                         price: pending_price, shares: pending_shares};
          // Beat 1 is still in the output register here, so m_axis_tvalid is always high.
          // verilator coverage_off
          if (m_axis_tvalid && m_axis_tready) begin
          // verilator coverage_on
            update_q      <= make_update(pending_symbol, pending_price, pending_shares, pending_side, MSG_ADD);
            m_axis_tvalid <= 1'b1;
            res_state     <= R_IDLE;
          end else begin
            res_state <= R_U2;
          end
        end

        // Replace beat 2 when beat 1 is still waiting for the book
        R_U2: begin
          // Beat 1 is held until taken, so m_axis_tvalid is always high.
          // verilator coverage_off
          if (m_axis_tvalid && m_axis_tready) begin
          // verilator coverage_on
            update_q      <= make_update(pending_symbol, pending_price, pending_shares, pending_side, MSG_ADD);
            m_axis_tvalid <= 1'b1;
            res_state     <= R_IDLE;
          end
        end

        // Unreachable as state 7 is not used
        // verilator coverage_off
        default: res_state <= R_IDLE;
        // verilator coverage_on
      endcase
    end
  end

  // Frame verdict. One of frame_good and frame_bad pulses per accepted packet, bad if the RX MAC
  // flagged it or the checksum failed. The pulse waits until the book has taken its last update.
  logic verdict_pending;  // verdict known, waiting for the last update to be taken
  logic verdict_bad;      // that verdict, bad or not
  logic verdict_new;      // the verdict becomes known this cycle
  logic verdict_bad_now;  // the verdict, from this cycle or the register
  logic verdict_send;     // pulse the verdict this cycle
  assign verdict_new     = end_pending && end_accepted;
  assign verdict_bad_now = verdict_new ? (tlast_bad || !csum_ok) : verdict_bad;
  assign verdict_send    = (verdict_pending || verdict_new) && res_state == R_IDLE && !msg_done && !m_axis_tvalid;

  // frame_open is high from byte 24 of an accepted packet until its verdict pulse
  always_ff @(posedge core_clk) begin
    if (!core_rst_n) begin
      frame_open      <= 1'b0;
      frame_good      <= 1'b0;
      frame_bad       <= 1'b0;
      verdict_pending <= 1'b0;
      verdict_bad     <= 1'b0;
    end else begin
      frame_good <= 1'b0;
      frame_bad  <= 1'b0;

      if (accept_now) begin
        frame_open <= 1'b1;
      end

      if (verdict_send) begin
        frame_good      <= !verdict_bad_now;
        frame_bad       <= verdict_bad_now;
        frame_open      <= 1'b0;
        verdict_pending <= 1'b0;
      end else if (verdict_pending || verdict_new) begin
        verdict_pending <= 1'b1;
        verdict_bad     <= verdict_bad_now;
      end
    end
  end

  // Outputs
  assign m_axis_tdata  = update_q;
  assign s_axis_tready = 1'b1;  // one byte per cycle is faster than the 1 Gbps line rate

endmodule
