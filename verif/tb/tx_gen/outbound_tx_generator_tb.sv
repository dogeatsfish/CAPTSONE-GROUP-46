//==============================================================================
// outbound_tx_generator_tb
//
// Testbench of outbound_tx_generator, which turns an approved trade into an
// IPv4, UDP and OUCH Enter Order packet, one byte per cycle.
//
// It drives a trade, captures the byte stream, and compares it with a golden
// packet built in the bench with its own code. Beyond the byte compare it checks
//   The IP header checksum by the receiver rule, the ones-complement sum is 0xFFFF.
//   The IP total length and UDP length against the expected lengths.
//   m_axis_tlast on the final byte and nowhere else, also never while idle.
//   s_axis_trade_tready high when idle, and seen low while a packet goes out.
//   UserRefNum rising by one per trade, and the latency field.
//
// Tests
//   T1  A buy of AAPL, the first packet
//   T2  A sell of MSFT, the next UserRefNum and a different side and symbol
//   T3  No room in the TX FIFO, the generator stalls and starts when room appears
//   T4  All trade fields at their largest and the timestamp wrapped, so the latency wraps
//   T5  Four trades behind each other with valid held, each waits for the frame before it
//   T6  High UserRefNum and identification values, forced into the counters while idle
//
// Clock is core_clk. A packet is 77 bytes and the run ends after about two thousand cycles.
//==============================================================================

