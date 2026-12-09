//==============================================================================
// cut_through_parser_tb  -  unit testbench for rtl/parser/cut_through_parser.sv
//
// Self-checking SystemVerilog testbench (Vivado xsim).
//
// Builds real IPv4/UDP/MoldUDP64/ITCH packets byte-by-byte (with a correctly
// computed UDP checksum), streams them in at 1 B/cycle, and checks the
// resolved price-level updates emitted to the Order Book Array.
//
// Coverage:
//   The book-side m_axis_tready model goes low for 9 cycles after each accepted
//   update (like the real book); P-i and P-k change it (see below).
//   P1  Add(bid), Add(ask), Executed(partial)  -> ADD, ADD, REDUCE(executed qty)
//   P2  Add, Replace, Cancel                   -> ADD, REDUCE+ADD, REDUCE
//         (Replace emits TWO beats and must INHERIT symbol/side from the
//          original reference -- the wire carries a deliberately WRONG locate)
//   P3  corrupted payload                      -> r_valid low, but the update
//         is still forwarded (FS-1 optimistic cut-through)
//   P-a wrong UDP port / P-b host reply datagram (port 50000) / P-c IPv4
//       protocol TCP / P-d garbage + truncated packets   -> packet filter drops
//       them: no update, no frame_open, no verdict, and the parser recovers
//   P-e unsupported ITCH type followed by an Add -> only the Add updates
//   P-f Cancel partial then full                 -> REDUCE, REDUCE
//   P-g UDP checksum: bad -> updates forwarded + one frame_bad pulse;
//       good / zero field -> frame_good
//   P-h ref aliasing (ref and ref+1024)          -> pins a known limitation
//   P-i FS-2 latency: last message byte -> m_axis_tvalid, per type A/E/X/D/U
//       (always-ready book: A 2, D 4, X/E 5, U beat 1 4)
//   P-j Cancel more than the order has left      -> REDUCE by what was left, a
//       second cancel emits nothing
//   P-k Replace while the book is busy           -> beat 1 held, then beat 2,
//       both in order; the new ref is live afterwards
//   P-l Partial cancel then Delete               -> REDUCE, REDUCE by the remainder
//   P-m Good one-Add frame: frame_open at byte 24, frame_good after the update
//       is taken; cycles from tlast to the pulse are printed and checked
//   P-n s_axis_tuser on tlast with a good checksum -> frame_bad; rejected
//       packet or one that ends before byte 24 -> no open, no pulse
//   P-o Frame ending with a Replace while the book is busy -> the pulse comes
//       only after beat 2 is accepted
//
// Non-Add messages carry a deliberately bogus Stock Locate (99) to prove the
// parser recovers symbol/side/price from the Order Reference Table rather than
// from the wire.
//==============================================================================

