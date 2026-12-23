//==============================================================================
// commontrader_board_mirror_tb
//
// Tests the board build of commontrader_top, fed the frames the software sends to the board.
//
// It uses no parameter overrides, the same configuration synthesis builds. It replays
// verif/board_mirror/ (frames.hex, lens.hex, gaps.hex, from verif/tools/itch_dump.cpp), decodes
// every OUCH frame at the TX pins into board_mirror_capture.txt, and compares it line by
// line to verif/board_mirror/golden.txt (from verif/tools/ouch_decode.cpp). Regenerate that
// after an intended change with verif/tools/board_mirror.py golden. The plusargs +FRAMES=,
// +LENS=, +GAPS=, +GOLDEN= and +CAPTURE= change the files. +NO_GOLDEN=1 skips the golden file
// and check M7, for a stimulus that has none (see "long run" in verif/tools/board_mirror.py).
//
// It differs from the board in two ways.
//   Pacing. Gaps between frames are capped, then the bench idles while the token bucket is
//   empty or an alpha cooldown runs, until the software's real gap is used up.
//   Reset. The real reset timers run, about 22 ms before the first frame.
// Tests
//   M1  every ITCH message reaches the order book, one per frame. A stimulus that starts after
//       record 0 opens with Cancels for orders it never added, and the parser ignores those.
//   M2  no frame_bad pulses. M3 no back-pressure, no FIFO overflow, no full-queue drop
//   M4  every OUCH frame decodes cleanly, its quantity and latency bound are met, and it carries
//       the side, quantity, symbol, price, UserRefNum and latency of the accepted order
//   M5  OUCH frames equal gateway approvals, no rate-limit drop, no cooldown block after a gap
//   M6  at least one OUCH order. M7 the decoded orders match golden.txt
//   M8  no accepted order is left without a frame. M9 the portfolio matches the accepted orders
//
// Slowest bench of the set, about 34 ms of simulated time.
// See TODO.md, "Symbol identity".
//==============================================================================