`timescale 1ns/1ps

module outbound_tx_generator_tb
  import ct_pkg::*;
  import ct_tb_pkg::*;
;

  // Packet geometry and constants, copied from the localparams of the DUT
  localparam int PKT_LEN     = 77;  // IP header, UDP header, OUCH order and latency
  localparam int IP_HDR_LEN  = 20;
  localparam int UDP_HDR_LEN = 8;

  localparam logic [31:0] SRC_IP   = 32'hC0A8_0001;
  localparam logic [31:0] DST_IP   = 32'hC0A8_0002;
  localparam logic [15:0] SRC_PORT = 16'd50000;
  localparam logic [15:0] DST_PORT = 16'd50001;
  localparam logic [7:0]  IP_TTL   = 8'd64;
  localparam logic [7:0]  IP_PROTO = 8'd17;  // UDP

  localparam logic [7:0]  OUCH_SPACE  = 8'h20;
  localparam logic [7:0]  OUCH_TYPE_O = 8'h4F;  // Enter Order
  localparam logic [7:0]  SIDE_BUY    = 8'h42;  // 'B'
  localparam logic [7:0]  SIDE_SELL   = 8'h53;  // 'S'

  // Sizes of the frame monitor, T5 and T6
  localparam int FRAME_SLOTS   = 32;           // frames the monitor can hold
  localparam int QUEUED_TRADES = 4;            // trades T5 sends behind each other
  localparam int BURST_TRADES  = 4;            // trades T6 sends from each start point
  localparam int WAIT_LIMIT    = 4 * PKT_LEN;  // most cycles a wait for one frame may take
  localparam int SETTLE_CYCLES = 4;            // the checksum pipeline after a force

  // Clock, reset and the DUT ports
  logic core_clk;
  logic core_rst_n;

  logic [TRADE_W-1:0]     s_axis_trade_tdata;
  logic                   s_axis_trade_tuser;
  logic                   s_axis_trade_tvalid;
  logic                   s_axis_trade_tready;
  logic                   fifo_has_room;
  logic [TIMESTAMP_W-1:0] timestamp_now;
  logic [7:0]             m_axis_tdata;
  logic                   m_axis_tvalid;
  logic                   m_axis_tlast;

  initial core_clk = 1'b0;
  always #(CORE_PERIOD_NS/2.0) core_clk = ~core_clk;  // 225 MHz

  // The free-running timestamp counter that the top level provides in the real system.
  // T4 raises the step for a while to take it through a wrap.
  logic [15:0] ts_step = 16'd1;
  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      timestamp_now <= 16'd0;
    end else begin
      timestamp_now <= timestamp_now + ts_step;
    end
  end

  outbound_tx_generator dut (
    .core_clk            (core_clk),
    .core_rst_n          (core_rst_n),
    .s_axis_trade_tdata  (s_axis_trade_tdata),
    .s_axis_trade_tuser  (s_axis_trade_tuser),
    .s_axis_trade_tvalid (s_axis_trade_tvalid),
    .s_axis_trade_tready (s_axis_trade_tready),
    .fifo_has_room       (fifo_has_room),
    .timestamp_now       (timestamp_now),
    .m_axis_tdata        (m_axis_tdata),
    .m_axis_tvalid       (m_axis_tvalid),
    .m_axis_tlast        (m_axis_tlast)
  );

  // The IP header checksum of the golden packet, from its header fields
  function automatic logic [15:0] ip_checksum(input logic [15:0] total_len,
                                              input logic [15:0] id16);
    logic [31:0] s;
    s = 32'h0;
    s += 32'h0000_4500;
    s += {16'h0, total_len};
    s += {16'h0, id16};
    s += 32'h0000_4000;
    s += {16'h0, IP_TTL, IP_PROTO};
    s += {16'h0, SRC_IP[31:16]};
    s += {16'h0, SRC_IP[15:0]};
    s += {16'h0, DST_IP[31:16]};
    s += {16'h0, DST_IP[15:0]};
    s = (s & 32'h0000_FFFF) + (s >> 16);
    s = (s & 32'h0000_FFFF) + (s >> 16);
    return ~s[15:0];
  endfunction

  // Fills exp with the expected packet, byte by byte
  task automatic build_expected(input logic        trade_is_buy,
                                input logic [63:0] symbol,
                                input logic [31:0] qty,
                                input logic [31:0] price,
                                input logic [31:0] user_ref,
                                input logic [15:0] ident,
                                input logic [15:0] latency,
                                ref   logic [7:0]  exp [0:127]);
    logic [15:0] checksum;
    for (int i = 0; i < 128; i++) begin
      exp[i] = 8'h00;
    end
    checksum = ip_checksum(16'(PKT_LEN), ident);

    // IPv4 header
    exp[0]  = 8'h45;
    exp[2]  = 8'(PKT_LEN >> 8);
    exp[3]  = 8'(PKT_LEN);
    exp[4]  = ident[15:8];
    exp[5]  = ident[7:0];
    exp[6]  = 8'h40;
    exp[8]  = IP_TTL;
    exp[9]  = IP_PROTO;
    exp[10] = checksum[15:8];
    exp[11] = checksum[7:0];
    exp[12] = SRC_IP[31:24];
    exp[13] = SRC_IP[23:16];
    exp[14] = SRC_IP[15:8];
    exp[15] = SRC_IP[7:0];
    exp[16] = DST_IP[31:24];
    exp[17] = DST_IP[23:16];
    exp[18] = DST_IP[15:8];
    exp[19] = DST_IP[7:0];

    // UDP header, bytes 26 and 27 are the checksum and stay 0
    exp[20] = SRC_PORT[15:8];
    exp[21] = SRC_PORT[7:0];
    exp[22] = DST_PORT[15:8];
    exp[23] = DST_PORT[7:0];
    exp[24] = 8'((PKT_LEN-IP_HDR_LEN) >> 8);
    exp[25] = 8'(PKT_LEN-IP_HDR_LEN);

    // OUCH Enter Order, bytes 46 to 49 are the upper half of the price and stay 0
    exp[28] = OUCH_TYPE_O;
    exp[29] = user_ref[31:24];
    exp[30] = user_ref[23:16];
    exp[31] = user_ref[15:8];
    exp[32] = user_ref[7:0];
    exp[33] = trade_is_buy ? SIDE_BUY : SIDE_SELL;
    exp[34] = qty[31:24];
    exp[35] = qty[23:16];
    exp[36] = qty[15:8];
    exp[37] = qty[7:0];
    exp[38] = symbol[63:56];
    exp[39] = symbol[55:48];
    exp[40] = symbol[47:40];
    exp[41] = symbol[39:32];
    exp[42] = symbol[31:24];
    exp[43] = symbol[23:16];
    exp[44] = symbol[15:8];
    exp[45] = symbol[7:0];
    exp[50] = price[31:24];
    exp[51] = price[23:16];
    exp[52] = price[15:8];
    exp[53] = price[7:0];

    // ClOrdID is all spaces. Time in force to cross type (54 to 58) and appendage length (73, 74) stay 0.
    for (int i = 59; i <= 72; i++) begin
      exp[i] = OUCH_SPACE;
    end

    // Latency field
    exp[75] = latency[15:8];
    exp[76] = latency[7:0];
  endtask

  // The captured packet, filled by the capture thread of run_trade
  logic [7:0] capture [0:127];  // every byte of the packet
  int         capture_len;      // bytes captured
  int         tlast_count;      // cycles with tlast high
  int         tlast_pos;        // byte index of the tlast, -1 if none

  // Every frame the DUT sends, stored as it ends, apart from the capture of run_trade
  logic [7:0] frame_bytes  [0:FRAME_SLOTS-1][0:127];  // bytes of each finished frame
  int         frame_length [0:FRAME_SLOTS-1];         // its length
  int         frame_tlasts [0:FRAME_SLOTS-1];         // cycles with tlast high
  int         frame_last   [0:FRAME_SLOTS-1];         // byte index of the tlast, -1 if none
  int         frames_seen = 0;                        // frames finished

  // The frame being collected
  logic [7:0] monitor_bytes [0:127];
  int         monitor_length = 0;
  int         monitor_tlasts = 0;
  int         monitor_last   = -1;

  // A frame ends at the first cycle without valid
  always @(negedge core_clk) begin
    if (core_rst_n && m_axis_tvalid) begin
      if (monitor_length < 128) begin
        monitor_bytes[monitor_length] = m_axis_tdata;
      end
      if (m_axis_tlast) begin
        monitor_tlasts++;
        monitor_last = monitor_length;
      end
      monitor_length++;
    end else if (monitor_length > 0) begin
      if (frames_seen < FRAME_SLOTS) begin
        frame_bytes[frames_seen]  = monitor_bytes;
        frame_length[frames_seen] = monitor_length;
        frame_tlasts[frames_seen] = monitor_tlasts;
        frame_last[frames_seen]   = monitor_last;
      end
      frames_seen++;
      monitor_length = 0;
      monitor_tlasts = 0;
      monitor_last   = -1;
    end
  end

  // Waits until the monitor has finished this many frames
  task automatic wait_frames(input string label, input int count);
    int waited;
    waited = 0;
    while (frames_seen < count && waited < count * WAIT_LIMIT) begin
      @(negedge core_clk);
      waited++;
    end
    check_int({label, " frames finished"}, int'(frames_seen >= count), 1);
  endtask

  // Moves a frame of the monitor into the capture that verify_packet reads
  task automatic load_frame(input int slot);
    capture     = frame_bytes[slot];
    capture_len = frame_length[slot];
    tlast_count = frame_tlasts[slot];
    tlast_pos   = frame_last[slot];
  endtask

  // Drives one trade and captures the whole packet. Returns the timestamp the DUT sampled at accept.
  task automatic run_trade(input  logic        trade_is_buy,
                           input  logic [15:0] trade_timestamp,
                           input  logic [63:0] symbol,
                           input  logic [31:0] qty,
                           input  logic [31:0] price,
                           output logic [15:0] accept_timestamp);
    trade_t tx_trade;
    tx_trade.timestamp = trade_timestamp;
    tx_trade.ticker    = symbol;
    tx_trade.quantity  = qty;
    tx_trade.price     = price;

    capture_len = 0;
    tlast_count = 0;
    tlast_pos   = -1;

    fork
      // Driver
      begin
        @(negedge core_clk);
        wait (s_axis_trade_tready);
        s_axis_trade_tdata  = tx_trade;
        s_axis_trade_tuser  = trade_is_buy;
        s_axis_trade_tvalid = 1'b1;
        accept_timestamp    = timestamp_now;  // the value the DUT samples at the next posedge
        @(posedge core_clk);
        @(negedge core_clk);
        s_axis_trade_tvalid = 1'b0;
        s_axis_trade_tdata  = '0;
        s_axis_trade_tuser  = 1'b0;
      end

      // Capturer waits for the first byte, then collects until valid drops
      begin
        @(negedge core_clk);
        while (!m_axis_tvalid) begin
          @(negedge core_clk);
        end
        while (m_axis_tvalid) begin
          capture[capture_len] = m_axis_tdata;
          if (m_axis_tlast) begin
            tlast_count++;
            tlast_pos = capture_len;
          end
          capture_len++;
          @(negedge core_clk);
        end
      end
    join

    repeat (3) @(posedge core_clk);  // settle back to idle
  endtask

  // Compares the captured packet with the golden one and checks the structural rules
  task automatic verify_packet(input string label, ref logic [7:0] exp [0:127],
                               input logic [15:0] ident);
    logic [31:0] header_sum;
    $display("\n[%s] byte-exact compare + invariants", label);

    check_int("packet length (bytes)", capture_len, PKT_LEN);

    // Exactly one tlast, on the final byte
    check_int("tlast count", tlast_count, 1);
    check_int("tlast position", tlast_pos, PKT_LEN - 1);

    // Byte-exact compare against the golden packet, the first 8 mismatches are printed
    begin
      int mismatches;
      mismatches = 0;
      for (int i = 0; i < PKT_LEN; i++) begin
        if (capture[i] !== exp[i]) begin
          mismatches++;
          if (mismatches <= 8) begin
            $display("  [FAIL] byte[%0d] got=0x%02h exp=0x%02h", i, capture[i], exp[i]);
          end
        end
      end
      check_int("golden byte mismatches", mismatches, 0);
    end

    // IPv4 header checksum by the receiver rule. The ones-complement sum of the ten header words,
    // checksum field included, must be 0xFFFF.
    header_sum = 0;
    for (int i = 0; i < IP_HDR_LEN; i += 2) begin
      header_sum += 32'({capture[i], capture[i+1]});
    end
    header_sum = (header_sum & 32'hFFFF) + (header_sum >> 16);
    header_sum = (header_sum & 32'hFFFF) + (header_sum >> 16);
    check_hex("IP checksum valid (~sum lo == 0xFF)", 64'(8'(~header_sum[7:0])), 64'h00);
    check_hex("IP checksum valid (~sum hi == 0xFF)", 64'(8'(~header_sum[15:8])), 64'h00);

    // IP total length and UDP length fields hold the expected lengths
    check_int("IP total-length field", int'({capture[2],  capture[3]}),  PKT_LEN);
    check_int("UDP length field",      int'({capture[24], capture[25]}), PKT_LEN - IP_HDR_LEN);

    // IP identification field matches the expected one
    check_int("IP identification field", int'({capture[4], capture[5]}), int'(ident));
  endtask

  logic tready_low_seen;      // tready seen low during the T1 packet, set by the T1 watcher
  logic tready_high_at_idle;  // not used

  // tlast must only come with a valid byte, never while idle
  int tlast_idle_count = 0;
  always @(negedge core_clk) begin
    if (core_rst_n && m_axis_tlast && !m_axis_tvalid) begin
      tlast_idle_count = tlast_idle_count + 1;
    end
  end

  logic [7:0]  exp [0:127];  // the golden packet
  logic [15:0] accept_timestamp;
  logic [15:0] exp_latency;

  // Values T6 forces into the counters. A force keeps reading them, so they are not task variables.
  logic [15:0] forced_ident;
  logic [31:0] forced_ref;

  // Loads both frame counters while the DUT is idle, then sends and compares BURST_TRADES
  task automatic send_from(input string label, input logic [15:0] start_ident,
                           input logic [31:0] start_ref);
    logic [15:0] ident;
    logic [31:0] user_ref;
    logic [15:0] sent_accept;
    logic [15:0] latency;

    $display("\n[%s] identification from 0x%04h, UserRefNum from 0x%08h", label, start_ident,
             start_ref);

    // A released register keeps the forced value
    forced_ident = start_ident;
    forced_ref   = start_ref;
    @(negedge core_clk);
    force dut.ip_ident_q     = forced_ident;
    force dut.user_ref_num_q = forced_ref;
    @(posedge core_clk);
    @(negedge core_clk);
    release dut.ip_ident_q;
    release dut.user_ref_num_q;
    repeat (SETTLE_CYCLES) @(posedge core_clk);

    for (int unsigned number = 0; number < BURST_TRADES; number++) begin
      ident    = start_ident + 16'(number);
      user_ref = start_ref + 32'(number);
      run_trade(1'b1, 16'd9, 64'h4D53_4654_2020_2020, 32'd100, 32'd200, sent_accept);
      latency = sent_accept - 16'd9;
      build_expected(1'b1, 64'h4D53_4654_2020_2020, 32'd100, 32'd200, user_ref, ident, latency,
                     exp);
      verify_packet($sformatf("%s trade %0d", label, number), exp, ident);
    end
  endtask

  initial begin
    s_axis_trade_tdata  = '0;
    s_axis_trade_tuser  = 1'b0;
    s_axis_trade_tvalid = 1'b0;
    fifo_has_room       = 1'b1;  // the FIFO has room throughout T1 and T2
    tready_low_seen     = 1'b0;

    // Reset
    core_rst_n = 1'b0;
    repeat (5) @(posedge core_clk);
    @(negedge core_clk);
    core_rst_n = 1'b1;
    repeat (2) @(posedge core_clk);

    // Idle handshake
    @(negedge core_clk);
    check_int("tready high when idle", int'(s_axis_trade_tready), 1);

    // T1. A buy of 10000 AAPL at 1000000 with timestamp 1, the first packet.
    // UserRefNum is 1, the identification is 0 and the side is 'B'.
    fork
      begin : watch_ready_1
        // Sample tready across the packet
        tready_low_seen = 1'b0;
        repeat (PKT_LEN + 6) begin
          @(negedge core_clk);
          if (!s_axis_trade_tready) begin
            tready_low_seen = 1'b1;
          end
        end
      end
    join_none
    run_trade(1'b1, 16'd1, 64'h4141_504C_2020_2020, 32'h0000_2710, 32'h000F_4240,
              accept_timestamp);
    exp_latency = accept_timestamp - 16'd1;
    build_expected(1'b1, 64'h4141_504C_2020_2020, 32'h0000_2710, 32'h000F_4240,
                   32'd1, 16'd0, exp_latency, exp);
    verify_packet("T1 Enter/BUY AAPL", exp, 16'd0);
    check_hex("T1 side byte = 'B'", 64'(capture[33]), 64'(SIDE_BUY));
    check_int("T1 UserRefNum", int'({capture[29], capture[30], capture[31], capture[32]}), 1);
    check_int("T1 latency field", int'({capture[75], capture[76]}), int'(exp_latency));
    wait fork;
    check_int("tready dropped during TX", int'(tready_low_seen), 1);

    // T2. A sell of 100000 MSFT at 2000000 with timestamp 7, the second packet.
    // UserRefNum is 2, the identification is 1 and the side is 'S'.
    run_trade(1'b0, 16'd7, 64'h4D53_4654_2020_2020, 32'h0001_86A0, 32'h001E_8480,
              accept_timestamp);
    exp_latency = accept_timestamp - 16'd7;
    build_expected(1'b0, 64'h4D53_4654_2020_2020, 32'h0001_86A0, 32'h001E_8480,
                   32'd2, 16'd1, exp_latency, exp);
    verify_packet("T2 Enter/SELL MSFT", exp, 16'd1);
    check_hex("T2 side byte = 'S'", 64'(capture[33]), 64'(SIDE_SELL));
    check_int("T2 UserRefNum increments to 2",
              int'({capture[29], capture[30], capture[31], capture[32]}), 2);
    check_int("T2 latency field", int'({capture[75], capture[76]}), int'(exp_latency));

    // The symbol is big-endian, so it starts with 'M'. ClOrdID starts with a space.
    check_hex("T2 symbol[0] = 'M'", 64'(capture[38]), 64'h4D);
    check_hex("T2 ClOrdID[0] = space", 64'(capture[59]), 64'(OUCH_SPACE));

    // T3. With no room in the TX FIFO the generator must not accept a trade, so tready stays low
    // and no bytes come out. It must start as soon as room appears.
    $display("\n[T3] FIFO start gate: no room -> stall, then accept");
    begin
      trade_t stall_trade;
      int     bytes_while_full;
      logic   ready_while_full;
      logic   started_after_room;
      int     frames_before;

      logic [15:0] stall_accept;  // timestamp the DUT samples at the accept

      stall_trade.timestamp = 16'd0;
      stall_trade.ticker    = 64'h4747_4C45_2020_2020;  // "GGLE"
      stall_trade.quantity  = 32'd500;
      stall_trade.price     = 32'h0003_0D40;

      @(negedge core_clk);
      fifo_has_room       = 1'b0;  // the FIFO cannot hold a frame
      s_axis_trade_tdata  = stall_trade;
      s_axis_trade_tuser  = 1'b1;
      s_axis_trade_tvalid = 1'b1;

      bytes_while_full = 0;
      ready_while_full = 1'b0;
      repeat (20) begin
        @(negedge core_clk);
        if (s_axis_trade_tready) begin
          ready_while_full = 1'b1;
        end
        if (m_axis_tvalid) begin
          bytes_while_full++;
        end
      end
      check_int("no tready while FIFO full",        int'(ready_while_full), 0);
      check_int("no bytes emitted while FIFO full", bytes_while_full,       0);

      // Open room. The pending trade must now be accepted and streamed.
      frames_before = frames_seen;
      fifo_has_room = 1'b1;
      #1;
      check_int("tready once room appears", int'(s_axis_trade_tready), 1);
      stall_accept       = timestamp_now;  // the value the DUT samples at the next posedge
      started_after_room = 1'b0;
      repeat (10) begin
        @(negedge core_clk);
        if (m_axis_tvalid) begin
          started_after_room = 1'b1;
        end
      end
      check_int("frame starts once room appears", int'(started_after_room), 1);

      // Drop valid and let the packet drain back to idle
      s_axis_trade_tvalid = 1'b0;
      s_axis_trade_tdata  = '0;
      s_axis_trade_tuser  = 1'b0;
      repeat (PKT_LEN + 8) @(negedge core_clk);
      check_int("tready restored after frame", int'(s_axis_trade_tready), 1);

      // The latency counts from the accept, not from when the trade first waited
      wait_frames("T3", frames_before + 1);
      load_frame(frames_before);
      exp_latency = stall_accept - stall_trade.timestamp;
      build_expected(1'b1, stall_trade.ticker, stall_trade.quantity, stall_trade.price,
                     32'd3, 16'd2, exp_latency, exp);
      verify_packet("T3 Enter/BUY after the stall", exp, 16'd2);
    end

    // T4. Every field at its largest. The ticker, quantity, price and trade timestamp are all ones,
    // and the free-running timestamp has just wrapped, so the latency wraps too (mod 65536).
    // UserRefNum is 4 and the identification is 3.
    ts_step = 16'd257;
    repeat (300) @(posedge core_clk);
    ts_step = 16'd1;
    run_trade(1'b1, 16'hFFFF, 64'hFFFF_FFFF_FFFF_FFFF, 32'hFFFF_FFFF, 32'hFFFF_FFFF,
              accept_timestamp);
    exp_latency = accept_timestamp - 16'hFFFF;
    build_expected(1'b1, 64'hFFFF_FFFF_FFFF_FFFF, 32'hFFFF_FFFF, 32'hFFFF_FFFF,
                   32'd4, 16'd3, exp_latency, exp);
    verify_packet("T4 Enter/BUY all-ones fields", exp, 16'd3);
    check_int("T4 UserRefNum", int'({capture[29], capture[30], capture[31], capture[32]}), 4);
    check_int("T4 latency field", int'({capture[75], capture[76]}), int'(exp_latency));

    // T5. A real gateway puts the next trade on the bus in the cycle after an accept and holds
    // it. UserRefNum is 5 to 8 and the identification is 4 to 7.
    $display("\n[T5] %0d trades behind each other", QUEUED_TRADES);
    begin
      trade_t      queued        [0:QUEUED_TRADES-1];
      logic        queued_buy    [0:QUEUED_TRADES-1];
      logic [15:0] queued_accept [0:QUEUED_TRADES-1];
      trade_t      spare;  // on the bus after the last accept, never valid
      int          frames_before;
      int          waited;

      for (int unsigned number = 0; number < QUEUED_TRADES; number++) begin
        queued[number].timestamp = 16'h0100 * 16'(number + 1);
        queued[number].ticker    = 64'h4141_504C_2020_2020 + 64'h0101_0101_0000_0000 * 64'(number);
        queued[number].quantity  = 32'h0102_0304 + 32'h1111_1111 * 32'(number);
        queued[number].price     = 32'h0506_0708 + 32'h2121_2121 * 32'(number);
        queued_buy[number]       = !number[0];
      end
      spare.timestamp = 16'h7777;
      spare.ticker    = 64'h5A5A_5A5A_5A5A_5A5A;
      spare.quantity  = 32'hDEAD_BEEF;
      spare.price     = 32'hCAFE_F00D;

      frames_before = frames_seen;
      @(negedge core_clk);
      for (int unsigned number = 0; number < QUEUED_TRADES; number++) begin
        s_axis_trade_tdata  = queued[number];
        s_axis_trade_tuser  = queued_buy[number];
        s_axis_trade_tvalid = 1'b1;
        #1;
        waited = 0;
        while (!s_axis_trade_tready && waited < WAIT_LIMIT) begin
          @(negedge core_clk);
          #1;
          waited++;
        end
        check_int("T5 trade accepted", int'(s_axis_trade_tready), 1);
        queued_accept[number] = timestamp_now;  // the value the DUT samples at the next posedge
        @(posedge core_clk);
        @(negedge core_clk);
      end
      s_axis_trade_tdata  = spare;
      s_axis_trade_tuser  = 1'b1;
      s_axis_trade_tvalid = 1'b0;

      wait_frames("T5", frames_before + QUEUED_TRADES);
      for (int unsigned number = 0; number < QUEUED_TRADES; number++) begin
        load_frame(frames_before + int'(number));
        exp_latency = queued_accept[number] - queued[number].timestamp;
        build_expected(queued_buy[number], queued[number].ticker, queued[number].quantity,
                       queued[number].price, 32'd5 + 32'(number), 16'd4 + 16'(number),
                       exp_latency, exp);
        verify_packet($sformatf("T5 trade %0d", number), exp, 16'd4 + 16'(number));
      end
      repeat (3) @(negedge core_clk);
      check_int("T5 no frame for the trade that was never valid", frames_seen,
                frames_before + QUEUED_TRADES);
      s_axis_trade_tdata = '0;
      s_axis_trade_tuser = 1'b0;
    end

    // T6. Counter values that carry past 12 and 16 bits, and header sums that gain a carry or
    // whose identification wraps to 0
    send_from("T6 low", 16'h0FFF, 32'h0000_0FFF);
    send_from("T6 carry", 16'hB94B, 32'h0000_FFFE);
    send_from("T6 wrap", 16'hFFFE, 32'h00FF_FFFE);

    // tlast was never high without tvalid, in any idle or stalled cycle above
    check_int("no tlast while idle", tlast_idle_count, 0);

    $display("\n==================================================");
    $display("  outbound_tx_generator_tb : %0d checks, %0d failures", checks, errors);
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
    #200000;
    $display("  [FAIL] watchdog timeout");
    $fatal(1, "watchdog timeout");
  end

endmodule
