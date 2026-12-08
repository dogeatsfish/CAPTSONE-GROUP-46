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
//   P1  Add(bid), Add(ask), Executed(partial)  -> ADD, ADD, MODIFY(remaining)
//   P2  Add, Replace, Cancel                   -> ADD, DELETE+ADD, MODIFY
//         (Replace emits TWO beats and must INHERIT symbol/side from the
//          original reference -- the wire carries a deliberately WRONG locate)
//   P3  corrupted payload                      -> r_valid low, but the update
//         is still forwarded (FS-1 optimistic cut-through)
//   P-a wrong UDP port / P-b host reply datagram (port 50000) / P-c IPv4
//       protocol TCP / P-d garbage + truncated packets   -> packet filter drops
//       them: no update, no parser_error, and the parser recovers
//   P-e unsupported ITCH type followed by an Add -> only the Add updates
//   P-f Cancel partial then full                 -> MODIFY then DELETE
//   P-g UDP checksum: bad -> updates forwarded + one parser_error pulse;
//       good / zero field -> no pulse
//   P-h ref aliasing (ref and ref+1024)          -> pins a known limitation
//   P-i FS-2 latency: last message byte -> m_axis_tvalid, per type A/E/X/D/U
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
  logic                     s_axis_tready;
  logic [TIMESTAMP_W-1:0]   timestamp_now;
  logic [BOOK_UPDATE_W-1:0] m_axis_tdata;
  logic                     m_axis_tvalid;
  logic                     r_valid;
  logic                     parser_error;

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
    .s_axis_tready (s_axis_tready),
    .timestamp_now (timestamp_now),
    .m_axis_tdata  (m_axis_tdata),
    .m_axis_tvalid (m_axis_tvalid),
    .r_valid       (r_valid),
    .parser_error  (parser_error)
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
  //   perr_n       parser_error pulses seen; perr_cyc = edge of the latest one
  int unsigned  cyc        = 0;
  int           beat_n     = 0;
  int           lat_target = -1;
  int           lat_beat_cyc = 0;
  int           tlast_cyc  = 0;
  int           perr_n     = 0;
  int           perr_cyc   = 0;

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
    if (core_rst_n && m_axis_tvalid) begin
      cap_upd[cap_n] = book_update_t'(m_axis_tdata);
      cap_ts [cap_n] = timestamp_now;
      cap_cyc[cap_n] = int'(cyc);
      cap_n          = cap_n + 1;
    end
    if (core_rst_n && parser_error) begin
      perr_n   = perr_n + 1;
      perr_cyc = int'(cyc);
    end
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

  // Stream the packet in at 1 byte per cycle, tlast on the final byte.
  task automatic send_packet();
    @(negedge core_clk);
    for (int i = 0; i < pkt_len; i++) begin
      s_axis_tdata  = pkt[i];
      s_axis_tvalid = 1'b1;
      s_axis_tlast  = (i == pkt_len - 1);
      @(negedge core_clk);
    end
    s_axis_tvalid = 1'b0;
    s_axis_tlast  = 1'b0;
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

  // FS-2 measured latency (spec asks 1 cycle; TODO.md, "Parser takes 7 cycles, FS-2 says 1")
  // Cycles from the edge sampling the message's last byte to the edge at which
  // m_axis_tvalid is first seen high for that message.
  // (Resolve pipeline: R_IDLE, R_WAIT, R_WAIT2, R_WAIT3, R_WAIT4, R_EMIT1 + the
  // msg_done flop = 7 edges for every type; U's first beat is the DELETE.)
  localparam int LAT_A = 7;
  localparam int LAT_E = 7;
  localparam int LAT_X = 7;
  localparam int LAT_D = 7;
  localparam int LAT_U = 7;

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
    send_packet();

    check_int("P1 update count", cap_n, 3);
    check_int("P1 r_valid (good checksum)", int'(r_valid), 1);
    expect_upd(0, "P1.add-bid", 8'd1, SIDE_BID, 32'd1000000, 32'd500, MSG_ADD);
    expect_upd(1, "P1.add-ask", 8'd1, SIDE_ASK, 32'd1010000, 32'd300, MSG_ADD);
    // resolved from the ref table, NOT from the bogus locate on the wire
    expect_upd(2, "P1.exec",    8'd1, SIDE_BID, 32'd1000000, 32'd300, MSG_MODIFY);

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
    expect_upd(1, "P2.repl-del", 8'd2, SIDE_BID, 32'd2000000, 32'd400, MSG_DELETE);
    // Replace beat 2: add the new level, still symbol 2 / bid despite locate 99
    expect_upd(2, "P2.repl-add", 8'd2, SIDE_BID, 32'd2050000, 32'd250, MSG_ADD);
    expect_upd(3, "P2.cancel",   8'd2, SIDE_BID, 32'd2050000, 32'd150, MSG_MODIFY);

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
    expect_upd(0, "P4.delete", 8'd3, SIDE_BID, 32'd3000000, 32'd700, MSG_DELETE);


    //==================================================================
    // Packet filter, parser_error, FS-2 latency (P-a .. P-i)
    //==================================================================

    //------------------------------------------------------------------ P-a
    // A well-formed ITCH Add sent to the wrong UDP port must be ignored. The
    // follow-up Delete proves the Add never reached the reference table.
    $display("\n[P-a] wrong UDP dst port (1234) -> filtered");
    cap_n = 0; perr_n = 0;
    k_dst_port = 16'd1234;
    build_encap(16'd1);
    itch_add(16'd10, 64'd1000, "B", 32'd100, STOCK, 32'd5000000);
    finalize_packet();
    send_packet();
    reset_knobs();
    check_int("P-a no update (wrong UDP port)",  cap_n,  0);
    check_int("P-a no parser_error",             perr_n, 0);
    send_delete_probe(64'd1000);
    check_int("P-a ref table untouched (Delete of ref 1000 silent)", cap_n, 0);

    //------------------------------------------------------------------ P-b
    // The host's 25-byte reply datagram: IPv4/UDP to port 50000 with arbitrary
    // payload. The payload is shaped so an UNFILTERED parser would decode a
    // 1-byte Add (count 1 at bytes 46-47, length 1 at 48-49, type 'A' at 50) and
    // emit an all-zero ADD, so this check fails if the filter is bypassed.
    $display("\n[P-b] host reply datagram (UDP port 50000, 25 B payload) -> filtered");
    cap_n = 0; perr_n = 0;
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
    check_int("P-b no parser_error",             perr_n, 0);

    //------------------------------------------------------------------ P-c
    // IPv4 protocol 6 (TCP), otherwise a valid ITCH Add on port 50001.
    $display("\n[P-c] IPv4 protocol TCP with ITCH-looking payload -> filtered");
    cap_n = 0; perr_n = 0;
    k_proto = 8'd6;
    build_encap(16'd1);
    itch_add(16'd10, 64'd1010, "B", 32'd100, STOCK, 32'd5000000);
    finalize_packet();
    send_packet();
    reset_knobs();
    check_int("P-c no update (protocol TCP)",    cap_n,  0);
    check_int("P-c no parser_error",             perr_n, 0);
    send_delete_probe(64'd1010);
    check_int("P-c ref table untouched (Delete of ref 1010 silent)", cap_n, 0);

    //------------------------------------------------------------------ P-d
    // Garbage and truncated packets, then a good packet.
    $display("\n[P-d] garbage / truncated packets -> no update, parser recovers");
    cap_n = 0; perr_n = 0;
    pkt_len = 0;
    for (int i = 0; i < 28; i++) put8(rnd8());
    pkt[0] = 8'h00;                         // not IPv4, whatever else is random
    send_packet();
    pkt_len = 0;
    for (int i = 0; i < 40; i++) put8(rnd8());
    send_packet();
    check_int("P-d no update (garbage 28 B / 40 B)", cap_n,  0);
    check_int("P-d no parser_error (garbage)",       perr_n, 0);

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
    cap_n = 0; perr_n = 0;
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
    $display("\n[P-f] Add, Cancel partial, Cancel remainder -> ADD, MODIFY, DELETE");
    cap_n = 0; perr_n = 0;
    build_encap(16'd3);
    itch_add   (16'd14, 64'd1050, "B", 32'd500, STOCK, 32'd1500000);
    itch_cancel(16'd99, 64'd1050, 32'd200);
    itch_cancel(16'd99, 64'd1050, 32'd300);
    finalize_packet();
    send_packet();
    check_int("P-f update count", cap_n, 3);
    expect_upd(0, "P-f.add",         8'd14, SIDE_BID, 32'd1500000, 32'd500, MSG_ADD);
    expect_upd(1, "P-f.cancel-part", 8'd14, SIDE_BID, 32'd1500000, 32'd300, MSG_MODIFY);
    expect_upd(2, "P-f.cancel-full", 8'd14, SIDE_BID, 32'd1500000, 32'd0,   MSG_DELETE);

    //------------------------------------------------------------------ P-g
    // UDP checksum failure on an ACCEPTED packet: updates are still forwarded
    // (optimistic) and exactly one parser_error pulse follows the tlast.
    $display("\n[P-g] UDP checksum -> parser_error pulse (bad), none (good / zero)");
    // g1: bad checksum
    cap_n = 0; perr_n = 0;
    build_encap(16'd1);
    itch_add(16'd15, 64'd1060, "B", 32'd10, STOCK, 32'd8000000);
    finalize_packet();
    pkt[26] = pkt[26] ^ 8'hFF;
    send_packet();
    check_int("P-g bad csum: update still forwarded", cap_n,  1);
    check_int("P-g bad csum: r_valid low",            int'(r_valid), 0);
    check_int("P-g bad csum: one parser_error pulse", perr_n, 1);
    check_int("P-g bad csum: pulse follows tlast by 2 cycles", perr_cyc - tlast_cyc, 2);
    // g2: good checksum
    cap_n = 0; perr_n = 0;
    build_encap(16'd1);
    itch_add(16'd15, 64'd1061, "B", 32'd10, STOCK, 32'd8000000);
    finalize_packet();
    send_packet();
    check_int("P-g good csum: update forwarded",      cap_n,  1);
    check_int("P-g good csum: r_valid high",          int'(r_valid), 1);
    check_int("P-g good csum: no parser_error",       perr_n, 0);
    // g3: zero checksum field means "no checksum"
    cap_n = 0; perr_n = 0;
    build_encap(16'd1);
    itch_add(16'd15, 64'd1062, "B", 32'd10, STOCK, 32'd8000000);
    finalize_packet();
    pkt[26] = 8'h00; pkt[27] = 8'h00;
    send_packet();
    check_int("P-g zero csum: update forwarded",      cap_n,  1);
    check_int("P-g zero csum: r_valid high",          int'(r_valid), 1);
    check_int("P-g zero csum: no parser_error",       perr_n, 0);
    // g4: a REJECTED packet with a bad checksum raises no parser_error
    cap_n = 0; perr_n = 0;
    k_dst_port = 16'd1234;
    build_encap(16'd1);
    itch_add(16'd15, 64'd1063, "B", 32'd10, STOCK, 32'd8000000);
    finalize_packet();
    pkt[26] = pkt[26] ^ 8'hFF;
    send_packet();
    reset_knobs();
    check_int("P-g rejected + bad csum: no update",       cap_n,  0);
    check_int("P-g rejected + bad csum: no parser_error", perr_n, 0);
    // g5: a back-to-back pair of bad packets gives two separate pulses
    cap_n = 0; perr_n = 0;
    for (int k = 0; k < 2; k++) begin
      build_encap(16'd1);
      itch_add(16'd15, 64'd1064 + k, "B", 32'd10, STOCK, 32'd8000000);
      finalize_packet();
      pkt[27] = pkt[27] ^ 8'h5A;
      send_packet();
    end
    check_int("P-g two bad packets: two pulses", perr_n, 2);

    //------------------------------------------------------------------ P-h
    // Reference aliasing. The ref table is direct-indexed by ref[9:0], so ref 5
    // and ref 5+1024 share a slot; Delete(5) then resolves against whichever
    // Add landed last.
    $display("\n[P-h] ref aliasing: Add 5, Add 1029, Delete 5");
    cap_n = 0; perr_n = 0;
    build_encap(16'd3);
    itch_add   (16'd6,  64'd5,    "B", 32'd111, STOCK, 32'd4000000);
    itch_add   (16'd7,  64'd1029, "S", 32'd222, STOCK, 32'd4100000);
    itch_delete(16'd99, 64'd5);
    finalize_packet();
    send_packet();
    // pins known limitation: ref table is direct-indexed by ref[9:0], no collision detection (TODO.md)
    check_int("P-h update count (Delete resolves)", cap_n, 3);
    expect_upd(0, "P-h.add-5",    8'd6, SIDE_BID, 32'd4000000, 32'd111, MSG_ADD);
    expect_upd(1, "P-h.add-1029", 8'd7, SIDE_ASK, 32'd4100000, 32'd222, MSG_ADD);
    // Delete(ref 5) removes the level of the LATER Add (ref 1029), not ref 5's own.
    expect_upd(2, "P-h.delete-5 (aliased to ref 1029)", 8'd7, SIDE_ASK, 32'd4100000, 32'd222, MSG_DELETE);

    //------------------------------------------------------------------ P-i
    // FS-2 latency: from the sampling edge of the s_axis beat carrying the
    // message's LAST byte to the edge at which the TB sees m_axis_tvalid high
    // for that message (first beat for Replace). Two padding bytes follow each
    // message so its last byte is not the tlast beat.
    $display("\n[P-i] FS-2 latency, last message byte -> m_axis_tvalid");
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
    // FS-2 measured latency (spec asks 1 cycle; TODO.md, "Parser takes 7 cycles, FS-2 says 1")
    check_int("P-i FS-2 latency A", lat_a, LAT_A);
    check_int("P-i FS-2 latency E", lat_e, LAT_E);
    check_int("P-i FS-2 latency X", lat_x, LAT_X);
    check_int("P-i FS-2 latency D", lat_d, LAT_D);
    check_int("P-i FS-2 latency U", lat_u, LAT_U);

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