`timescale 1ns/1ps

module commontrader_board_mirror_tb
  import ct_pkg::*;
  import ct_tb_pkg::*;
;

  // Sizes of the frame arrays
  localparam int MAX_BYTES  = 1048576;
  localparam int MAX_FRAMES = 8192;

  // ITCH fields in a frame. The Ethernet, IPv4, UDP and MoldUDP64 headers and the message length
  // come first. The order reference sits at the same place in an Add and a Cancel.
  localparam int         ITCH_TYPE_BYTE = 64;   // message type
  localparam int         ITCH_REF_BYTE  = 75;   // first byte of the order reference
  localparam int         ITCH_REF_BYTES = 8;    // length of the order reference
  localparam logic [7:0] ITCH_ADD_ORDER = "A";
  localparam logic [7:0] ITCH_CANCEL    = "X";

  int plusarg_found;  // return of $value$plusargs, which the bench does not need

  // Files, each can be overridden with a plusarg such as +FRAMES=
  string frames_file  = "verif/board_mirror/frames.hex";
  string lens_file    = "verif/board_mirror/lens.hex";
  string gaps_file    = "verif/board_mirror/gaps.hex";
  string golden_file  = "verif/board_mirror/golden.txt";
  string capture_file = "board_mirror_capture.txt";  // in the simulator's working directory

  logic [7:0]  frame_bytes [0:MAX_BYTES-1];   // every frame, back to back
  logic [15:0] frame_lens  [0:MAX_FRAMES-1];  // length of each frame in bytes
  logic [63:0] frame_gaps  [0:MAX_FRAMES-1];  // {software gap, capped gap} in RGMII cycles
  int          frame_count;                   // frames loaded

  // Clocks and reset
  logic sys_clk_p;
  logic sys_clk_n;
  logic sys_rst_n;
  logic rgmii_rx_clk;

  initial sys_clk_p = 1'b0;
  always #2.5 sys_clk_p = ~sys_clk_p;  // 200 MHz board oscillator
  assign sys_clk_n = ~sys_clk_p;

  initial rgmii_rx_clk = 1'b0;
  always #4 rgmii_rx_clk = ~rgmii_rx_clk;  // 125 MHz from the PHY

  // Design under test, with no parameter overrides
  logic [3:0] rgmii_rxd;
  logic       rgmii_rx_ctl;
  logic       rgmii_tx_clk;
  logic [3:0] rgmii_txd;
  logic       rgmii_tx_ctl;
  logic       hw_kill_switch_n;
  logic       eth_phy_rst_n;
  logic       led_heartbeat_n;
  logic       led_kill_n;
  logic       led_drop_n;
  logic       led_overflow_n;

  commontrader_top dut (
    .sys_clk_p        (sys_clk_p),
    .sys_clk_n        (sys_clk_n),
    .sys_rst_n        (sys_rst_n),
    .rgmii_rx_clk     (rgmii_rx_clk),
    .rgmii_rxd        (rgmii_rxd),
    .rgmii_rx_ctl     (rgmii_rx_ctl),
    .rgmii_tx_clk     (rgmii_tx_clk),
    .rgmii_txd        (rgmii_txd),
    .rgmii_tx_ctl     (rgmii_tx_ctl),
    .hw_kill_switch_n (hw_kill_switch_n),
    .eth_phy_rst_n    (eth_phy_rst_n),
    .led_heartbeat_n  (led_heartbeat_n),
    .led_kill_n       (led_kill_n),
    .led_drop_n       (led_drop_n),
    .led_overflow_n   (led_overflow_n),
    .led_rx_bad       ()
  );

  // Event counters, not flags
  int book_msg_count      = 0;  // ITCH messages accepted by the order book
  int frame_bad_count     = 0;  // parser frame_bad pulses, one per bad frame
  int rx_fifo_stall_count = 0;  // RX FIFO write cycles refused
  int alpha_order_count   = 0;  // alpha engine order strobes
  int approved_count      = 0;  // orders the TX generator took
  int rate_drop_count     = 0;  // gateway drops for an empty token bucket

  always @(posedge dut.core_clk) begin
    if (dut.core_rst_n) begin
      if (dut.upd_tvalid && dut.upd_tready) begin
        book_msg_count++;
      end
      if (dut.frame_bad) begin
        frame_bad_count++;
      end
      if (dut.order_tvalid) begin
        alpha_order_count++;
      end
      if (dut.tx_tvalid && dut.trade_tready) begin
        approved_count++;
      end
      if (dut.u_risk.tvalid[3] && dut.u_risk.rate_limit_violation[3]) begin
        rate_drop_count++;
      end
    end
  end

  always @(negedge rgmii_rx_clk) begin
    if (dut.phy_rst_n && dut.mac_tvalid && !dut.rx_fifo_wr_ready) begin
      rx_fifo_stall_count++;
    end
  end

  // Cooldown watch. sw_time_cyc is the time the board would have reached, the sum of the
  // software gaps of the frames sent so far in RGMII cycles. The main loop sets it before each frame.
  int     last_sent   = -1;              // index of the last ITCH frame sent
  longint sw_time_cyc = 0;
  longint order_time_cyc [NUM_ASSETS];   // sw_time_cyc at each asset's last order
  int     order_seen     [NUM_ASSETS];   // the asset has had an order
  int     cooldown_blocked_count  = 0;   // signals blocked only by the cooldown
  int     cooldown_long_gap_count = 0;   // of those, after a software gap longer than the cooldown
  longint cooldown_stretch_cyc;          // idle cycles spent waiting for a cooldown
  int     cooldown_asset;                // asset of the signal in stage S2
  logic   issue_base;                    // the order would issue if the cooldown allowed it
  logic   blocked;                       // blocked only by the cooldown
  logic   issued;                        // the order issues
  real    gap_ns;                        // software gap since the asset's last order

  // True while any asset's cooldown counter is still running
  function automatic bit cooldown_running();
    for (int idx = 0; idx < NUM_ASSETS; idx++) begin
      if (dut.u_alpha.cooldown_count[idx] != 0 || !dut.u_alpha.cooldown_ok[idx]) begin
        return 1'b1;
      end
    end
    return 1'b0;
  endfunction

  // Same decision as issue in the alpha engine's S3. blocked is the same with s2_cooldown_ok at 0.
  always @(posedge dut.core_clk) begin
    if (dut.core_rst_n && dut.u_alpha.s2_valid) begin
      cooldown_asset = int'(dut.u_alpha.s2_asset);
      if (dut.u_alpha.s2_do_buy) begin
        issue_base = dut.u_alpha.s2_ask_has_qty && dut.u_alpha.s2_has_cash;
      end else begin
        issue_base = dut.u_alpha.s2_do_sell && dut.u_alpha.s2_bid_has_qty;
      end
      issued  = issue_base &&  dut.u_alpha.s2_cooldown_ok;
      blocked = issue_base && !dut.u_alpha.s2_cooldown_ok;
      if (issued) begin
        order_time_cyc[cooldown_asset] = sw_time_cyc;
        order_seen[cooldown_asset]     = 1;
      end
      if (blocked) begin
        cooldown_blocked_count++;
        gap_ns = real'(sw_time_cyc - order_time_cyc[cooldown_asset]) * 8.0;
        if (order_seen[cooldown_asset] != 0 &&
            gap_ns > real'(dut.u_alpha.RATE_LIMIT + 4) * CORE_PERIOD_NS) begin
          cooldown_long_gap_count++;
          $display("  [info] cooldown blocked asset %0d after frame %0d, SW gap since its last order %0.1f us",
                   cooldown_asset, last_sent, gap_ns / 1000.0);
        end else begin
          $display("  [info] cooldown blocked asset %0d after frame %0d, SW gap since its last order %0.1f us (board blocks too)",
                   cooldown_asset, last_sent, gap_ns / 1000.0);
        end
      end
    end
  end

  // Egress capture. The monitor collects each OUCH frame from the TX pins.
  rgmii_tx_monitor u_txmon (
    .clk    (rgmii_tx_clk),
    .txd    (rgmii_txd),
    .tx_ctl (rgmii_tx_ctl)
  );

  int tx_start_in[$];  // last ITCH frame sent when each OUCH frame started on the pins

  always @(posedge rgmii_tx_ctl) begin
    tx_start_in.push_back(last_sent);
  end

  string       golden[$];            // lines of the golden file
  string       got_lines[$];         // lines decoded from the pins
  int          capture_fd;           // capture file
  int          orders_out    = 0;    // OUCH frames seen at the pins
  int          frame_defects = 0;    // OUCH frames with a defect

  // The gateway holds an order until its frame is judged good. So the latency counted from the
  // parser stamp includes the rest of the frame. The bound is LAT_MAX plus the longest frame's wire time.
  int lat_max_held = LAT_MAX;  // set in the main process

  // Per-order bound from the order's own frame
  lat_tracker lat = new();

  // Each accepted order, compared with its frame at the pins
  order_scoreboard orders = new(longint'(INITIAL_CASH));

  always @(negedge dut.core_clk) begin
    if (dut.core_rst_n) begin
      lat.clk(dut.tx_tvalid, dut.trade_tready, $realtime);
      if (dut.tx_tvalid && dut.trade_tready) begin
        orders.accept(trade_t'(dut.tx_tdata), dut.tx_tuser, dut.timestamp_now);
      end
    end
  end

  // One decoded order in the format of golden.txt (verif/tools/ouch_decode.cpp)
  function automatic string order_line(int in_idx, ouch_enter_t order);
    string sym;
    sym = "";
    for (int idx = 7; idx >= 0; idx--) begin
      if (order.symbol[idx*8 +: 8] != 8'h20 && order.symbol[idx*8 +: 8] != 8'h00) begin
        sym = {sym, string'(order.symbol[idx*8 +: 8])};
      end
    end
    return $sformatf("in=%0d O ref=%0d side=%c qty=%0d sym=%s px=%0d.%04d",
                     in_idx, order.userref, order.side, order.qty, sym,
                     order.price / 10000, order.price % 10000);
  endfunction

  // Takes every captured OUCH frame, writes it to the capture file and checks it
  task automatic drain_egress();
    egress_frame captured_frame;
    ouch_enter_t order;
    string       errs[$];
    string       hex;
    string       lat_msg;
    string       order_msg;
    int          in_idx;
    while (u_txmon.frames.size() > 0) begin
      captured_frame = u_txmon.frames.pop_front();
      in_idx         = (tx_start_in.size() > 0) ? tx_start_in.pop_front() : -1;
      orders_out++;

      hex = "";
      foreach (captured_frame.b[idx]) begin
        hex = {hex, $sformatf("%02x", captured_frame.b[idx])};
      end
      $fdisplay(capture_fd, "%0d %s", in_idx, hex);

      checks += check_egress_frame(captured_frame, dut.DST_MAC, order, errs);
      if (errs.size() == 0) begin
        checks++;
        if (order.qty > LOT_SIZE) begin
          errs.push_back($sformatf("quantity %0d above LOT_SIZE %0d", order.qty, LOT_SIZE));
        end
        checks++;
        order_msg = orders.check(order);
        if (order_msg != "") begin
          errs.push_back(order_msg);
        end
        checks++;
        if (int'(order.latency) < LAT_MIN || int'(order.latency) > lat_max_held) begin
          errs.push_back($sformatf("latency %0d ticks outside [%0d, %0d]",
                                   order.latency, LAT_MIN, lat_max_held));
        end
        checks++;
        lat_msg = lat.check(int'(order.latency));
        if (lat_msg != "") begin
          errs.push_back(lat_msg);
        end
      end else begin
        lat.skip();
        orders.skip();
      end
      if (errs.size() != 0) begin
        errors++;
        frame_defects++;
        foreach (errs[idx]) begin
          $display("  [FAIL] OUCH frame %0d: %s", orders_out, errs[idx]);
        end
      end
      got_lines.push_back(order_line(in_idx, order));
      $display("  [OUCH #%0d] %s latency=%0d", orders_out, got_lines[$], order.latency);
    end
  endtask

  // RGMII ingress driver, with the same timing as commontrader_replay_tb
  task automatic send_byte(input logic [7:0] data);
    @(negedge rgmii_rx_clk);
    #2;
    rgmii_rxd    = data[3:0];
    rgmii_rx_ctl = 1'b1;
    @(posedge rgmii_rx_clk);
    #2;
    rgmii_rxd    = data[7:4];
    rgmii_rx_ctl = 1'b1;
  endtask

  // Sends one frame with its preamble and SFD, and tells lat when it started and ended
  task automatic send_frame(input int offset, input int len);
    realtime first_time;
    first_time = $realtime;
    for (int idx = 0; idx < 7; idx++) begin
      send_byte(8'h55);
    end
    send_byte(8'hD5);
    for (int idx = 0; idx < len; idx++) begin
      send_byte(frame_bytes[offset + idx]);
    end
    @(negedge rgmii_rx_clk);
    #2;
    rgmii_rx_ctl = 1'b0;
    rgmii_rxd    = 4'h0;
    lat.frame(first_time, $realtime);
  endtask

  // Reads the golden file, skipping empty lines and comments
  task automatic load_golden();
    int    fd;
    string line;
    fd = $fopen(golden_file, "r");
    if (fd == 0) begin
      $display("  [warn] %s not found", golden_file);
      return;
    end
    while (!$feof(fd)) begin
      line = "";
      void'($fgets(line, fd));
      while (line.len() > 0 && (line[line.len()-1] == "\n" || line[line.len()-1] == "\r")) begin
        line = line.substr(0, line.len() - 2);
      end
      if (line.len() == 0 || line[0] == "#") begin
        continue;
      end
      golden.push_back(line);
    end
    $fclose(fd);
  endtask

  // Counts the Cancels for orders the stimulus never added. The parser ignores them, so they do
  // not reach the book. Only a stimulus that starts after record 0 has any.
  function automatic int count_unknown_cancels();
    bit          added [longint unsigned];  // order references added so far
    logic [63:0] order_ref;
    int          offset;
    int          unknown;
    offset  = 0;
    unknown = 0;
    for (int unsigned frame = 0; frame < frame_count; frame++) begin
      order_ref = '0;
      for (int unsigned idx = 0; idx < ITCH_REF_BYTES; idx++) begin
        order_ref = {order_ref[55:0], frame_bytes[offset + ITCH_REF_BYTE + idx]};
      end
      if (frame_bytes[offset + ITCH_TYPE_BYTE] == ITCH_ADD_ORDER) begin
        added[order_ref] = 1'b1;
      end else if (frame_bytes[offset + ITCH_TYPE_BYTE] == ITCH_CANCEL && !added.exists(order_ref)) begin
        unknown++;
      end
      offset += int'(frame_lens[frame]);
    end
    return unknown;
  endfunction

  // Main. Loads the files, replays every frame, then runs the checks M1 to M9.
  initial begin
    int     offset;
    int     gap;
    longint sw_gap;
    longint waited;
    longint stretch_cyc;
    int     golden_bad_count;
    int     no_golden;
    int     unknown_cancels;
    string  portfolio_msg;
    cooldown_stretch_cyc = 0;
    no_golden = 0;

    plusarg_found = $value$plusargs("FRAMES=%s",  frames_file);
    plusarg_found = $value$plusargs("LENS=%s",    lens_file);
    plusarg_found = $value$plusargs("GAPS=%s",    gaps_file);
    plusarg_found = $value$plusargs("GOLDEN=%s",  golden_file);
    plusarg_found = $value$plusargs("CAPTURE=%s", capture_file);
    plusarg_found = $value$plusargs("NO_GOLDEN=%d", no_golden);

    for (int idx = 0; idx < MAX_FRAMES; idx++) begin
      frame_lens[idx] = 16'd0;
    end
    $readmemh(frames_file, frame_bytes);
    $readmemh(lens_file,   frame_lens);
    $readmemh(gaps_file,   frame_gaps);
    frame_count = 0;
    for (int idx = 0; idx < MAX_FRAMES; idx++) begin
      if (frame_lens[idx] != 16'd0) begin
        frame_count++;
      end else begin
        break;
      end
    end
    if (no_golden == 0) begin
      load_golden();
    end
    unknown_cancels = count_unknown_cancels();

    $display("\n==============================================================");
    $display(" CommonTrader board mirror (default parameters)");
    $display("   frames = %0d, source = %s", frame_count, frames_file);
    if (no_golden == 0) begin
      $display("   golden = %0d orders, %s", golden.size(), golden_file);
    end
    if (unknown_cancels > 0) begin
      $display("   %0d Cancels for orders added before this stimulus, the book never sees them", unknown_cancels);
    end
    $display("==============================================================");

    // Bound the latency by the wire time of the longest frame, 8 ns per byte with preamble and FCS
    begin
      int max_len;
      max_len = 0;
      for (int idx = 0; idx < frame_count; idx++) begin
        if (int'(frame_lens[idx]) > max_len) begin
          max_len = int'(frame_lens[idx]);
        end
      end
      lat_max_held = LAT_MAX + int'(real'(max_len + 24) * 8.0 / CORE_PERIOD_NS) + 1;
    end

    if (frame_count == 0) begin
      $display("  [FAIL] no frames loaded -- run verif/tools/board_mirror.py");
      $display("  commontrader_board_mirror_tb : 1 checks, 1 failures");
      $display("  RESULT: 1 FAILURE(S)");
      $finish;
    end

    capture_fd = $fopen(capture_file, "w");
    if (capture_fd == 0) begin
      $display("  [warn] cannot write %s", capture_file);
    end
    $fdisplay(capture_fd, "# board_mirror capture: <last ITCH frame index> <frame bytes from preamble to FCS>");
    $fdisplay(capture_fd, "# frames %s", frames_file);  // board_mirror.py checks this name

    sys_rst_n        = 1'b0;
    rgmii_rxd        = 4'h0;
    rgmii_rx_ctl     = 1'b0;
    hw_kill_switch_n = 1'b1;

    #6_000_000;  // reset key held 6 ms, longer than the 5 ms debounce
    sys_rst_n = 1'b1;
    wait (dut.core_rst_n && dut.phy_rst_n);
    @(posedge dut.core_clk);
    $display("  reset released at %0.3f ms", $realtime / 1e6);

    // Replay. Idle the capped gap, stretch it while the token bucket or a cooldown holds
    // the design back, then send the frame and check what came out.
    offset      = 0;
    stretch_cyc = 0;
    for (int f = 0; f < frame_count; f++) begin
      // The gap goes through a variable because repeat (int'(frame_gaps[...])) crashes xelab 2025.2
      gap    = int'(frame_gaps[f][31:0]);
      sw_gap = longint'(frame_gaps[f][63:32]);
      repeat (gap) @(posedge rgmii_rx_clk);

      // If the software gap was longer, keep idling while the token bucket is empty or a
      // cooldown runs. One token is enough, since a frame gives at most one order.
      waited = 64'(gap);
      while (waited < sw_gap && (dut.u_risk.token_bucket == 0 || cooldown_running())) begin
        if (cooldown_running()) begin
          cooldown_stretch_cyc++;
        end
        @(posedge rgmii_rx_clk);
        waited++;
      end
      stretch_cyc += waited - 64'(gap);
      sw_time_cyc += sw_gap;
      send_frame(offset, int'(frame_lens[f]));
      offset += int'(frame_lens[f]);
      last_sent = f;
      drain_egress();
    end

    repeat (2000) @(posedge rgmii_rx_clk);  // let the last order leave
    drain_egress();
    $fclose(capture_fd);

    $display("\n  sent %0d frames, %0d bytes; stream ended at %0.3f ms", frame_count, offset,
             $realtime / 1e6);
    $display("  gaps stretched for token-bucket refill and cooldown: %0.3f ms in total", real'(stretch_cyc) * 8.0e-6);
    $display("  extra idle while an asset cooldown was running: %0.3f ms", real'(cooldown_stretch_cyc) * 8.0e-6);
    $display("  funnel: alpha orders %0d -> gateway approved %0d (rate-limit drops %0d) -> OUCH frames %0d",
             alpha_order_count, approved_count, rate_drop_count, orders_out);
    $display("  cooldown: %0d signals blocked, %0d of them after a SW gap longer than the cooldown",
             cooldown_blocked_count, cooldown_long_gap_count);
    $display("  %s", lat.report());
    $display("  capture written to %s\n", capture_file);

    // M1 to M5. The counters of the whole run, each against its expected value
    check_int("M1 ITCH messages accepted by the book",   book_msg_count,             frame_count - unknown_cancels);
    check_int("M2 frame_bad pulses",                     frame_bad_count,            0);
    check_int("M3 RX CDC FIFO back-pressure cycles",     rx_fifo_stall_count,        0);
    check_int("M3 TX CDC FIFO overflow",                 int'(dut.tx_fifo_overflow), 0);
    check_int("M3 orders dropped, gateway queue full",   int'(dut.order_drop_count), 0);
    check_int("M4 OUCH frames with a defect",            frame_defects,              0);
    check_int("M5 OUCH frames vs gateway approvals",     orders_out,                 approved_count);
    check_int("M5 gateway rate-limit drops",             rate_drop_count,            0);
    check_int("M5 cooldown blocks after a long SW gap",  cooldown_long_gap_count,    0);

    // M6. At least one OUCH order
    checks++;
    if (orders_out == 0) begin
      errors++;
      $display("  [FAIL] M6 no OUCH orders");
    end else begin
      $display("  [ ok ] %-46s %0d", "M6 OUCH orders produced", orders_out);
    end

    // M7. The decoded orders match golden.txt, line for line
    if (no_golden != 0) begin
      $display("  [info] +NO_GOLDEN=1, golden comparison (M7) skipped");
    end else begin
      golden_bad_count = 0;
      for (int idx = 0; idx < got_lines.size() || idx < golden.size(); idx++) begin
        string golden_line, got_line;
        golden_line = (idx < golden.size())    ? golden[idx]    : "<none>";
        got_line    = (idx < got_lines.size()) ? got_lines[idx] : "<none>";
        if (golden_line != got_line) begin
          if (golden_bad_count < 10) begin
            $display("  [FAIL] M7 order %0d: got \"%s\", golden \"%s\"", idx + 1, got_line, golden_line);
          end
          golden_bad_count++;
        end
      end
      check_int("M7 order count vs golden",                got_lines.size(),           golden.size());
      check_int("M7 orders that differ from golden",       golden_bad_count,           0);
      if (golden_bad_count != 0) begin
        $display("  (intended change? regenerate with verif/tools/board_mirror.py golden)");
      end
    end

    // M8 and M9. Every accepted order left as a frame, and the portfolio agrees with them
    check_int("M8 accepted orders without a frame",      orders.waiting(),           0);
    portfolio_msg = orders.portfolio_error(dut.portfolio);
    check("M9 portfolio matches the accepted orders", portfolio_msg == "", portfolio_msg);

    $display("\n==============================================================");
    $display("  commontrader_board_mirror_tb : %0d checks, %0d failures", checks, errors);
    if (errors == 0) begin
      $display("  RESULT: ALL TESTS PASSED");
    end else begin
      $display("  RESULT: %0d FAILURE(S)", errors);
    end
    $display("==============================================================\n");
    $finish;
  end

  // Watchdog. 500 ms, plus 0.6 ms for every frame beyond 1000 so a long stimulus has time.
  // A long run needs about 0.45 ms per frame, because the bench waits for the token bucket.
  initial begin
    longint limit_ns;
    #1;  // frame_count is known after the files load at time 0
    limit_ns = 500_000_000;
    if (frame_count > 1000) begin
      limit_ns += (longint'(frame_count) - 1000) * 600_000;
    end
    // verilator lint_off ZERODLY  // the limit grows with the frame count, known only at run time
    #(limit_ns);
    // verilator lint_on ZERODLY
    $display("  [FAIL] watchdog timeout");
    $display("  commontrader_board_mirror_tb : %0d checks, %0d failures", checks, errors + 1);
    $display("  RESULT: TIMEOUT");
    $finish;
  end

endmodule