`timescale 1ns/1ps

module cut_through_parser_tb
  import ct_pkg::*;
;

  //--------------------------------------------------------------------------
  // Network constants used to build packets (must satisfy the DUT's parsing)
  //--------------------------------------------------------------------------
  // Host 192.168.0.2 sends ITCH to the FPGA 192.168.0.1, UDP port 50001.
  localparam logic [31:0] SRC_IP   = 32'hC0A8_0002;   // 192.168.0.2
  localparam logic [31:0] DST_IP   = 32'hC0A8_0001;   // 192.168.0.1
  localparam logic [15:0] SRC_PORT = 16'd1234;
  localparam logic [15:0] DST_PORT = 16'd50001;

  // Header knobs for the filter tests; restored by reset_knobs().
  logic [15:0] k_dst_port = DST_PORT;
  logic [7:0]  k_proto    = 8'd17;

  //--------------------------------------------------------------------------
  // Clock / reset / DUT
  //--------------------------------------------------------------------------
  logic core_clk;
  logic core_rst_n;

  logic [7:0]               s_axis_tdata;
  logic                     s_axis_tvalid;
  logic                     s_axis_tlast;
  logic                     s_axis_tuser;
  logic                     s_axis_tready;
  logic [TIMESTAMP_W-1:0]   timestamp_now;
  logic [BOOK_UPDATE_W-1:0] m_axis_tdata;
  logic                     m_axis_tvalid;
  logic                     m_axis_tready;
  logic                     r_valid;
  logic                     frame_open;
  logic                     frame_good;
  logic                     frame_bad;

  initial core_clk = 1'b0;
  always #(CORE_PERIOD_NS/2.0) core_clk = ~core_clk;

  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) timestamp_now <= 16'd0;
    else             timestamp_now <= timestamp_now + 16'd1;
  end

  cut_through_parser dut (
    .core_clk      (core_clk),
    .core_rst_n    (core_rst_n),
    .s_axis_tdata  (s_axis_tdata),
    .s_axis_tvalid (s_axis_tvalid),
    .s_axis_tlast  (s_axis_tlast),
    .s_axis_tuser  (s_axis_tuser),
    .s_axis_tready (s_axis_tready),
    .timestamp_now (timestamp_now),
    .m_axis_tdata  (m_axis_tdata),
    .m_axis_tvalid (m_axis_tvalid),
    .m_axis_tready (m_axis_tready),
    .r_valid      (r_valid),
    .frame_open    (frame_open),
    .frame_good    (frame_good),
    .frame_bad     (frame_bad)
  );

  //--------------------------------------------------------------------------
  // Scoreboard
  //--------------------------------------------------------------------------
  int unsigned checks = 0;
  int unsigned errors = 0;

  task automatic check_int(input string name, input int got, input int exp);
    checks++;
    if (got !== exp) begin
      errors++;
      $display("  [FAIL] %-40s got=%0d exp=%0d", name, got, exp);
    end
  endtask

  //--------------------------------------------------------------------------
  // Emitted-update capture
  //--------------------------------------------------------------------------
  book_update_t cap_upd [0:63];
  logic [15:0]  cap_ts  [0:63];
  int           cap_cyc [0:63];     // posedge number at which each update was seen
  int           cap_n;

  // Cycle bookkeeping (all in the one block below so the ordering is defined).
  //   cyc          posedge counter
  //   beat_n       index of the current s_axis beat within its packet
  //   lat_target   beat index whose sampling edge is recorded in lat_beat_cyc
  //   tlast_cyc    edge at which the last tlast beat was sampled
  //   open_n       rising edges of frame_open seen; open_cyc = edge of the latest
  //   good_n/bad_n frame_good / frame_bad pulses seen; *_cyc = edge of the latest
  //   acc_cyc      edge at which the book last took an update
  //   (an edge number is the edge at which the bench SEES a signal high)
  int unsigned  cyc        = 0;
  int           beat_n     = 0;
  int           lat_target = -1;
  int           lat_beat_cyc = 0;
  int           tlast_cyc  = 0;
  int           open_n     = 0;
  int           open_cyc   = 0;
  int           good_n     = 0;
  int           good_cyc   = 0;
  int           bad_n      = 0;
  int           bad_cyc    = 0;
  int           acc_cyc    = 0;
  logic         open_q     = 1'b0;

  task automatic clr_verdicts();
    open_n = 0; good_n = 0; bad_n = 0;
  endtask

  // Book-side tready model. Like the real book, tready goes low for
  // BOOK_BUSY_CYCLES cycles after it accepts an update. tready_always = 1 gives
  // an always-ready book. busy_cnt is updated at posedge, tready at negedge, so
  // the DUT and this bench see the same value at every edge.
  // 9 = the book's states between accepting an update and returning to IDLE
  // (LOAD, four search stages, SHIFT, WRITE_COMMIT, STORE_CMP, STORE).
  localparam int BOOK_BUSY_CYCLES = 9;
  int  busy_cnt       = 0;
  int  upd_pend       = 0;
  bit  tready_always  = 1'b0;
  bit  tready_block   = 1'b0;   // 1 = book stuck busy (tready forced low)
  initial m_axis_tready = 1'b1;
  always @(negedge core_clk)
    m_axis_tready = !tready_block && (tready_always || (busy_cnt == 0));

  always @(posedge core_clk) begin
    cyc = cyc + 1;
    if (core_rst_n && s_axis_tvalid) begin
      if (beat_n == lat_target) lat_beat_cyc = int'(cyc);
      if (s_axis_tlast) begin
        tlast_cyc = int'(cyc);
        beat_n    = 0;
      end else begin
        beat_n    = beat_n + 1;
      end
    end
    // Record each update once, the first edge it is seen high (a held update is
    // not recorded again; the next update may follow with tvalid still high).
    if (core_rst_n && m_axis_tvalid) begin
      if (!upd_pend) begin
        cap_upd[cap_n] = book_update_t'(m_axis_tdata);
        cap_ts [cap_n] = timestamp_now;
        cap_cyc[cap_n] = int'(cyc);
        cap_n          = cap_n + 1;
      end
      upd_pend = !m_axis_tready;         // still waiting for the book
    end
    if (core_rst_n && m_axis_tvalid && m_axis_tready) begin
      busy_cnt = tready_always ? 0 : BOOK_BUSY_CYCLES;   // update accepted
      acc_cyc  = int'(cyc);
    end else if (busy_cnt > 0)
      busy_cnt = busy_cnt - 1;
    if (core_rst_n && frame_open && !open_q) begin
      open_n   = open_n + 1;
      open_cyc = int'(cyc);
    end
    if (core_rst_n && frame_good) begin
      good_n   = good_n + 1;
      good_cyc = int'(cyc);
    end
    if (core_rst_n && frame_bad) begin
      bad_n    = bad_n + 1;
      bad_cyc  = int'(cyc);
    end
    open_q = frame_open;
  end

  //--------------------------------------------------------------------------
  // Packet builder
  //--------------------------------------------------------------------------
  logic [7:0] pkt [0:2047];
  int         pkt_len;

  task automatic put8 (input logic [7:0]  v); pkt[pkt_len] = v; pkt_len++; endtask
  task automatic put16(input logic [15:0] v); put8(v[15:8]);  put8(v[7:0]);   endtask
  task automatic put32(input logic [31:0] v); put16(v[31:16]); put16(v[15:0]); endtask
  task automatic put48(input logic [47:0] v); put16(v[47:32]); put32(v[31:0]); endtask
  task automatic put64(input logic [63:0] v); put32(v[63:32]); put32(v[31:0]); endtask

  // IPv4 (20) + UDP (8) = 28 bytes. Protocol and UDP dst port come from the
  // k_proto / k_dst_port knobs so the filter tests can vary them.
  task automatic put_ipudp_hdr();
    pkt_len = 0;
    // ---- IPv4 ----
    put8(8'h45); put8(8'h00);
    put16(16'd0);                 // [2:3]  total length   (patched)
    put16(16'd0);                 // [4:5]  identification
    put16(16'h4000);              // [6:7]  DF
    put8(8'd64); put8(k_proto);   // TTL, protocol (17 = UDP)
    put16(16'd0);                 // [10:11] IP checksum (not checked by DUT)
    put32(SRC_IP); put32(DST_IP);
    // ---- UDP ----
    put16(SRC_PORT); put16(k_dst_port);
    put16(16'd0);                 // [24:25] UDP length   (patched)
    put16(16'd0);                 // [26:27] UDP checksum (patched)
  endtask

  task automatic reset_knobs();
    k_dst_port = DST_PORT;
    k_proto    = 8'd17;
  endtask

  // IPv4 (20) + UDP (8) + MoldUDP64 (20) = 48 bytes of encapsulation.
  task automatic build_encap(input logic [15:0] num_msgs);
    put_ipudp_hdr();
    // ---- MoldUDP64 ----
    for (int i = 0; i < 10; i++) put8(8'h20);   // session (10 B, spaces)
    put64(64'd1);                               // sequence number
    put16(num_msgs);                            // message count
  endtask

  // ---- ITCH message builders (each prefixed by the MoldUDP64 length) ------
  task automatic itch_add(input logic [15:0] locate, input logic [63:0] ref_num,
                          input logic [7:0]  side_ch, input logic [31:0] shares,
                          input logic [63:0] stock,  input logic [31:0] price);
    put16(16'd36);
    put8("A"); put16(locate); put16(16'd0); put48(48'd0);
    put64(ref_num); put8(side_ch); put32(shares); put64(stock); put32(price);
  endtask

  task automatic itch_exec(input logic [15:0] locate, input logic [63:0] ref_num,
                           input logic [31:0] exec_shares);
    put16(16'd31);
    put8("E"); put16(locate); put16(16'd0); put48(48'd0);
    put64(ref_num); put32(exec_shares); put64(64'd0);
  endtask

  task automatic itch_cancel(input logic [15:0] locate, input logic [63:0] ref_num,
                             input logic [31:0] canc_shares);
    put16(16'd23);
    put8("X"); put16(locate); put16(16'd0); put48(48'd0);
    put64(ref_num); put32(canc_shares);
  endtask

  task automatic itch_delete(input logic [15:0] locate, input logic [63:0] ref_num);
    put16(16'd19);
    put8("D"); put16(locate); put16(16'd0); put48(48'd0); put64(ref_num);
  endtask

  task automatic itch_replace(input logic [15:0] locate, input logic [63:0] orig_ref,
                              input logic [63:0] new_ref, input logic [31:0] shares,
                              input logic [31:0] price);
    put16(16'd35);
    put8("U"); put16(locate); put16(16'd0); put48(48'd0);
    put64(orig_ref); put64(new_ref); put32(shares); put32(price);
  endtask

  // Patch lengths and compute the UDP checksum over pseudo-header + datagram.
  task automatic finalize_packet();
    int unsigned sum;
    int          udp_l;
    logic [15:0] csum;
    logic [7:0]  hi, lo;

    pkt[2]  = 8'(pkt_len >> 8);  pkt[3]  = 8'(pkt_len);
    udp_l   = pkt_len - 20;
    pkt[24] = 8'(udp_l >> 8);    pkt[25] = 8'(udp_l);
    pkt[26] = 8'h00;             pkt[27] = 8'h00;   // zero before computing

    sum  = 0;
    sum += 32'(SRC_IP[31:16]); sum += 32'(SRC_IP[15:0]);
    sum += 32'(DST_IP[31:16]); sum += 32'(DST_IP[15:0]);
    sum += 32'h0000_0011;
    sum += 32'(udp_l);
    for (int i = 20; i < pkt_len; i += 2) begin
      hi   = pkt[i];
      lo   = (i + 1 < pkt_len) ? pkt[i+1] : 8'h00;
      sum += 32'({hi, lo});
    end
    sum  = (sum & 32'h0000_FFFF) + (sum >> 16);
    sum  = (sum & 32'h0000_FFFF) + (sum >> 16);
    csum = ~sum[15:0];
    if (csum == 16'h0000) csum = 16'hFFFF;          // RFC 768
    pkt[26] = csum[15:8];  pkt[27] = csum[7:0];
  endtask

  // Knobs for the frame verdict tests: k_tuser is the RX MAC error bit sent on
  // the tlast beat; k_block_beat forces the book busy from that beat on.
  bit k_tuser      = 1'b0;
  int k_block_beat = -1;

  // Stream the packet in at 1 byte per cycle, tlast on the final byte.
  task automatic send_packet();
    @(negedge core_clk);
    for (int i = 0; i < pkt_len; i++) begin
      s_axis_tdata  = pkt[i];
      s_axis_tvalid = 1'b1;
      s_axis_tlast  = (i == pkt_len - 1);
      s_axis_tuser  = (i == pkt_len - 1) && k_tuser;
      if (i == k_block_beat) tready_block = 1'b1;
      @(negedge core_clk);
    end
    s_axis_tvalid = 1'b0;
    s_axis_tlast  = 1'b0;
    s_axis_tuser  = 1'b0;
    s_axis_tdata  = 8'h00;
    repeat (12) @(posedge core_clk);   // let the resolve/emit pipeline drain
  endtask

  //--------------------------------------------------------------------------
  // Expectation helper
  //--------------------------------------------------------------------------
  task automatic expect_upd(input int idx, input string label,
                            input logic [7:0]  sym,  input logic side,
                            input logic [31:0] price, input logic [31:0] qty,
                            input msg_type_e   mt);
    book_update_t u;
    u = cap_upd[idx];
    check_int({label, " symbol_id"}, int'(u.symbol_id), int'(sym));
    check_int({label, " side"},      int'(u.side),      int'(side));
    check_int({label, " price"},     int'(u.price),     int'(price));
    check_int({label, " quantity"},  int'(u.quantity),  int'(qty));
    check_int({label, " msg_type"},  int'(u.msg_type),  int'(mt));
    // timestamp is registered one cycle before the strobe is observed
    check_int({label, " timestamp"}, int'(u.timestamp), int'(cap_ts[idx]) - 1);
  endtask

  //--------------------------------------------------------------------------
  // Helpers for the filter / latency tests
  //--------------------------------------------------------------------------
  localparam logic [63:0] STOCK = 64'h4141_504C_2020_2020;   // "AAPL    "

  // FS-2 measured latency (spec asks 1 cycle; Adds within 2 cycles)
  // Cycles from the edge sampling the message's last byte to the edge at which
  // m_axis_tvalid is first seen high for that message.
  // With an always-ready book: A 2, D 4, X/E 5, U beat 1 (the REDUCE) 4.
  localparam int LAT_A = 2;
  localparam int LAT_E = 5;
  localparam int LAT_X = 5;
  localparam int LAT_D = 4;
  localparam int LAT_U = 4;

  int lat_tgt, lat_a, lat_e, lat_x, lat_d, lat_u;

  // Deterministic pseudo-random bytes (no $urandom, so runs are repeatable).
  logic [31:0] rng_state = 32'hC0FF_EE01;
  function automatic logic [7:0] rnd8();
    rng_state = rng_state * 32'd1664525 + 32'd1013904223;
    return rng_state[23:16];
  endfunction

  // Send a clean Delete for `ref_num` on the real port and leave its result in
  // cap_n: 0 means the reference was not live.
  task automatic send_delete_probe(input logic [63:0] ref_num);
    cap_n = 0;
    build_encap(16'd1);
    itch_delete(16'd99, ref_num);
    finalize_packet();
    send_packet();
  endtask

  // Send the finalised packet and measure the latency (see LAT_* above) of the
  // message whose last byte is beat `tgt`. lat = -1 if no update appeared.
  task automatic send_measured(input int tgt, output int lat);
    cap_n      = 0;
    lat_target = tgt;
    send_packet();
    lat_target = -1;
    lat        = (cap_n > 0) ? (cap_cyc[0] - lat_beat_cyc) : -1;
  endtask

  //--------------------------------------------------------------------------
  // Test sequence
  //--------------------------------------------------------------------------
  initial begin
    s_axis_tdata  = 8'h00;
    s_axis_tvalid = 1'b0;
    s_axis_tlast  = 1'b0;
    s_axis_tuser  = 1'b0;
    cap_n         = 0;

    core_rst_n = 1'b0;
    repeat (5) @(posedge core_clk);
    @(negedge core_clk);
    core_rst_n = 1'b1;
    repeat (2) @(posedge core_clk);

    check_int("s_axis_tready tied high", int'(s_axis_tready), 1);

    //------------------------------------------------------------------ P1
    // Add bid (ref 100, 500 @ 1,000,000), Add ask (ref 101, 300 @ 1,010,000),
    // then execute 200 of ref 100 -> 300 remaining.
    $display("\n[P1] Add(bid) + Add(ask) + Executed(partial)");
    cap_n = 0;
    build_encap(16'd3);
    itch_add   (16'd1,  64'd100, "B", 32'd500, 64'h4141_504C_2020_2020, 32'd1000000);
    itch_add   (16'd1,  64'd101, "S", 32'd300, 64'h4141_504C_2020_2020, 32'd1010000);
    itch_exec  (16'd99, 64'd100, 32'd200);      // bogus locate on purpose
    finalize_packet();
    pkt[10] = 8'hA5;  pkt[11] = 8'h3C;   // non-zero IP header checksum: not part of the UDP sum
    send_packet();

    check_int("P1 update count", cap_n, 3);
    check_int("P1 r_valid (good checksum)", int'(r_valid), 1);
    expect_upd(0, "P1.add-bid", 8'd1, SIDE_BID, 32'd1000000, 32'd500, MSG_ADD);
    expect_upd(1, "P1.add-ask", 8'd1, SIDE_ASK, 32'd1010000, 32'd300, MSG_ADD);
    // resolved from the ref table, NOT from the bogus locate on the wire
    expect_upd(2, "P1.exec",    8'd1, SIDE_BID, 32'd1000000, 32'd200, MSG_REDUCE);

    //------------------------------------------------------------------ P2
    // Add (ref 200, 400 @ 2,000,000), Replace -> ref 201, 250 @ 2,050,000,
    // then cancel 100 of ref 201 -> 150 remaining.
    $display("\n[P2] Add + Replace(2 beats, inherited identity) + Cancel");
    cap_n = 0;
    build_encap(16'd3);
    itch_add    (16'd2,  64'd200, "B", 32'd400, 64'h4D53_4654_2020_2020, 32'd2000000);
    itch_replace(16'd99, 64'd200, 64'd201, 32'd250, 32'd2050000);
    itch_cancel (16'd99, 64'd201, 32'd100);
    finalize_packet();
    send_packet();

    check_int("P2 update count", cap_n, 4);
    check_int("P2 r_valid (good checksum)", int'(r_valid), 1);
    expect_upd(0, "P2.add",      8'd2, SIDE_BID, 32'd2000000, 32'd400, MSG_ADD);
    // Replace beat 1: remove the old level (identity inherited from ref 200)
    expect_upd(1, "P2.repl-del", 8'd2, SIDE_BID, 32'd2000000, 32'd400, MSG_REDUCE);
    // Replace beat 2: add the new level, still symbol 2 / bid despite locate 99
    expect_upd(2, "P2.repl-add", 8'd2, SIDE_BID, 32'd2050000, 32'd250, MSG_ADD);
    expect_upd(3, "P2.cancel",   8'd2, SIDE_BID, 32'd2050000, 32'd100, MSG_REDUCE);

    //------------------------------------------------------------------ P3
    // Corrupt a payload byte AFTER the checksum was computed. The update must
    // still be forwarded (cut-through is optimistic); only r_valid drops.
    $display("\n[P3] Corrupted payload -> r_valid low, update still forwarded");
    cap_n = 0;
    build_encap(16'd1);
    itch_add(16'd3, 64'd300, "B", 32'd700, 64'h5445_5354_2020_2020, 32'd3000000);
    finalize_packet();
    pkt[60] = pkt[60] ^ 8'hFF;      // flip a byte inside the ITCH message
    send_packet();

    check_int("P3 r_valid (corrupt)", int'(r_valid), 0);
    check_int("P3 update still forwarded", cap_n, 1);

    //------------------------------------------------------------------ P4
    // A clean packet after a corrupt one must restore r_valid.
    $display("\n[P4] Recovery: clean packet restores r_valid");
    cap_n = 0;
    build_encap(16'd1);
    itch_delete(16'd99, 64'd300);   // deletes the order added in P3
    finalize_packet();
    send_packet();

    check_int("P4 r_valid restored", int'(r_valid), 1);
    check_int("P4 update count", cap_n, 1);
    expect_upd(0, "P4.delete", 8'd3, SIDE_BID, 32'd3000000, 32'd700, MSG_REDUCE);


    //==================================================================
    // Packet filter, frame verdict, FS-2 latency (P-a .. P-i)
    //==================================================================

    //------------------------------------------------------------------ P-a
    // A well-formed ITCH Add sent to the wrong UDP port must be ignored. The
    // follow-up Delete proves the Add never reached the reference table.
    $display("\n[P-a] wrong UDP dst port (1234) -> filtered");
    cap_n = 0; clr_verdicts();
    k_dst_port = 16'd1234;
    build_encap(16'd1);
    itch_add(16'd10, 64'd1000, "B", 32'd100, STOCK, 32'd5000000);
    finalize_packet();
    send_packet();
    reset_knobs();
    check_int("P-a no update (wrong UDP port)",  cap_n,  0);
    check_int("P-a no open, no verdict",         open_n + good_n + bad_n, 0);
    send_delete_probe(64'd1000);
    check_int("P-a ref table untouched (Delete of ref 1000 silent)", cap_n, 0);

    //------------------------------------------------------------------ P-b
    // The host's 25-byte reply datagram: IPv4/UDP to port 50000 with arbitrary
    // payload. The payload is shaped so an UNFILTERED parser would decode a
    // 1-byte Add (count 1 at bytes 46-47, length 1 at 48-49, type 'A' at 50) and
    // emit an all-zero ADD, so this check fails if the filter is bypassed.
    $display("\n[P-b] host reply datagram (UDP port 50000, 25 B payload) -> filtered");
    cap_n = 0; clr_verdicts();
    k_dst_port = 16'd50000;
    put_ipudp_hdr();
    for (int i = 0; i < 25; i++) put8(rnd8());
    pkt[28 + 18] = 8'h00; pkt[28 + 19] = 8'h01;     // "message count" = 1
    pkt[28 + 20] = 8'h00; pkt[28 + 21] = 8'h01;     // "message length" = 1
    pkt[28 + 22] = "A";                             // "message type"
    finalize_packet();
    check_int("P-b datagram length is 28 + 25", pkt_len, 53);
    send_packet();
    reset_knobs();
    check_int("P-b no update (reply datagram)",  cap_n,  0);
    check_int("P-b no open, no verdict",         open_n + good_n + bad_n, 0);

    //------------------------------------------------------------------ P-c
    // IPv4 protocol 6 (TCP), otherwise a valid ITCH Add on port 50001.
    $display("\n[P-c] IPv4 protocol TCP with ITCH-looking payload -> filtered");
    cap_n = 0; clr_verdicts();
    k_proto = 8'd6;
    build_encap(16'd1);
    itch_add(16'd10, 64'd1010, "B", 32'd100, STOCK, 32'd5000000);
    finalize_packet();
    send_packet();
    reset_knobs();
    check_int("P-c no update (protocol TCP)",    cap_n,  0);
    check_int("P-c no open, no verdict",         open_n + good_n + bad_n, 0);
    send_delete_probe(64'd1010);
    check_int("P-c ref table untouched (Delete of ref 1010 silent)", cap_n, 0);

    //------------------------------------------------------------------ P-d
    // Garbage and truncated packets, then a good packet.
    $display("\n[P-d] garbage / truncated packets -> no update, parser recovers");
    cap_n = 0; clr_verdicts();
    pkt_len = 0;
    for (int i = 0; i < 28; i++) put8(rnd8());
    pkt[0] = 8'h00;                         // not IPv4, whatever else is random
    send_packet();
    pkt_len = 0;
    for (int i = 0; i < 40; i++) put8(rnd8());
    send_packet();
    check_int("P-d no update (garbage 28 B / 40 B)", cap_n,  0);
    check_int("P-d no open, no verdict (garbage)",   open_n + good_n + bad_n, 0);

    // Header accepted, then tlast arrives in the middle of an ITCH message.
    build_encap(16'd1);
    itch_add(16'd10, 64'd1020, "B", 32'd100, STOCK, 32'd5000000);
    finalize_packet();
    pkt_len = 60;
    send_packet();
    check_int("P-d no update (truncated mid-message)", cap_n, 0);

    // A good packet right after must parse normally.
    build_encap(16'd1);
    itch_add(16'd12, 64'd1030, "S", 32'd250, STOCK, 32'd6000000);
    finalize_packet();
    send_packet();
    check_int("P-d recovery: update count", cap_n, 1);
    check_int("P-d recovery: r_valid",      int'(r_valid), 1);
    expect_upd(0, "P-d.recover", 8'd12, SIDE_ASK, 32'd6000000, 32'd250, MSG_ADD);

    //------------------------------------------------------------------ P-e
    // Unsupported ITCH type ('S' System Event, 12 B) then an Add in the same
    // packet: only the Add produces an update.
    $display("\n[P-e] unsupported type 'S' then Add -> only the Add updates");
    cap_n = 0; clr_verdicts();
    build_encap(16'd2);
    put16(16'd12);
    put8("S"); put16(16'd0); put16(16'd0); put48(48'd0); put8("O");
    itch_add(16'd13, 64'd1040, "B", 32'd75, STOCK, 32'd7000000);
    finalize_packet();
    send_packet();
    check_int("P-e update count",  cap_n,  1);
    check_int("P-e r_valid",       int'(r_valid), 1);
    expect_upd(0, "P-e.add", 8'd13, SIDE_BID, 32'd7000000, 32'd75, MSG_ADD);

    //------------------------------------------------------------------ P-f
    // Cancel partial then full. (P2 already covers a partial cancel; the full
    // cancel -> DELETE case was not covered at unit level.)
    $display("\n[P-f] Add, Cancel partial, Cancel remainder -> ADD, REDUCE, REDUCE");
    cap_n = 0; clr_verdicts();
    build_encap(16'd3);
    itch_add   (16'd14, 64'd1050, "B", 32'd500, STOCK, 32'd1500000);
    itch_cancel(16'd99, 64'd1050, 32'd200);
    itch_cancel(16'd99, 64'd1050, 32'd300);
    finalize_packet();
    send_packet();
    check_int("P-f update count", cap_n, 3);
    expect_upd(0, "P-f.add",         8'd14, SIDE_BID, 32'd1500000, 32'd500, MSG_ADD);
    expect_upd(1, "P-f.cancel-part", 8'd14, SIDE_BID, 32'd1500000, 32'd200, MSG_REDUCE);
    expect_upd(2, "P-f.cancel-full", 8'd14, SIDE_BID, 32'd1500000, 32'd300, MSG_REDUCE);

    //------------------------------------------------------------------ P-g
    // UDP checksum failure on an ACCEPTED packet: updates are still forwarded
    // (optimistic) and exactly one frame_bad pulse follows the tlast.
    $display("\n[P-g] UDP checksum -> frame_bad (bad), frame_good (good / zero)");
    // g1: bad checksum
    cap_n = 0; clr_verdicts();
    build_encap(16'd1);
    itch_add(16'd15, 64'd1060, "B", 32'd10, STOCK, 32'd8000000);
    finalize_packet();
    pkt[26] = pkt[26] ^ 8'hFF;
    send_packet();
    check_int("P-g bad csum: update still forwarded", cap_n,  1);
    check_int("P-g bad csum: r_valid low",            int'(r_valid), 0);
    check_int("P-g bad csum: one frame_bad pulse",    bad_n,  1);
    check_int("P-g bad csum: no frame_good",          good_n, 0);
    check_int("P-g bad csum: one frame_open",         open_n, 1);
    // g2: good checksum
    cap_n = 0; clr_verdicts();
    build_encap(16'd1);
    itch_add(16'd15, 64'd1061, "B", 32'd10, STOCK, 32'd8000000);
    finalize_packet();
    send_packet();
    check_int("P-g good csum: update forwarded",      cap_n,  1);
    check_int("P-g good csum: r_valid high",          int'(r_valid), 1);
    check_int("P-g good csum: one frame_good",        good_n, 1);
    check_int("P-g good csum: no frame_bad",          bad_n,  0);
    // g3: zero checksum field means "no checksum"
    cap_n = 0; clr_verdicts();
    build_encap(16'd1);
    itch_add(16'd15, 64'd1062, "B", 32'd10, STOCK, 32'd8000000);
    finalize_packet();
    pkt[26] = 8'h00; pkt[27] = 8'h00;
    send_packet();
    check_int("P-g zero csum: update forwarded",      cap_n,  1);
    check_int("P-g zero csum: r_valid high",          int'(r_valid), 1);
    check_int("P-g zero csum: one frame_good",        good_n, 1);
    check_int("P-g zero csum: no frame_bad",          bad_n,  0);
    // g4: a REJECTED packet with a bad checksum opens no frame and sends no verdict
    cap_n = 0; clr_verdicts();
    k_dst_port = 16'd1234;
    build_encap(16'd1);
    itch_add(16'd15, 64'd1063, "B", 32'd10, STOCK, 32'd8000000);
    finalize_packet();
    pkt[26] = pkt[26] ^ 8'hFF;
    send_packet();
    reset_knobs();
    check_int("P-g rejected + bad csum: no update",       cap_n,  0);
    check_int("P-g rejected + bad csum: no open, no verdict", open_n + good_n + bad_n, 0);
    // g5: a back-to-back pair of bad packets gives two separate pulses
    cap_n = 0; clr_verdicts();
    for (int k = 0; k < 2; k++) begin
      build_encap(16'd1);
      itch_add(16'd15, 64'd1064 + k, "B", 32'd10, STOCK, 32'd8000000);
      finalize_packet();
      pkt[27] = pkt[27] ^ 8'h5A;
      send_packet();
    end
    check_int("P-g two bad packets: two pulses", bad_n, 2);

    //------------------------------------------------------------------ P-h
    // Reference aliasing. The ref table is direct-indexed by ref[9:0], so ref 5
    // and ref 5+1024 share a slot; Delete(5) then resolves against whichever
    // Add landed last.
    $display("\n[P-h] ref aliasing: Add 5, Add 1029, Delete 5");
    cap_n = 0; clr_verdicts();
    build_encap(16'd3);
    itch_add   (16'd6, 64'd5,    "B", 32'd111, STOCK, 32'd4000000);
    itch_add   (16'd7,  64'd1029, "S", 32'd222, STOCK, 32'd4100000);
    itch_delete(16'd99, 64'd5);
    finalize_packet();
    send_packet();
    // pins known limitation: ref table is direct-indexed by ref[9:0], no collision detection (TODO.md)
    check_int("P-h update count (Delete resolves)", cap_n, 3);
    expect_upd(0, "P-h.add-5",    8'd6, SIDE_BID, 32'd4000000, 32'd111, MSG_ADD);
    expect_upd(1, "P-h.add-1029", 8'd7, SIDE_ASK, 32'd4100000, 32'd222, MSG_ADD);
    // Delete(ref 5) removes the level of the LATER Add (ref 1029), not ref 5's own.
    expect_upd(2, "P-h.delete-5 (aliased to ref 1029)", 8'd7, SIDE_ASK, 32'd4100000, 32'd222, MSG_REDUCE);

    //------------------------------------------------------------------ P-i
    // FS-2 latency: from the sampling edge of the s_axis beat carrying the
    // message's LAST byte to the edge at which the TB sees m_axis_tvalid high
    // for that message (first beat for Replace). Two padding bytes follow each
    // message so its last byte is not the tlast beat.
    $display("\n[P-i] FS-2 latency, last message byte -> m_axis_tvalid");
    // always-ready book for this test, so latency is not hidden by tready
    tready_always = 1'b1;
    // seed the reference table
    cap_n = 0;
    build_encap(16'd4);
    itch_add(16'd20, 64'd1501, "B", 32'd400, STOCK, 32'd2500000);
    itch_add(16'd20, 64'd1502, "B", 32'd400, STOCK, 32'd2510000);
    itch_add(16'd20, 64'd1503, "B", 32'd400, STOCK, 32'd2520000);
    itch_add(16'd20, 64'd1504, "B", 32'd400, STOCK, 32'd2530000);
    finalize_packet();
    send_packet();
    check_int("P-i seed update count", cap_n, 4);

    // A
    build_encap(16'd1);
    itch_add(16'd20, 64'd1500, "B", 32'd400, STOCK, 32'd2540000);
    lat_tgt = pkt_len - 1;  put8(8'h00); put8(8'h00);
    finalize_packet();
    send_measured(lat_tgt, lat_a);
    check_int("P-i A update count", cap_n, 1);
    // E
    build_encap(16'd1);
    itch_exec(16'd99, 64'd1501, 32'd100);
    lat_tgt = pkt_len - 1;  put8(8'h00); put8(8'h00);
    finalize_packet();
    send_measured(lat_tgt, lat_e);
    check_int("P-i E update count", cap_n, 1);
    // X
    build_encap(16'd1);
    itch_cancel(16'd99, 64'd1502, 32'd100);
    lat_tgt = pkt_len - 1;  put8(8'h00); put8(8'h00);
    finalize_packet();
    send_measured(lat_tgt, lat_x);
    check_int("P-i X update count", cap_n, 1);
    // D
    build_encap(16'd1);
    itch_delete(16'd99, 64'd1503);
    lat_tgt = pkt_len - 1;  put8(8'h00); put8(8'h00);
    finalize_packet();
    send_measured(lat_tgt, lat_d);
    check_int("P-i D update count", cap_n, 1);
    // U (two beats; latency of the first)
    build_encap(16'd1);
    itch_replace(16'd99, 64'd1504, 64'd1505, 32'd300, 32'd2550000);
    lat_tgt = pkt_len - 1;  put8(8'h00); put8(8'h00);
    finalize_packet();
    send_measured(lat_tgt, lat_u);
    check_int("P-i U update count", cap_n, 2);

    $display("  measured FS-2 latency (cycles): A=%0d E=%0d X=%0d D=%0d U=%0d",
             lat_a, lat_e, lat_x, lat_d, lat_u);
    // FS-2 measured latency (spec asks 1 cycle; Adds within 2 cycles)
    check_int("P-i FS-2 latency A", lat_a, LAT_A);
    check_int("P-i FS-2 latency E", lat_e, LAT_E);
    check_int("P-i FS-2 latency X", lat_x, LAT_X);
    check_int("P-i FS-2 latency D", lat_d, LAT_D);
    check_int("P-i FS-2 latency U", lat_u, LAT_U);
    tready_always = 1'b0;

    //------------------------------------------------------------------ P-j
    // Cancel more shares than the order has left: the REDUCE carries only what
    // was left, the entry goes invalid, and a second cancel emits nothing.
    $display("\n[P-j] over-cancel -> REDUCE by what was left, then nothing");
    cap_n = 0;
    build_encap(16'd3);
    itch_add   (16'd30, 64'd1600, "S", 32'd100, STOCK, 32'd3500000);
    itch_cancel(16'd99, 64'd1600, 32'd150);
    itch_cancel(16'd99, 64'd1600, 32'd10);
    finalize_packet();
    send_packet();
    check_int("P-j update count (second cancel silent)", cap_n, 2);
    expect_upd(0, "P-j.add",         8'd30, SIDE_ASK, 32'd3500000, 32'd100, MSG_ADD);
    expect_upd(1, "P-j.over-cancel", 8'd30, SIDE_ASK, 32'd3500000, 32'd100, MSG_REDUCE);

    //------------------------------------------------------------------ P-k
    // Replace while the book is busy (tready forced low). Beat 1 must be held
    // unchanged; once the book takes it, beat 2 follows. The new reference is
    // written meanwhile, so a Delete of it reduces by the new shares.
    $display("\n[P-k] Replace with a busy book -> both beats, in order");
    cap_n = 0;
    build_encap(16'd1);
    itch_add(16'd31, 64'd1700, "B", 32'd400, STOCK, 32'd3600000);
    finalize_packet();
    send_packet();
    check_int("P-k seed update count", cap_n, 1);

    cap_n = 0;
    tready_block = 1'b1;
    build_encap(16'd1);
    itch_replace(16'd99, 64'd1700, 64'd1701, 32'd250, 32'd3650000);
    finalize_packet();
    send_packet();
    check_int("P-k beat 1 waiting, beat 2 not sent", cap_n, 1);
    expect_upd(0, "P-k.beat1", 8'd31, SIDE_BID, 32'd3600000, 32'd400, MSG_REDUCE);
    repeat (5) @(posedge core_clk);
    check_int("P-k beat 1 still held", int'(m_axis_tvalid), 1);
    tready_block = 1'b0;
    repeat (20) @(posedge core_clk);
    check_int("P-k update count after release", cap_n, 2);
    expect_upd(1, "P-k.beat2", 8'd31, SIDE_BID, 32'd3650000, 32'd250, MSG_ADD);

    cap_n = 0;
    build_encap(16'd1);
    itch_delete(16'd99, 64'd1701);
    finalize_packet();
    send_packet();
    check_int("P-k new ref live: update count", cap_n, 1);
    expect_upd(0, "P-k.delete-new", 8'd31, SIDE_BID, 32'd3650000, 32'd250, MSG_REDUCE);
    send_delete_probe(64'd1700);
    check_int("P-k old ref retired", cap_n, 0);

    //------------------------------------------------------------------ P-l
    // Partial cancel, then Delete: the Delete reduces by the remainder.
    $display("\n[P-l] Add 500, Cancel 120, Delete -> REDUCE 120, REDUCE 380");
    cap_n = 0;
    build_encap(16'd3);
    itch_add   (16'd32, 64'd1800, "B", 32'd500, STOCK, 32'd3700000);
    itch_cancel(16'd99, 64'd1800, 32'd120);
    itch_delete(16'd99, 64'd1800);
    finalize_packet();
    send_packet();
    check_int("P-l update count", cap_n, 3);
    expect_upd(1, "P-l.cancel", 8'd32, SIDE_BID, 32'd3700000, 32'd120, MSG_REDUCE);
    expect_upd(2, "P-l.delete", 8'd32, SIDE_BID, 32'd3700000, 32'd380, MSG_REDUCE);

    //------------------------------------------------------------------ P-m
    // Good one-Add frame, always-ready book. frame_open rises on the edge after
    // byte 24 is sampled; frame_good follows once the update has been taken.
    $display("\n[P-m] good frame: frame_open at byte 24, frame_good after the update");
    tready_always = 1'b1;
    cap_n = 0; clr_verdicts();
    build_encap(16'd1);
    itch_add(16'd40, 64'd1900, "B", 32'd10, STOCK, 32'd9000000);
    finalize_packet();
    lat_target = 24;
    send_packet();
    lat_target = -1;
    check_int("P-m update count",              cap_n,  1);
    check_int("P-m one frame_open",            open_n, 1);
    check_int("P-m frame_open 1 edge after byte 24", open_cyc - lat_beat_cyc, 1);
    check_int("P-m one frame_good",            good_n, 1);
    check_int("P-m no frame_bad",              bad_n,  0);
    check_int("P-m frame_open low after the pulse", int'(frame_open), 0);
    check_int("P-m pulse 2 edges after the update is taken", good_cyc - acc_cyc, 2);
    $display("  tlast -> frame_good: %0d cycles (one Add, tready high)", good_cyc - tlast_cyc);
    check_int("P-m tlast -> frame_good cycles", good_cyc - tlast_cyc, 4);
    tready_always = 1'b0;

    //------------------------------------------------------------------ P-n
    // The RX MAC error bit on tlast makes the frame bad even with a good
    // checksum. Rejected packets and packets that end before byte 24 never open
    // a frame, whatever the bit says.
    $display("\n[P-n] tuser on tlast -> frame_bad; rejected / short -> nothing");
    cap_n = 0; clr_verdicts();
    k_tuser = 1'b1;
    build_encap(16'd1);
    itch_add(16'd41, 64'd1901, "B", 32'd10, STOCK, 32'd9010000);
    finalize_packet();
    send_packet();
    k_tuser = 1'b0;
    check_int("P-n tuser: update forwarded",   cap_n,  1);
    check_int("P-n tuser: r_valid (csum ok)",  int'(r_valid), 1);
    check_int("P-n tuser: one frame_bad",      bad_n,  1);
    check_int("P-n tuser: no frame_good",      good_n, 0);
    // a good frame right after is good again
    cap_n = 0; clr_verdicts();
    build_encap(16'd1);
    itch_add(16'd41, 64'd1902, "B", 32'd10, STOCK, 32'd9020000);
    finalize_packet();
    send_packet();
    check_int("P-n next frame: frame_good",    good_n, 1);
    check_int("P-n next frame: no frame_bad",  bad_n,  0);
    // rejected (wrong port) with tuser = 1
    cap_n = 0; clr_verdicts();
    k_tuser = 1'b1;
    k_dst_port = 16'd1234;
    build_encap(16'd1);
    itch_add(16'd41, 64'd1903, "B", 32'd10, STOCK, 32'd9030000);
    finalize_packet();
    send_packet();
    reset_knobs();
    k_tuser = 1'b0;
    check_int("P-n rejected: no update",       cap_n,  0);
    check_int("P-n rejected: no open, no verdict", open_n + good_n + bad_n, 0);
    // tlast before byte 24, and on byte 24 itself
    for (int n = 20; n <= 25; n += 5) begin
      cap_n = 0; clr_verdicts();
      build_encap(16'd1);
      itch_add(16'd41, 64'd1904, "B", 32'd10, STOCK, 32'd9040000);
      finalize_packet();
      pkt_len = n;
      send_packet();
      check_int($sformatf("P-n %0d-byte packet: no open, no verdict", n),
                open_n + good_n + bad_n, 0);
    end

    //------------------------------------------------------------------ P-o
    // Add + Replace in one frame. The book goes busy (tready low) while the
    // Replace is resolved, so beat 1 is held and beat 2 waits behind it. The
    // pulse must come only after beat 2 is accepted.
    $display("\n[P-o] frame ending with a Replace, busy book -> pulse after beat 2");
    cap_n = 0; clr_verdicts();
    build_encap(16'd2);
    itch_add    (16'd42, 64'd1910, "B", 32'd400, STOCK, 32'd9100000);
    itch_replace(16'd99, 64'd1910, 64'd1911, 32'd250, 32'd9150000);
    finalize_packet();
    k_block_beat = 100;               // after the Add has been taken
    send_packet();
    k_block_beat = -1;
    check_int("P-o Add + beat 1 seen, beat 2 held back", cap_n, 2);
    check_int("P-o frame still open",          int'(frame_open), 1);
    check_int("P-o no verdict while beat 1 is held", good_n + bad_n, 0);
    tready_block = 1'b0;
    repeat (30) @(posedge core_clk);
    check_int("P-o update count after release", cap_n, 3);
    expect_upd(2, "P-o.beat2", 8'd42, SIDE_BID, 32'd9150000, 32'd250, MSG_ADD);
    check_int("P-o one frame_good",            good_n, 1);
    check_int("P-o no frame_bad",              bad_n,  0);
    check_int("P-o pulse 2 edges after beat 2 is taken", good_cyc - acc_cyc, 2);
    check_int("P-o frame_open low after the pulse", int'(frame_open), 0);

    //------------------------------------------------------------------ Summary
    $display("\n==================================================");
    $display("  cut_through_parser_tb : %0d checks, %0d failures", checks, errors);
    $display("==================================================");
    if (errors == 0) begin
      $display("  RESULT: ALL TESTS PASSED");
      $finish;
    end else begin
      $display("  RESULT: TESTBENCH FAILED");
      $fatal(1, "%0d check(s) failed", errors);
    end
  end

  initial begin
    #500000;
    $display("  [FAIL] watchdog timeout");
    $fatal(1, "watchdog timeout");
  end

endmodule
