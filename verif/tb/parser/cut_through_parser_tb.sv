//==============================================================================
// cut_through_parser_tb
//
// Directed testbench of cut_through_parser.
//
// It streams IPv4, UDP, MoldUDP64 and ITCH packets in at one byte per cycle and checks the
// updates sent to the order book, r_valid, frame_open and the frame_good and frame_bad
// pulses. A book model holds m_axis_tready low for a few cycles after each update.
// Executed, Cancel, Delete and Replace carry a wrong Stock Locate (99), so a correct
// result proves the parser takes symbol, side and price from its table.
//
// Tests
//   P1-P4       Add and partial Executed, Replace keeps its order identity, corrupt payload
//               drops r_valid but is forwarded, a clean packet restores r_valid
//   P-a to P-d  wrong UDP port (either byte), wrong IP version byte, host reply on port 50000,
//               TCP, garbage and truncated packets are filtered, the parser recovers
//   P-e to P-h  unsupported ITCH type, partial then full Cancel, UDP checksum bad, good
//               and zero, references 5 and 1029 share a table slot (a known limitation)
//   P-i to P-l  latency per message type, over-Cancel, Replace on a busy book, Cancel
//               then Delete
//   P-m to P-o  frame_open, frame_good and frame_bad timing, tuser on tlast, a frame
//               ending with a Replace on a busy book
//   P-p         a 1 byte message is skipped, whether more messages follow or not
//   P-q         timestamp wrap, an Add and a Replace with extra bytes after their fields, and a
//               second parser with PKT_FILTER_EN 0 that takes a packet to the wrong port
//   P-r         a reset clears the order table
//   P-s         a reset at every byte of a packet and in each cycle of resolving it,
//               then a clean packet parses
//   P-t         a Stock Locate that does not fit in a byte gives symbol 255, also from the table
// Clock is core_clk. A run takes about 840 us and a watchdog fails it at 2 ms.
//==============================================================================

`timescale 1ns/1ps

module cut_through_parser_tb
  import ct_pkg::*;
  import ct_tb_pkg::*;
;

  // Network constants for the packets, which go from the host to the FPGA
  localparam logic [31:0] SRC_IP   = 32'hC0A8_0002;  // host, 192.168.0.2
  localparam logic [31:0] DST_IP   = 32'hC0A8_0001;  // FPGA, 192.168.0.1
  localparam logic [15:0] SRC_PORT = 16'd1234;
  localparam logic [15:0] DST_PORT = 16'd50001;      // ITCH_UDP_PORT of the parser

  // Header knobs for the filter tests, restored by reset_knobs
  logic [15:0] knob_dst_port = DST_PORT;  // UDP destination port
  logic [7:0]  knob_protocol = 8'd17;     // IPv4 protocol, 17 is UDP

  // Clock and reset
  logic core_clk;
  logic core_rst_n;

  // DUT ports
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
  logic                     table_ready;

  // Clock
  initial begin
    core_clk = 1'b0;
  end

  always #(CORE_PERIOD_NS/2.0) core_clk = ~core_clk;

  // Free-running timestamp. P-q raises the step for a while to take it through a wrap.
  logic [15:0] ts_step = 16'd1;
  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      timestamp_now <= 16'd0;
    end else begin
      timestamp_now <= timestamp_now + ts_step;
    end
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
    .r_valid       (r_valid),
    .frame_open    (frame_open),
    .frame_good    (frame_good),
    .frame_bad     (frame_bad),
    .table_ready   (table_ready)
  );

  // Second parser with the packet filter off. It sees the stream only while nf_en is set.
  logic                     nf_en = 1'b0;
  logic                     nf_tvalid;
  logic                     nf_tready;
  logic [BOOK_UPDATE_W-1:0] nf_tdata;
  logic                     nf_update_valid;
  logic                     nf_r_valid;
  logic                     nf_frame_open;
  logic                     nf_frame_good;
  logic                     nf_frame_bad;
  logic                     nf_table_ready;
  int                       nf_count = 0;       // updates taken from the second parser
  int                       nf_good_count = 0;  // its frame_good pulses
  book_update_t             nf_update;          // the latest update taken from it

  assign nf_tvalid = s_axis_tvalid && nf_en;

  cut_through_parser #(.PKT_FILTER_EN(1'b0)) dut_nofilter (
    .core_clk      (core_clk),
    .core_rst_n    (core_rst_n),
    .s_axis_tdata  (s_axis_tdata),
    .s_axis_tvalid (nf_tvalid),
    .s_axis_tlast  (s_axis_tlast),
    .s_axis_tuser  (s_axis_tuser),
    .s_axis_tready (nf_tready),
    .timestamp_now (timestamp_now),
    .m_axis_tdata  (nf_tdata),
    .m_axis_tvalid (nf_update_valid),
    .m_axis_tready (1'b1),
    .r_valid       (nf_r_valid),
    .frame_open    (nf_frame_open),
    .frame_good    (nf_frame_good),
    .frame_bad     (nf_frame_bad),
    .table_ready   (nf_table_ready)
  );

  always @(posedge core_clk) begin
    if (core_rst_n && nf_update_valid) begin
      nf_count  = nf_count + 1;
      nf_update = book_update_t'(nf_tdata);
    end
    if (core_rst_n && nf_frame_good) begin
      nf_good_count = nf_good_count + 1;
    end
  end

  // Captured updates, one entry per update the parser emits
  book_update_t captured_update    [0:63];
  logic [15:0]  captured_timestamp [0:63];  // timestamp_now at the edge the update was seen
  int           captured_cycle     [0:63];  // posedge number at which the update was seen
  int           captured_count;             // updates captured since the test cleared it

  // Cycle bookkeeping, done in one clocked block so the order within an edge is defined.
  // An edge number is the edge at which the bench sees a signal high.
  int unsigned cycle               = 0;     // posedge counter
  int          beat_index          = 0;     // index of the current s_axis beat within its packet
  int          latency_target_beat = -1;    // beat whose sampling edge is kept in latency_beat_cycle
  int          latency_beat_cycle  = 0;     // edge at which the target beat was sampled
  int          tlast_cycle         = 0;     // edge at which the latest tlast beat was sampled
  int          open_count          = 0;     // rising edges of frame_open seen
  int          open_cycle          = 0;     // edge of the latest frame_open
  int          good_count          = 0;     // frame_good pulses seen
  int          good_cycle          = 0;     // edge of the latest frame_good
  int          bad_count           = 0;     // frame_bad pulses seen
  int          bad_cycle           = 0;     // edge of the latest frame_bad
  int          accept_cycle        = 0;     // edge at which the book last took an update
  logic        open_q              = 1'b0;  // frame_open one cycle ago

  // Forget the frame opens and verdicts seen so far
  task automatic clear_verdicts();
    open_count = 0;
    good_count = 0;
    bad_count  = 0;
  endtask

  // Book-side tready model. After it accepts an update the book holds tready low for
  // BOOK_BUSY_CYCLES cycles, one per state of order_book_array from LOAD to STORE.
  localparam int BOOK_BUSY_CYCLES = 9;

  int busy_cycles_left = 0;     // cycles the book stays busy
  bit update_pending   = 1'b0;     // an update is held high waiting for tready
  bit tready_always    = 1'b0;  // 1 gives an always-ready book
  bit tready_block     = 1'b0;  // 1 holds the book busy, tready forced low

  initial begin
    m_axis_tready = 1'b1;
  end

  // Set at negedge, so the DUT and the bench see the same tready at every posedge
  always @(negedge core_clk) begin
    m_axis_tready = !tready_block && (tready_always || (busy_cycles_left == 0));
  end

  always @(posedge core_clk) begin
    cycle = cycle + 1;

    // Note the sampling edge of the target beat and of the tlast beat
    if (core_rst_n && s_axis_tvalid) begin
      if (beat_index == latency_target_beat) begin
        latency_beat_cycle = int'(cycle);
      end
      if (s_axis_tlast) begin
        tlast_cycle = int'(cycle);
        beat_index  = 0;
      end else begin
        beat_index  = beat_index + 1;
      end
    end

    // Record each update once, at the first edge it is seen high. A held update is not
    // recorded again, and the next update may follow with tvalid still high.
    if (core_rst_n && m_axis_tvalid) begin
      if (!update_pending) begin
        captured_update[captured_count]    = book_update_t'(m_axis_tdata);
        captured_timestamp[captured_count] = timestamp_now;
        captured_cycle[captured_count]     = int'(cycle);
        captured_count                     = captured_count + 1;
      end
      update_pending = !m_axis_tready;
    end

    // Book busy model
    if (core_rst_n && m_axis_tvalid && m_axis_tready) begin
      busy_cycles_left = tready_always ? 0 : BOOK_BUSY_CYCLES;  // update accepted
      accept_cycle     = int'(cycle);
    end else if (busy_cycles_left > 0) begin
      busy_cycles_left = busy_cycles_left - 1;
    end

    // Frame opens and verdicts
    if (core_rst_n && frame_open && !open_q) begin
      open_count = open_count + 1;
      open_cycle = int'(cycle);
    end
    if (core_rst_n && frame_good) begin
      good_count = good_count + 1;
      good_cycle = int'(cycle);
    end
    if (core_rst_n && frame_bad) begin
      bad_count = bad_count + 1;
      bad_cycle = int'(cycle);
    end
    open_q = frame_open;

    // The book model and the beat count do not survive a reset
    if (!core_rst_n) begin
      update_pending   = 1'b0;
      busy_cycles_left = 0;
      beat_index       = 0;
    end
  end

  // Packet builder
  logic [7:0] packet [0:2047];
  int         packet_length;

  task automatic put8(input logic [7:0] v);
    packet[packet_length] = v;
    packet_length++;
  endtask

  task automatic put16(input logic [15:0] v);
    put8(v[15:8]);
    put8(v[7:0]);
  endtask

  task automatic put32(input logic [31:0] v);
    put16(v[31:16]);
    put16(v[15:0]);
  endtask

  task automatic put48(input logic [47:0] v);
    put16(v[47:32]);
    put32(v[31:0]);
  endtask

  task automatic put64(input logic [63:0] v);
    put32(v[63:32]);
    put32(v[31:0]);
  endtask

  // IPv4 and UDP headers, 28 bytes. The protocol and UDP destination port come from the knobs.
  task automatic put_ipudp_hdr();
    packet_length = 0;

    // IPv4
    put8(8'h45);
    put8(8'h00);
    put16(16'd0);           // total length, patched by finalize_packet
    put16(16'd0);           // identification
    put16(16'h4000);        // flags, DF
    put8(8'd64);            // TTL
    put8(knob_protocol);
    put16(16'd0);           // header checksum, the DUT does not check it
    put32(SRC_IP);
    put32(DST_IP);

    // UDP
    put16(SRC_PORT);
    put16(knob_dst_port);
    put16(16'd0);           // length, patched by finalize_packet
    put16(16'd0);           // checksum, patched by finalize_packet
  endtask

  task automatic reset_knobs();
    knob_dst_port = DST_PORT;
    knob_protocol = 8'd17;
  endtask

  // IPv4, UDP and MoldUDP64 headers, 48 bytes before the first ITCH message
  task automatic build_encap(input logic [15:0] num_msgs);
    put_ipudp_hdr();

    // MoldUDP64
    for (int i = 0; i < 10; i++) begin
      put8(8'h20);  // session, spaces
    end
    put64(64'd1);   // sequence number
    put16(num_msgs);
  endtask

  // ITCH message builders. Each message starts with its MoldUDP64 length.
  task automatic itch_add(input logic [15:0] locate, input logic [63:0] ref_num,
                          input logic [7:0]  side_char, input logic [31:0] shares,
                          input logic [63:0] stock,  input logic [31:0] price);
    put16(16'd36);
    put8("A");
    put16(locate);
    put16(16'd0);
    put48(48'd0);
    put64(ref_num);
    put8(side_char);
    put32(shares);
    put64(stock);
    put32(price);
  endtask

  task automatic itch_exec(input logic [15:0] locate, input logic [63:0] ref_num,
                           input logic [31:0] exec_shares);
    put16(16'd31);
    put8("E");
    put16(locate);
    put16(16'd0);
    put48(48'd0);
    put64(ref_num);
    put32(exec_shares);
    put64(64'd0);
  endtask

  task automatic itch_cancel(input logic [15:0] locate, input logic [63:0] ref_num,
                             input logic [31:0] cancel_shares);
    put16(16'd23);
    put8("X");
    put16(locate);
    put16(16'd0);
    put48(48'd0);
    put64(ref_num);
    put32(cancel_shares);
  endtask

  task automatic itch_delete(input logic [15:0] locate, input logic [63:0] ref_num);
    put16(16'd19);
    put8("D");
    put16(locate);
    put16(16'd0);
    put48(48'd0);
    put64(ref_num);
  endtask

  task automatic itch_replace(input logic [15:0] locate, input logic [63:0] original_ref,
                              input logic [63:0] new_ref, input logic [31:0] shares,
                              input logic [31:0] price);
    put16(16'd35);
    put8("U");
    put16(locate);
    put16(16'd0);
    put48(48'd0);
    put64(original_ref);
    put64(new_ref);
    put32(shares);
    put32(price);
  endtask

  // Patch the lengths and compute the UDP checksum over the pseudo-header and datagram
  task automatic finalize_packet();
    int unsigned sum;
    int          udp_length;
    logic [15:0] checksum;
    logic [7:0]  high_byte, low_byte;  // the two bytes of one checksum word

    packet[2]  = 8'(packet_length >> 8);
    packet[3]  = 8'(packet_length);
    udp_length = packet_length - 20;
    packet[24] = 8'(udp_length >> 8);
    packet[25] = 8'(udp_length);
    packet[26] = 8'h00;  // the checksum field is zero while it is computed
    packet[27] = 8'h00;

    sum  = 0;
    sum += 32'(SRC_IP[31:16]);
    sum += 32'(SRC_IP[15:0]);
    sum += 32'(DST_IP[31:16]);
    sum += 32'(DST_IP[15:0]);
    sum += 32'h0000_0011;
    sum += 32'(udp_length);
    for (int i = 20; i < packet_length; i += 2) begin
      high_byte = packet[i];
      low_byte  = (i + 1 < packet_length) ? packet[i+1] : 8'h00;
      sum      += 32'({high_byte, low_byte});
    end
    sum      = (sum & 32'h0000_FFFF) + (sum >> 16);
    sum      = (sum & 32'h0000_FFFF) + (sum >> 16);
    checksum = ~sum[15:0];
    if (checksum == 16'h0000) begin
      checksum = 16'hFFFF;  // RFC 768
    end
    packet[26] = checksum[15:8];
    packet[27] = checksum[7:0];
  endtask

  // Knobs for the frame verdict tests
  bit knob_tuser      = 1'b0;  // RX MAC error bit sent on the tlast beat
  int knob_block_beat = -1;    // force the book busy from this beat on

  // Stream the packet in at one byte per cycle, tlast on the final byte
  task automatic send_packet();
    @(negedge core_clk);
    for (int i = 0; i < packet_length; i++) begin
      s_axis_tdata  = packet[i];
      s_axis_tvalid = 1'b1;
      s_axis_tlast  = (i == packet_length - 1);
      s_axis_tuser  = (i == packet_length - 1) && knob_tuser;
      if (i == knob_block_beat) begin
        tready_block = 1'b1;
      end
      @(negedge core_clk);
    end
    s_axis_tvalid = 1'b0;
    s_axis_tlast  = 1'b0;
    s_axis_tuser  = 1'b0;
    s_axis_tdata  = 8'h00;
    repeat (12) @(posedge core_clk);  // let the resolve and emit pipeline drain
  endtask

  // Check one captured update against its expected fields
  task automatic expect_upd(input int idx, input string label,
                            input logic [7:0]  symbol, input logic side,
                            input logic [31:0] price, input logic [31:0] qty,
                            input msg_type_e   message_type);
    book_update_t update;
    update = captured_update[idx];
    check_int({label, " symbol_id"}, int'(update.symbol_id), int'(symbol));
    check_int({label, " side"},      int'(update.side),      int'(side));
    check_int({label, " price"},     int'(update.price),     int'(price));
    check_int({label, " quantity"},  int'(update.quantity),  int'(qty));
    check_int({label, " msg_type"},  int'(update.msg_type),  int'(message_type));

    // The timestamp is registered one cycle before the strobe is seen
    check_int({label, " timestamp"}, int'(update.timestamp), int'(captured_timestamp[idx]) - 1);
  endtask

  localparam logic [63:0] STOCK = 64'h4141_504C_2020_2020;  // "AAPL    "

  // Expected latency in cycles from the edge that samples a message's last byte to the edge
  // at which m_axis_tvalid is first seen high for it. The book is always ready.
  localparam int LAT_A = 2;  // Add
  localparam int LAT_E = 5;  // Executed
  localparam int LAT_X = 5;  // Cancel
  localparam int LAT_D = 4;  // Delete
  localparam int LAT_U = 4;  // Replace, beat 1 (the REDUCE)

  int message_end_beat;  // beat with the last byte of the message under test
  int latency_a;
  int latency_e;
  int latency_x;
  int latency_d;
  int latency_u;

  // Repeatable pseudo-random bytes, no $urandom
  logic [31:0] rng_state = 32'hC0FF_EE01;

  function automatic logic [7:0] random_byte();
    rng_state = rng_state * 32'd1664525 + 32'd1013904223;
    return rng_state[23:16];
  endfunction

  // Send a clean Delete for ref_num on the real port.
  // captured_count is 0 if the reference was not live.
  task automatic send_delete_probe(input logic [63:0] ref_num);
    captured_count = 0;
    build_encap(16'd1);
    itch_delete(16'd99, ref_num);
    finalize_packet();
    send_packet();
  endtask

  // Send the finalized packet and measure the latency of the message whose last byte is
  // beat target_beat. The latency is -1 if no update appeared.
  task automatic send_measured(input int target_beat, output int latency);
    captured_count      = 0;
    latency_target_beat = target_beat;
    send_packet();
    latency_target_beat = -1;
    latency             = (captured_count > 0) ? (captured_cycle[0] - latency_beat_cycle) : -1;
  endtask

  // Reset both parsers and count the cycles until the order table is clear. Call it on a
  // negedge. The reset is driven at once and ready_in_reset samples table_ready during it.
  localparam int CLEAR_TIMEOUT_CYCLES = 2000;

  task automatic apply_reset(output int clear_cycles, output bit ready_in_reset);
    core_rst_n = 1'b0;
    repeat (2) @(posedge core_clk);
    ready_in_reset = table_ready;
    repeat (3) @(posedge core_clk);
    @(negedge core_clk);
    core_rst_n   = 1'b1;
    clear_cycles = 0;
    while (table_ready !== 1'b1 && clear_cycles < CLEAR_TIMEOUT_CYCLES) begin
      @(posedge core_clk);
      clear_cycles++;
    end
    repeat (2) @(posedge core_clk);
  endtask

  // The same from any point, with a check that the table is not ready in reset
  task automatic reset_parser(output int clear_cycles);
    bit ready_in_reset;
    @(negedge core_clk);
    apply_reset(clear_cycles, ready_in_reset);
    check_int("table_ready low in reset", int'(ready_in_reset), 0);
  endtask

  // Send only the first byte_count bytes of the packet. It returns on the negedge where
  // tvalid drops, so a reset can follow with no idle cycle.
  task automatic send_cut(input int byte_count);
    @(negedge core_clk);
    for (int unsigned byte_idx = 0; byte_idx < 32'(byte_count); byte_idx++) begin
      s_axis_tdata  = packet[byte_idx];
      s_axis_tvalid = 1'b1;
      s_axis_tlast  = (byte_idx == 32'(packet_length) - 1);
      @(negedge core_clk);
    end
    s_axis_tvalid = 1'b0;
    s_axis_tlast  = 1'b0;
    s_axis_tdata  = 8'h00;
  endtask

  int clear_cycles;  // cycles from a reset release to table_ready

  // The packet of P-s, one Add and a Replace of it
  task automatic build_cut_packet();
    build_encap(16'd2);
    itch_add    (16'd60, 64'd2100, "B", 32'd100, STOCK, 32'd1234000);
    itch_replace(16'd99, 64'd2100, 64'd2101, 32'd90, 32'd1250000);
    finalize_packet();
  endtask

  localparam int MAX_TAIL = 12;  // longest wait of P-s after the last byte of a packet, in cycles
  localparam int RES_IDLE = 1;   // value of R_IDLE in dut.res_state

  // The resolve state as an int, xsim does not wake on a hierarchical enum
  int res_state_now;
  always @* begin
    res_state_now = int'(dut.res_state);
  end

  int bad_resets;   // resets of P-s that left something behind
  int bad_packets;  // resets of P-s after which the clean packet failed

  // Reset at once, then check that nothing is left and that a clean packet parses
  task automatic reset_and_check(input string label);
    bit ready_in_reset;
    bit outputs_wrong;
    bit counts_wrong;
    bit order_wrong;  // symbol, side or message type of the clean packet's update
    bit value_wrong;  // price or quantity of it
    tready_block = 1'b0;
    apply_reset(clear_cycles, ready_in_reset);

    outputs_wrong = table_ready !== 1'b1 || frame_open !== 1'b0 || m_axis_tvalid !== 1'b0;
    if (outputs_wrong || used_table_entries() != 0) begin
      bad_resets++;
      $display("  [FAIL] P-s %s: table_ready %b, frame_open %b, tvalid %b, %0d entries",
               label, table_ready, frame_open, m_axis_tvalid, used_table_entries());
    end

    clear_verdicts();
    captured_count = 0;
    build_encap(16'd1);
    itch_add(16'd61, 64'd2102, "S", 32'd70, STOCK, 32'd2345000);
    finalize_packet();
    send_packet();
    counts_wrong = captured_count != 1 || open_count != 1 || good_count != 1 || bad_count != 0;
    order_wrong  = captured_update[0].symbol_id !== 8'd61 || captured_update[0].side !== SIDE_ASK;
    order_wrong |= captured_update[0].msg_type !== MSG_ADD;
    value_wrong  = captured_update[0].price !== 32'd2345000;
    value_wrong |= captured_update[0].quantity !== 32'd70;
    if (counts_wrong || order_wrong || value_wrong) begin
      bad_packets++;
      $display("  [FAIL] P-s %s: %0d updates, open %0d, good %0d, bad %0d, price %0d, qty %0d",
               label, captured_count, open_count, good_count, bad_count,
               captured_update[0].price, captured_update[0].quantity);
    end
  endtask

  // Order table entries that are not 0, an unknown value counts too
  function automatic int used_table_entries();
    int count;
    count = 0;
    for (int unsigned entry = 0; entry < NUM_LIVE_ORDERS; entry++) begin
      if (dut.ref_table[entry] !== '0) begin
        count++;
      end
    end
    return count;
  endfunction

  initial begin
    s_axis_tdata   = 8'h00;
    s_axis_tvalid  = 1'b0;
    s_axis_tlast   = 1'b0;
    s_axis_tuser   = 1'b0;
    captured_count = 0;

    // Reset. It is low from time 0, so no assertion sees an unknown reset at the first edge.
    core_rst_n = 1'b0;
    reset_parser(clear_cycles);
    check_int($sformatf("table_ready after about one cycle per entry (%0d cycles)", clear_cycles),
              (clear_cycles >= NUM_LIVE_ORDERS && clear_cycles <= NUM_LIVE_ORDERS + 2) ? 1 : 0, 1);
    check_int("order table empty after the reset", used_table_entries(), 0);

    check_int("s_axis_tready tied high", int'(s_axis_tready), 1);

    // P1. Add bid, Add ask and a partial Executed give ADD, ADD and REDUCE.
    // The Executed is resolved from the reference table, not from the wrong locate on the wire.
    $display("\n[P1] Add(bid) + Add(ask) + Executed(partial)");
    captured_count = 0;
    build_encap(16'd3);
    itch_add   (16'd1,  64'd100, "B", 32'd500, 64'h4141_504C_2020_2020, 32'd1000000);
    itch_add   (16'd1,  64'd101, "S", 32'd300, 64'h4141_504C_2020_2020, 32'd1010000);
    itch_exec  (16'd99, 64'd100, 32'd200);  // wrong locate on purpose
    finalize_packet();
    packet[10] = 8'hA5;  // non-zero IP header checksum, not part of the UDP sum
    packet[11] = 8'h3C;
    send_packet();

    check_int("P1 update count", captured_count, 3);
    check_int("P1 r_valid (good checksum)", int'(r_valid), 1);
    expect_upd(0, "P1.add-bid", 8'd1, SIDE_BID, 32'd1000000, 32'd500, MSG_ADD);
    expect_upd(1, "P1.add-ask", 8'd1, SIDE_ASK, 32'd1010000, 32'd300, MSG_ADD);
    expect_upd(2, "P1.exec",    8'd1, SIDE_BID, 32'd1000000, 32'd200, MSG_REDUCE);

    // P2. Add, Replace and Cancel, both Replace beats keep the symbol and side of ref 200.
    // Beat 1 removes the old level and beat 2 adds the new one, despite locate 99.
    $display("\n[P2] Add + Replace(2 beats, inherited identity) + Cancel");
    captured_count = 0;
    build_encap(16'd3);
    itch_add    (16'h00E2, 64'd200, "B", 32'hFFFF_FFFF, 64'h4D53_4654_2020_2020, 32'hFFFF_FFFF);
    itch_replace(16'd99, 64'd200, 64'd201, 32'd250, 32'd2050000);
    itch_cancel (16'd99, 64'd201, 32'd100);
    finalize_packet();
    send_packet();

    check_int("P2 update count", captured_count, 4);
    check_int("P2 r_valid (good checksum)", int'(r_valid), 1);
    expect_upd(0, "P2.add",      8'hE2, SIDE_BID, 32'hFFFF_FFFF, 32'hFFFF_FFFF, MSG_ADD);
    expect_upd(1, "P2.repl-del", 8'hE2, SIDE_BID, 32'hFFFF_FFFF, 32'hFFFF_FFFF, MSG_REDUCE);
    expect_upd(2, "P2.repl-add", 8'hE2, SIDE_BID, 32'd2050000, 32'd250, MSG_ADD);
    expect_upd(3, "P2.cancel",   8'hE2, SIDE_BID, 32'd2050000, 32'd100, MSG_REDUCE);

    // P3. A corrupted payload drops r_valid but the update is still forwarded.
    // A payload byte is flipped after the checksum is computed. Cut-through is optimistic.
    $display("\n[P3] Corrupted payload -> r_valid low, update still forwarded");
    captured_count = 0;
    build_encap(16'd1);
    itch_add(16'd3, 64'd300, "B", 32'd700, 64'h5445_5354_2020_2020, 32'd3000000);
    finalize_packet();
    packet[60] = packet[60] ^ 8'hFF;  // a byte inside the ITCH message
    send_packet();

    check_int("P3 r_valid (corrupt)", int'(r_valid), 0);
    check_int("P3 update still forwarded", captured_count, 1);

    // P4. A clean packet after a corrupt one restores r_valid
    $display("\n[P4] Recovery: clean packet restores r_valid");
    captured_count = 0;
    build_encap(16'd1);
    itch_delete(16'd99, 64'd300);  // deletes the order added in P3
    finalize_packet();
    send_packet();

    check_int("P4 r_valid restored", int'(r_valid), 1);
    check_int("P4 update count", captured_count, 1);
    expect_upd(0, "P4.delete", 8'd3, SIDE_BID, 32'd3000000, 32'd700, MSG_REDUCE);

    // P-a. A wrong UDP destination port is filtered.
    // A well-formed Add goes to the wrong port. The Delete after it proves the Add
    // never reached the reference table.
    $display("\n[P-a] wrong UDP dst port (1234) -> filtered");
    captured_count = 0;
    clear_verdicts();
    knob_dst_port = 16'd1234;
    build_encap(16'd1);
    itch_add(16'd10, 64'd1000, "B", 32'd100, STOCK, 32'd5000000);
    finalize_packet();
    send_packet();
    reset_knobs();
    check_int("P-a no update (wrong UDP port)",  captured_count,  0);
    check_int("P-a no open, no verdict",         open_count + good_count + bad_count, 0);
    send_delete_probe(64'd1000);
    check_int("P-a ref table untouched (Delete of ref 1000 silent)", captured_count, 0);

    // Only the high byte of the port is wrong
    captured_count = 0;
    clear_verdicts();
    knob_dst_port = 16'h0051;
    build_encap(16'd1);
    itch_add(16'd10, 64'd1001, "B", 32'd100, STOCK, 32'd5000000);
    finalize_packet();
    send_packet();
    reset_knobs();
    check_int("P-a no update (port high byte wrong)",  captured_count,  0);
    check_int("P-a no open, no verdict (port high)",   open_count + good_count + bad_count, 0);
    send_delete_probe(64'd1001);
    check_int("P-a ref table untouched (Delete of ref 1001 silent)", captured_count, 0);

    // An IPv4 header of 24 bytes. The first byte is not part of the UDP checksum.
    captured_count = 0;
    clear_verdicts();
    build_encap(16'd1);
    itch_add(16'd10, 64'd1002, "B", 32'd100, STOCK, 32'd5000000);
    finalize_packet();
    packet[0] = 8'h46;
    send_packet();
    check_int("P-a no update (IPv4 byte 0 is 0x46)",   captured_count,  0);
    check_int("P-a no open, no verdict (0x46)",        open_count + good_count + bad_count, 0);
    send_delete_probe(64'd1002);
    check_int("P-a ref table untouched (Delete of ref 1002 silent)", captured_count, 0);

    // P-b. The host reply datagram is filtered.
    // A 25-byte datagram to port 50000, shaped so a parser without the filter would emit an ADD.
    $display("\n[P-b] host reply datagram (UDP port 50000, 25 B payload) -> filtered");
    captured_count = 0;
    clear_verdicts();
    knob_dst_port = 16'd50000;
    put_ipudp_hdr();
    for (int i = 0; i < 25; i++) begin
      put8(random_byte());
    end
    packet[28 + 18] = 8'h00;  // message count = 1
    packet[28 + 19] = 8'h01;
    packet[28 + 20] = 8'h00;  // message length = 1
    packet[28 + 21] = 8'h01;
    packet[28 + 22] = "A";    // message type
    finalize_packet();
    check_int("P-b datagram length is 28 + 25", packet_length, 53);
    send_packet();
    reset_knobs();
    check_int("P-b no update (reply datagram)",  captured_count,  0);
    check_int("P-b no open, no verdict",         open_count + good_count + bad_count, 0);

    // P-c. IPv4 protocol TCP is filtered.
    // Protocol 6 with an otherwise valid ITCH Add on DST_PORT.
    $display("\n[P-c] IPv4 protocol TCP with ITCH-looking payload -> filtered");
    captured_count = 0;
    clear_verdicts();
    knob_protocol = 8'd6;
    build_encap(16'd1);
    itch_add(16'd10, 64'd1010, "B", 32'd100, STOCK, 32'd5000000);
    finalize_packet();
    send_packet();
    reset_knobs();
    check_int("P-c no update (protocol TCP)",    captured_count,  0);
    check_int("P-c no open, no verdict",         open_count + good_count + bad_count, 0);
    send_delete_probe(64'd1010);
    check_int("P-c ref table untouched (Delete of ref 1010 silent)", captured_count, 0);

    // P-d. Garbage and truncated packets give no update, then a good packet parses
    $display("\n[P-d] garbage / truncated packets -> no update, parser recovers");
    captured_count = 0;
    clear_verdicts();
    packet_length = 0;
    for (int i = 0; i < 28; i++) begin
      put8(random_byte());
    end
    packet[0] = 8'h00;  // not IPv4, whatever else is random
    send_packet();
    packet_length = 0;
    for (int i = 0; i < 40; i++) begin
      put8(random_byte());
    end
    send_packet();
    check_int("P-d no update (garbage 28 B / 40 B)", captured_count,  0);
    check_int("P-d no open, no verdict (garbage)",   open_count + good_count + bad_count, 0);

    // The header is accepted, then tlast arrives in the middle of an ITCH message
    build_encap(16'd1);
    itch_add(16'd10, 64'd1020, "B", 32'd100, STOCK, 32'd5000000);
    finalize_packet();
    packet_length = 60;
    send_packet();
    check_int("P-d no update (truncated mid-message)", captured_count, 0);

    // A good packet right after parses normally
    build_encap(16'd1);
    itch_add(16'd12, 64'd1030, "S", 32'd250, STOCK, 32'd6000000);
    finalize_packet();
    send_packet();
    check_int("P-d recovery: update count", captured_count, 1);
    check_int("P-d recovery: r_valid",      int'(r_valid), 1);
    expect_upd(0, "P-d.recover", 8'd12, SIDE_ASK, 32'd6000000, 32'd250, MSG_ADD);

    // P-e. An unsupported ITCH type then an Add, only the Add updates.
    // The unsupported message is type S (System Event, 12 bytes).
    $display("\n[P-e] unsupported type 'S' then Add -> only the Add updates");
    captured_count = 0;
    clear_verdicts();
    build_encap(16'd2);
    put16(16'd12);
    put8("S");
    put16(16'd0);
    put16(16'd0);
    put48(48'd0);
    put8("O");
    itch_add(16'd13, 64'd1040, "B", 32'd75, STOCK, 32'd7000000);
    finalize_packet();
    send_packet();
    check_int("P-e update count",  captured_count,  1);
    check_int("P-e r_valid",       int'(r_valid), 1);
    expect_upd(0, "P-e.add", 8'd13, SIDE_BID, 32'd7000000, 32'd75, MSG_ADD);

    // P-f. A partial then a full Cancel each give a REDUCE of the cancelled shares
    $display("\n[P-f] Add, Cancel partial, Cancel remainder -> ADD, REDUCE, REDUCE");
    captured_count = 0;
    clear_verdicts();
    build_encap(16'd3);
    itch_add   (16'd14, 64'd1050, "B", 32'd500, STOCK, 32'd1500000);
    itch_cancel(16'd99, 64'd1050, 32'd200);
    itch_cancel(16'd99, 64'd1050, 32'd300);
    finalize_packet();
    send_packet();
    check_int("P-f update count", captured_count, 3);
    expect_upd(0, "P-f.add",         8'd14, SIDE_BID, 32'd1500000, 32'd500, MSG_ADD);
    expect_upd(1, "P-f.cancel-part", 8'd14, SIDE_BID, 32'd1500000, 32'd200, MSG_REDUCE);
    expect_upd(2, "P-f.cancel-full", 8'd14, SIDE_BID, 32'd1500000, 32'd300, MSG_REDUCE);

    // P-g. UDP checksum gives frame_bad when bad and frame_good when good or zero.
    // A bad checksum on an accepted packet still forwards the updates (optimistic).
    // One frame_bad pulse follows the tlast.
    $display("\n[P-g] UDP checksum -> frame_bad (bad), frame_good (good / zero)");

    // g1. Bad checksum
    captured_count = 0;
    clear_verdicts();
    build_encap(16'd1);
    itch_add(16'd15, 64'd1060, "B", 32'd10, STOCK, 32'd8000000);
    finalize_packet();
    packet[26] = packet[26] ^ 8'hFF;
    send_packet();
    check_int("P-g bad csum: update still forwarded", captured_count,  1);
    check_int("P-g bad csum: r_valid low",            int'(r_valid), 0);
    check_int("P-g bad csum: one frame_bad pulse",    bad_count,  1);
    check_int("P-g bad csum: no frame_good",          good_count, 0);
    check_int("P-g bad csum: one frame_open",         open_count, 1);

    // g2. Good checksum
    captured_count = 0;
    clear_verdicts();
    build_encap(16'd1);
    itch_add(16'd15, 64'd1061, "B", 32'd10, STOCK, 32'd8000000);
    finalize_packet();
    send_packet();
    check_int("P-g good csum: update forwarded",      captured_count,  1);
    check_int("P-g good csum: r_valid high",          int'(r_valid), 1);
    check_int("P-g good csum: one frame_good",        good_count, 1);
    check_int("P-g good csum: no frame_bad",          bad_count,  0);

    // g3. A zero checksum field means no checksum
    captured_count = 0;
    clear_verdicts();
    build_encap(16'd1);
    itch_add(16'd15, 64'd1062, "B", 32'd10, STOCK, 32'd8000000);
    finalize_packet();
    packet[26] = 8'h00;
    packet[27] = 8'h00;
    send_packet();
    check_int("P-g zero csum: update forwarded",      captured_count,  1);
    check_int("P-g zero csum: r_valid high",          int'(r_valid), 1);
    check_int("P-g zero csum: one frame_good",        good_count, 1);
    check_int("P-g zero csum: no frame_bad",          bad_count,  0);

    // g4. A rejected packet with a bad checksum opens no frame and sends no verdict
    captured_count = 0;
    clear_verdicts();
    knob_dst_port = 16'd1234;
    build_encap(16'd1);
    itch_add(16'd15, 64'd1063, "B", 32'd10, STOCK, 32'd8000000);
    finalize_packet();
    packet[26] = packet[26] ^ 8'hFF;
    send_packet();
    reset_knobs();
    check_int("P-g rejected + bad csum: no update",       captured_count,  0);
    check_int("P-g rejected + bad csum: no open, no verdict", open_count + good_count + bad_count, 0);

    // g5. Two bad packets back to back give two separate pulses
    captured_count = 0;
    clear_verdicts();
    for (int k = 0; k < 2; k++) begin
      build_encap(16'd1);
      itch_add(16'd15, 64'd1064 + 64'(k), "B", 32'd10, STOCK, 32'd8000000);
      finalize_packet();
      packet[27] = packet[27] ^ 8'h5A;
      send_packet();
    end
    check_int("P-g two bad packets: two pulses", bad_count, 2);

    // P-h. References 5 and 1029 share a table slot, a known limitation of the parser.
    // The reference table is indexed directly by ref[9:0] with no collision
    // detection, so Delete 5 resolves against whichever Add landed last.
    $display("\n[P-h] ref aliasing: Add 5, Add 1029, Delete 5");
    captured_count = 0;
    clear_verdicts();
    build_encap(16'd3);
    itch_add   (16'd6, 64'd5,    "B", 32'd111, STOCK, 32'd4000000);
    itch_add   (16'd7,  64'd1029, "S", 32'd222, STOCK, 32'd4100000);
    itch_delete(16'd99, 64'd5);
    finalize_packet();
    send_packet();
    check_int("P-h update count (Delete resolves)", captured_count, 3);
    expect_upd(0, "P-h.add-5",    8'd6, SIDE_BID, 32'd4000000, 32'd111, MSG_ADD);
    expect_upd(1, "P-h.add-1029", 8'd7, SIDE_ASK, 32'd4100000, 32'd222, MSG_ADD);

    // Delete 5 removes the level of the later Add (ref 1029), not the level of ref 5
    expect_upd(2, "P-h.delete-5 (aliased to ref 1029)", 8'd7, SIDE_ASK, 32'd4100000, 32'd222, MSG_REDUCE);

    // P-i. Latency from the last message byte to m_axis_tvalid, per message type.
    // Two padding bytes follow each message so its last byte is not the tlast beat.
    $display("\n[P-i] FS-2 latency, last message byte -> m_axis_tvalid");
    tready_always = 1'b1;  // an always-ready book, so tready does not hide the latency

    // Seed the reference table
    captured_count = 0;
    build_encap(16'd4);
    itch_add(16'd20, 64'd1501, "B", 32'd400, STOCK, 32'd2500000);
    itch_add(16'd20, 64'd1502, "B", 32'd400, STOCK, 32'd2510000);
    itch_add(16'd20, 64'd1503, "B", 32'd400, STOCK, 32'd2520000);
    itch_add(16'd20, 64'd1504, "B", 32'd400, STOCK, 32'd2530000);
    finalize_packet();
    send_packet();
    check_int("P-i seed update count", captured_count, 4);

    // Add
    build_encap(16'd1);
    itch_add(16'd20, 64'd1500, "B", 32'd400, STOCK, 32'd2540000);
    message_end_beat = packet_length - 1;
    put8(8'h00);
    put8(8'h00);
    finalize_packet();
    send_measured(message_end_beat, latency_a);
    check_int("P-i A update count", captured_count, 1);

    // Executed
    build_encap(16'd1);
    itch_exec(16'd99, 64'd1501, 32'd100);
    message_end_beat = packet_length - 1;
    put8(8'h00);
    put8(8'h00);
    finalize_packet();
    send_measured(message_end_beat, latency_e);
    check_int("P-i E update count", captured_count, 1);

    // Cancel
    build_encap(16'd1);
    itch_cancel(16'd99, 64'd1502, 32'd100);
    message_end_beat = packet_length - 1;
    put8(8'h00);
    put8(8'h00);
    finalize_packet();
    send_measured(message_end_beat, latency_x);
    check_int("P-i X update count", captured_count, 1);

    // Delete
    build_encap(16'd1);
    itch_delete(16'd99, 64'd1503);
    message_end_beat = packet_length - 1;
    put8(8'h00);
    put8(8'h00);
    finalize_packet();
    send_measured(message_end_beat, latency_d);
    check_int("P-i D update count", captured_count, 1);

    // Replace, two beats, the latency is that of the first
    build_encap(16'd1);
    itch_replace(16'd99, 64'd1504, 64'd1505, 32'd300, 32'd2550000);
    message_end_beat = packet_length - 1;
    put8(8'h00);
    put8(8'h00);
    finalize_packet();
    send_measured(message_end_beat, latency_u);
    check_int("P-i U update count", captured_count, 2);

    $display("  measured FS-2 latency (cycles): A=%0d E=%0d X=%0d D=%0d U=%0d",
             latency_a, latency_e, latency_x, latency_d, latency_u);
    check_int("P-i FS-2 latency A", latency_a, LAT_A);
    check_int("P-i FS-2 latency E", latency_e, LAT_E);
    check_int("P-i FS-2 latency X", latency_x, LAT_X);
    check_int("P-i FS-2 latency D", latency_d, LAT_D);
    check_int("P-i FS-2 latency U", latency_u, LAT_U);
    tready_always = 1'b0;

    // P-j. Cancel of more than the order has left.
    // The REDUCE carries only what was left. The entry goes invalid, so a second
    // Cancel emits nothing.
    $display("\n[P-j] over-cancel -> REDUCE by what was left, then nothing");
    captured_count = 0;
    build_encap(16'd3);
    itch_add   (16'd30, 64'd1600, "S", 32'd100, STOCK, 32'd3500000);
    itch_cancel(16'd99, 64'd1600, 32'd150);
    itch_cancel(16'd99, 64'd1600, 32'd10);
    finalize_packet();
    send_packet();
    check_int("P-j update count (second cancel silent)", captured_count, 2);
    expect_upd(0, "P-j.add",         8'd30, SIDE_ASK, 32'd3500000, 32'd100, MSG_ADD);
    expect_upd(1, "P-j.over-cancel", 8'd30, SIDE_ASK, 32'd3500000, 32'd100, MSG_REDUCE);

    // P-k. Replace while the book is busy, both beats in order.
    // With tready forced low, beat 1 is held unchanged and beat 2 waits behind it.
    // The new reference is written meanwhile, so a Delete of it reduces by the new shares.
    $display("\n[P-k] Replace with a busy book -> both beats, in order");
    captured_count = 0;
    build_encap(16'd1);
    itch_add(16'd31, 64'd1700, "B", 32'd400, STOCK, 32'd3600000);
    finalize_packet();
    send_packet();
    check_int("P-k seed update count", captured_count, 1);

    captured_count = 0;
    tready_block   = 1'b1;
    build_encap(16'd1);
    itch_replace(16'd99, 64'd1700, 64'd1701, 32'd250, 32'd3650000);
    finalize_packet();
    send_packet();
    check_int("P-k beat 1 waiting, beat 2 not sent", captured_count, 1);
    expect_upd(0, "P-k.beat1", 8'd31, SIDE_BID, 32'd3600000, 32'd400, MSG_REDUCE);
    repeat (5) @(posedge core_clk);
    check_int("P-k beat 1 still held", int'(m_axis_tvalid), 1);
    tready_block = 1'b0;
    repeat (20) @(posedge core_clk);
    check_int("P-k update count after release", captured_count, 2);
    expect_upd(1, "P-k.beat2", 8'd31, SIDE_BID, 32'd3650000, 32'd250, MSG_ADD);

    captured_count = 0;
    build_encap(16'd1);
    itch_delete(16'd99, 64'd1701);
    finalize_packet();
    send_packet();
    check_int("P-k new ref live: update count", captured_count, 1);
    expect_upd(0, "P-k.delete-new", 8'd31, SIDE_BID, 32'd3650000, 32'd250, MSG_REDUCE);
    send_delete_probe(64'd1700);
    check_int("P-k old ref retired", captured_count, 0);

    // P-l. Partial Cancel then Delete.
    // The Delete reduces by the remainder.
    $display("\n[P-l] Add 500, Cancel 120, Delete -> REDUCE 120, REDUCE 380");
    captured_count = 0;
    build_encap(16'd3);
    itch_add   (16'd32, 64'd1800, "B", 32'd500, STOCK, 32'd3700000);
    itch_cancel(16'd99, 64'd1800, 32'd120);
    itch_delete(16'd99, 64'd1800);
    finalize_packet();
    send_packet();
    check_int("P-l update count", captured_count, 3);
    expect_upd(1, "P-l.cancel", 8'd32, SIDE_BID, 32'd3700000, 32'd120, MSG_REDUCE);
    expect_upd(2, "P-l.delete", 8'd32, SIDE_BID, 32'd3700000, 32'd380, MSG_REDUCE);

    // P-m. Good one-Add frame, frame_open and frame_good timing.
    // The book is always ready. frame_open rises on the edge after byte 24 is sampled.
    // frame_good follows once the update has been taken.
    $display("\n[P-m] good frame: frame_open at byte 24, frame_good after the update");
    tready_always = 1'b1;
    captured_count = 0;
    clear_verdicts();
    build_encap(16'd1);
    itch_add(16'd40, 64'd1900, "B", 32'd10, STOCK, 32'd9000000);
    finalize_packet();
    latency_target_beat = 24;
    send_packet();
    latency_target_beat = -1;
    check_int("P-m update count",              captured_count,  1);
    check_int("P-m one frame_open",            open_count, 1);
    check_int("P-m frame_open 1 edge after byte 24", open_cycle - latency_beat_cycle, 1);
    check_int("P-m one frame_good",            good_count, 1);
    check_int("P-m no frame_bad",              bad_count,  0);
    check_int("P-m frame_open low after the pulse", int'(frame_open), 0);
    check_int("P-m pulse 2 edges after the update is taken", good_cycle - accept_cycle, 2);
    $display("  tlast -> frame_good: %0d cycles (one Add, tready high)", good_cycle - tlast_cycle);
    check_int("P-m tlast -> frame_good cycles", good_cycle - tlast_cycle, 4);
    tready_always = 1'b0;

    // P-n. The RX MAC error bit gives frame_bad, rejected or short packets give nothing.
    // The error bit on tlast makes the frame bad even with a good checksum. A rejected
    // packet, or one that ends by byte 24, never opens a frame whatever the bit says.
    $display("\n[P-n] tuser on tlast -> frame_bad; rejected / short -> nothing");
    captured_count = 0;
    clear_verdicts();
    knob_tuser = 1'b1;
    build_encap(16'd1);
    itch_add(16'd41, 64'd1901, "B", 32'd10, STOCK, 32'd9010000);
    finalize_packet();
    send_packet();
    knob_tuser = 1'b0;
    check_int("P-n tuser: update forwarded",   captured_count,  1);
    check_int("P-n tuser: r_valid (csum ok)",  int'(r_valid), 1);
    check_int("P-n tuser: one frame_bad",      bad_count,  1);
    check_int("P-n tuser: no frame_good",      good_count, 0);

    // A good frame right after is good again
    captured_count = 0;
    clear_verdicts();
    build_encap(16'd1);
    itch_add(16'd41, 64'd1902, "B", 32'd10, STOCK, 32'd9020000);
    finalize_packet();
    send_packet();
    check_int("P-n next frame: frame_good",    good_count, 1);
    check_int("P-n next frame: no frame_bad",  bad_count,  0);

    // A rejected packet (wrong port) with tuser set
    captured_count = 0;
    clear_verdicts();
    knob_tuser    = 1'b1;
    knob_dst_port = 16'd1234;
    build_encap(16'd1);
    itch_add(16'd41, 64'd1903, "B", 32'd10, STOCK, 32'd9030000);
    finalize_packet();
    send_packet();
    reset_knobs();
    knob_tuser = 1'b0;
    check_int("P-n rejected: no update",       captured_count,  0);
    check_int("P-n rejected: no open, no verdict", open_count + good_count + bad_count, 0);

    // tlast before byte 24 and on byte 24 itself
    for (int n = 20; n <= 25; n += 5) begin
      captured_count = 0;
      clear_verdicts();
      build_encap(16'd1);
      itch_add(16'd41, 64'd1904, "B", 32'd10, STOCK, 32'd9040000);
      finalize_packet();
      packet_length = n;
      send_packet();
      check_int($sformatf("P-n %0d-byte packet: no open, no verdict", n),
                open_count + good_count + bad_count, 0);
    end

    // P-o. A frame ending with a Replace on a busy book, the pulse follows beat 2.
    // The book goes busy while the Replace is resolved, so beat 1 is held and beat 2
    // waits behind it. The pulse must come only after beat 2 is accepted.
    $display("\n[P-o] frame ending with a Replace, busy book -> pulse after beat 2");
    captured_count = 0;
    clear_verdicts();
    build_encap(16'd2);
    itch_add    (16'd42, 64'd1910, "B", 32'd400, STOCK, 32'd9100000);
    itch_replace(16'd99, 64'd1910, 64'd1911, 32'd250, 32'd9150000);
    finalize_packet();
    knob_block_beat = 100;  // after the Add has been taken
    send_packet();
    knob_block_beat = -1;
    check_int("P-o Add + beat 1 seen, beat 2 held back", captured_count, 2);
    check_int("P-o frame still open",          int'(frame_open), 1);
    check_int("P-o no verdict while beat 1 is held", good_count + bad_count, 0);
    tready_block = 1'b0;
    repeat (30) @(posedge core_clk);
    check_int("P-o update count after release", captured_count, 3);
    expect_upd(2, "P-o.beat2", 8'd42, SIDE_BID, 32'd9150000, 32'd250, MSG_ADD);
    check_int("P-o one frame_good",            good_count, 1);
    check_int("P-o no frame_bad",              bad_count,  0);
    check_int("P-o pulse 2 edges after beat 2 is taken", good_cycle - accept_cycle, 2);
    check_int("P-o frame_open low after the pulse", int'(frame_open), 0);

    // P-p. A 1 byte message is only its type byte. It completes at once, and the next length
    // field or the packet end follows. An unsupported type sends nothing to the book.
    $display("\n[P-p] 1 byte message, then an Add / alone in the packet");
    captured_count = 0;
    clear_verdicts();
    build_encap(16'd2);
    put16(16'd1);
    put8("S");
    itch_add(16'd43, 64'd1920, "B", 32'd60, STOCK, 32'd9200000);
    finalize_packet();
    send_packet();
    check_int("P-p short then Add: update count", captured_count, 1);
    expect_upd(0, "P-p.add", 8'd43, SIDE_BID, 32'd9200000, 32'd60, MSG_ADD);
    check_int("P-p short then Add: one frame_good", good_count, 1);

    captured_count = 0;
    clear_verdicts();
    build_encap(16'd1);
    put16(16'd1);
    put8("S");
    finalize_packet();
    send_packet();
    check_int("P-p short alone: no update", captured_count, 0);
    check_int("P-p short alone: one frame_good", good_count, 1);
    check_int("P-p short alone: r_valid", int'(r_valid), 1);

    // P-q. The timestamp wraps, a message may run past its fields, and the filter can be off.
    // The counter step is raised while the bus is idle so the stamp passes every bit.
    // An Add and a Replace with 4 extra bytes must keep their price, the extra bytes are ignored.
    // The second parser has PKT_FILTER_EN 0, so it takes the Add sent to the wrong port.
    $display("\n[P-q] timestamp wrap, long Add and Replace, filter off");
    ts_step = 16'd257;
    repeat (300) @(posedge core_clk);  // over 65536, so the stamp wraps at least once
    while (timestamp_now < 16'hC000) begin
      @(posedge core_clk);  // stop with bits 15 and 14 set, so the updates below carry them
    end
    ts_step = 16'd1;

    captured_count = 0;
    clear_verdicts();
    build_encap(16'd2);
    begin
      int msg_start;

      msg_start = packet_length;
      itch_add(16'd50, 64'd2000, "S", 32'd123, STOCK, 32'h0102_0304);
      packet[msg_start]     = 8'd0;
      packet[msg_start + 1] = 8'd40;  // 4 bytes longer than an Add
      repeat (4) put8(8'hEE);

      msg_start = packet_length;
      itch_replace(16'd99, 64'd2000, 64'd2001, 32'd77, 32'h0A0B_0C0D);
      packet[msg_start]     = 8'd0;
      packet[msg_start + 1] = 8'd39;  // 4 bytes longer than a Replace
      repeat (4) put8(8'hEE);
    end
    finalize_packet();
    send_packet();
    repeat (40) @(posedge core_clk);  // the verdict waits for the busy book to take the 3 updates
    check_int("P-q long messages: update count", captured_count, 3);
    check_int("P-q long messages: r_valid", int'(r_valid), 1);
    check_int("P-q long messages: one frame_good", good_count, 1);
    expect_upd(0, "P-q.add",      8'd50, SIDE_ASK, 32'h0102_0304, 32'd123, MSG_ADD);
    expect_upd(1, "P-q.repl-del", 8'd50, SIDE_ASK, 32'h0102_0304, 32'd123, MSG_REDUCE);
    expect_upd(2, "P-q.repl-add", 8'd50, SIDE_ASK, 32'h0A0B_0C0D, 32'd77, MSG_ADD);

    // The same wrong port as P-a, now with the filter off
    captured_count = 0;
    clear_verdicts();
    nf_count      = 0;
    nf_good_count = 0;
    nf_en         = 1'b1;
    knob_dst_port = 16'd1234;
    build_encap(16'd1);
    itch_add(16'd9, 64'd3000, "B", 32'd5, STOCK, 32'd777);
    finalize_packet();
    send_packet();
    reset_knobs();
    nf_en = 1'b0;
    check_int("P-q filter on: no update (wrong port)", captured_count, 0);
    check_int("P-q filter off: one update (wrong port)", nf_count, 1);
    check_int("P-q filter off: price",    int'(nf_update.price),     777);
    check_int("P-q filter off: quantity", int'(nf_update.quantity),  5);
    check_int("P-q filter off: symbol",   int'(nf_update.symbol_id), 9);
    check_int("P-q filter off: one frame_good", nf_good_count, 1);

    // P-r. A reset empties the order table. The references are the first and last entries and
    // the two around the middle. A Delete of each is silent afterwards, and the table works again.
    $display("\n[P-r] a reset clears the order table");
    captured_count = 0;
    build_encap(16'd4);
    itch_add(16'd2, 64'd0,    "B", 32'd10, STOCK, 32'd1000);
    itch_add(16'd2, 64'd511,  "S", 32'd20, STOCK, 32'd2000);
    itch_add(16'd2, 64'd512,  "B", 32'd30, STOCK, 32'd3000);
    itch_add(16'd2, 64'd1023, "S", 32'd40, STOCK, 32'd4000);
    finalize_packet();
    send_packet();
    repeat (40) @(posedge core_clk);  // the busy book takes the updates
    check_int("P-r four Adds: update count", captured_count, 4);
    check_int("P-r order table not empty before the reset", (used_table_entries() > 0) ? 1 : 0, 1);

    reset_parser(clear_cycles);
    check_int("P-r order table empty after the reset", used_table_entries(), 0);
    send_delete_probe(64'd0);
    check_int("P-r Delete of ref 0 silent", captured_count, 0);
    send_delete_probe(64'd511);
    check_int("P-r Delete of ref 511 silent", captured_count, 0);
    send_delete_probe(64'd512);
    check_int("P-r Delete of ref 512 silent", captured_count, 0);
    send_delete_probe(64'd1023);
    check_int("P-r Delete of ref 1023 silent", captured_count, 0);

    captured_count = 0;
    build_encap(16'd2);
    itch_add   (16'd2,  64'd1023, "S", 32'd40, STOCK, 32'd4000);
    itch_delete(16'd99, 64'd1023);
    finalize_packet();
    send_packet();
    repeat (40) @(posedge core_clk);
    check_int("P-r Add and Delete after the clear: update count", captured_count, 2);
    expect_upd(1, "P-r.delete", 8'd2, SIDE_ASK, 32'd4000, 32'd40, MSG_REDUCE);

    // P-s. A reset at any point of a packet leaves nothing behind. A cut packet meets a busy book,
    // so an update is waiting. The whole packet needs a ready one for its Replace to finish.
    $display("\n[P-s] reset at every byte of an Add and Replace packet");
    begin
      int cut_length;
      int open_hits;     // resets that hit while frame_open was high
      int update_hits;   // resets that hit while an update was waiting
      int resolve_hits;  // resets that hit while the resolve FSM was not idle

      build_cut_packet();
      cut_length   = packet_length;
      open_hits    = 0;
      update_hits  = 0;
      resolve_hits = 0;
      bad_resets   = 0;
      bad_packets  = 0;

      for (int unsigned cut = 1; cut <= 32'(cut_length); cut++) begin
        build_cut_packet();
        captured_count = 0;
        tready_block   = (cut < 32'(cut_length));
        send_cut(int'(cut));
        if (frame_open) begin
          open_hits++;
        end
        if (m_axis_tvalid || update_pending) begin
          update_hits++;
        end
        if (res_state_now != RES_IDLE) begin
          resolve_hits++;
        end
        reset_and_check($sformatf("cut %0d", cut));
      end

      // The whole packet with a ready book, reset tail cycles after its last byte
      for (int unsigned tail = 0; tail <= MAX_TAIL; tail++) begin
        build_cut_packet();
        captured_count = 0;
        send_cut(packet_length);
        repeat (tail) @(negedge core_clk);
        if (res_state_now != RES_IDLE) begin
          resolve_hits++;
        end
        reset_and_check($sformatf("tail %0d", tail));
      end

      // The same for a Replace alone, of an order added in a packet just before
      for (int unsigned tail = 0; tail <= MAX_TAIL; tail++) begin
        build_encap(16'd1);
        itch_add(16'd60, 64'd2100, "B", 32'd100, STOCK, 32'd1234000);
        finalize_packet();
        send_packet();
        build_encap(16'd1);
        itch_replace(16'd99, 64'd2100, 64'd2101, 32'd90, 32'd1250000);
        finalize_packet();
        captured_count = 0;
        send_cut(packet_length);
        repeat (tail) @(negedge core_clk);
        if (res_state_now != RES_IDLE) begin
          resolve_hits++;
        end
        reset_and_check($sformatf("Replace tail %0d", tail));
      end

      check_int("P-s resets that left state behind", bad_resets, 0);
      check_int("P-s resets after which a clean packet failed", bad_packets, 0);
      check_min("P-s resets while the resolve FSM was busy", resolve_hits, 4);
      check_min("P-s resets with frame_open high", open_hits, 1);
      check_min("P-s resets with an update waiting", update_hits, 1);
    end

    // P-t. Locates 258 and 16'hFF00 have the low bytes of assets 2 and 0, and 255 is the highest
    // id. All give symbol 255. The Executed on locate 99 takes it from the table.
    $display("\n[P-t] Stock Locate too large for the symbol id");
    captured_count = 0;
    build_encap(16'd4);
    itch_add (16'd258,    64'd700, "B", 32'd10, STOCK, 32'd1000);
    itch_add (16'hFF00,   64'd701, "S", 32'd20, STOCK, 32'd2000);
    itch_add (16'd255,    64'd702, "B", 32'd30, STOCK, 32'd3000);
    itch_exec(16'd99,     64'd700, 32'd4);
    finalize_packet();
    send_packet();
    repeat (40) @(posedge core_clk);  // the busy book takes the updates
    check_int("P-t update count", captured_count, 4);
    expect_upd(0, "P-t.locate-258",   8'd255, SIDE_BID, 32'd1000, 32'd10, MSG_ADD);
    expect_upd(1, "P-t.locate-ff00",  8'd255, SIDE_ASK, 32'd2000, 32'd20, MSG_ADD);
    expect_upd(2, "P-t.locate-255",   8'd255, SIDE_BID, 32'd3000, 32'd30, MSG_ADD);
    expect_upd(3, "P-t.executed",     8'd255, SIDE_BID, 32'd1000, 32'd4,  MSG_REDUCE);

    // Summary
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

  // Watchdog
  initial begin
    #2000000;
    $display("  [FAIL] watchdog timeout");
    $fatal(1, "watchdog timeout");
  end

endmodule
