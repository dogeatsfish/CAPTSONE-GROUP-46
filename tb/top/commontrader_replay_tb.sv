//==============================================================================
// commontrader_replay_tb  -  real market data replayed through the whole chip
//
// Streams recorded TAQ-derived market data into the RGMII pins as wire-format
// ITCH/MoldUDP64/UDP/IPv4 Ethernet frames, and checks the hardware order book
// against a software reference model after every frame.
//
// The frames and the reference top-of-book are produced by sim/csv_to_itch.py
// from sw/data_pipeline/data/synthetic_mbo_stream.csv. That script owns every
// HW/SW mapping decision (symbol assignment, A -> ITCH Add, X -> ITCH Cancel,
// price scaling); they are documented in rtl/README.md (Wire format).
//
// WHAT THIS COVERS THAT THE OTHER BENCHES DO NOT
//   The directed integration bench proves one hand-built packet produces one
//   correct OUCH order. The CRV bench proves the book's sorted-array logic under
//   randomised pressure. Neither uses real data. This bench replays an actual
//   recorded feed -- hundreds of interleaved adds and deletes across five books,
//   with the natural price distribution and the erroneous ticks that real TAQ
//   data contains -- and cross-checks against an independent model.
//
// WHAT IT DELIBERATELY DOES NOT COVER
//   The software feed keeps at most ONE live order per side (its L1-to-MBO
//   converter cancels before it adds), so it can only ever populate level 0.
//   Book depth is the CRV bench's job. See interface doc item 4.
//
// Checks:
//   R1  every frame is accepted -- no RX FIFO back-pressure, no parser stall
//   R2  top of book matches the reference model after every frame, all assets
//   R3  no TX FIFO overflow across the whole replay
//   R4  the timestamp counter's wrap flag agrees with elapsed time
//   R5  the replay produced at least one OUCH order
//   R6  every OUCH frame at the RGMII TX pins decodes cleanly: Ethernet, IPv4
//       (including the header checksum), UDP, OUCH Enter Order fields and FCS
//       (ct_tb_pkg::check_egress_frame), quantity 1..LOT_SIZE, UserRefNum
//       strictly increasing, latency telemetry inside [LAT_MIN, LAT_MAX plus
//       the longest frame's wire time] (orders wait for the frame verdict),
//       and each order's latency inside its own frame's bound
//       (ct_tb_pkg::lat_tracker)
//==============================================================================

`timescale 1ns/1ps

module commontrader_replay_tb
  import ct_pkg::*;
  import ct_tb_pkg::*;
;

  //--------------------------------------------------------------------------
  // Stimulus files (override with +FRAMES=... etc.)
  //--------------------------------------------------------------------------
  localparam int MAX_BYTES  = 8388608;
  localparam int MAX_FRAMES = 16384;

  string f_frames = "sim/build/replay/replay_frames.hex";
  string f_lens   = "sim/build/replay/replay_lens.hex";
  string f_tob    = "sim/build/replay/replay_tob.hex";

  logic [7:0]   fr_bytes [0:MAX_BYTES-1];
  logic [15:0]  fr_lens  [0:MAX_FRAMES-1];
  logic [127:0] exp_tob  [0:MAX_FRAMES*NUM_ASSETS-1];

  int n_frames;
  
  real last_valid_mid [NUM_ASSETS];

  //--------------------------------------------------------------------------
  // Clocks / reset
  //--------------------------------------------------------------------------
  logic sys_clk_p;
  logic sys_clk_n;
  logic sys_rst_n;
  logic rgmii_rx_clk;

  initial sys_clk_p = 1'b0;
  always #2.5 sys_clk_p = ~sys_clk_p;       // 200 MHz differential clock
  assign sys_clk_n = ~sys_clk_p;

  initial rgmii_rx_clk = 1'b0;
  always #4 rgmii_rx_clk = ~rgmii_rx_clk;      // 125 MHz

  //--------------------------------------------------------------------------
  // DUT
  //--------------------------------------------------------------------------
  logic [3:0]  rgmii_rxd;
  logic        rgmii_rx_ctl;
  logic        rgmii_tx_clk;
  logic [3:0]  rgmii_txd;
  logic        rgmii_tx_ctl;
  logic        hw_kill_switch_n;   // active-low (board key idles high)
  logic [15:0] order_drop_count;
  logic        tx_fifo_overflow;
  logic        ts_wrapped;

  logic       eth_phy_rst_n;
  logic       led_heartbeat_n;
  logic       led_kill_n;
  logic       led_drop_n;
  logic       led_overflow_n;

  commontrader_top #(
    .ENGINE_THRESHOLD(10),
    .ENGINE_SKEW_SHIFT(0),
    .ENGINE_RATE_LIMIT(1000),
    .RISK_RATE_TOKENS(1000),
    .RISK_RATE_PERIOD(25_000),
    .TOP_INITIAL_CASH(64'd100_000_000_000),
    .SIM_FAST_TIMERS(1'b1)     // us-scale reset timers; clk_rst_gen_tb covers the real ones
  ) dut (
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
    .led_overflow_n   (led_overflow_n)
  );

  assign order_drop_count = dut.order_drop_count;
  assign tx_fifo_overflow = dut.tx_fifo_overflow;
  assign ts_wrapped       = dut.ts_wrapped;

  //--------------------------------------------------------------------------
  // Scoreboard
  //--------------------------------------------------------------------------
  int unsigned checks = 0;
  int unsigned errors = 0;
  int unsigned tob_mismatch_frames = 0;
  int unsigned orders_out = 0;

  task automatic check_int(input string name, input int got, input int exp);
    checks++;
    if (got !== exp) begin
      errors++;
      $display("  [FAIL] %-46s got %0d, expected %0d", name, got, exp);
    end else begin
      $display("  [ ok ] %-46s %0d", name, got);
    end
  endtask

  //--------------------------------------------------------------------------
  // Flow-control monitors. Counters, not sticky flags -- a `logic` flag written
  // by a monitor and read by the test process can optimise to a stale copy and
  // pass vacuously.
  //--------------------------------------------------------------------------
  int rx_fifo_stall_n;
  int book_stall_n;

  initial begin
    rx_fifo_stall_n = 0;
    book_stall_n    = 0;
  end

  always @(negedge rgmii_rx_clk)
    if (sys_rst_n && dut.mac_tvalid && !dut.rx_fifo_wr_ready) rx_fifo_stall_n++;

  always @(negedge dut.core_clk)
    if (dut.core_rst_n && dut.upd_tvalid && !dut.upd_tready) book_stall_n++;

  //--------------------------------------------------------------------------
  // Egress: capture every frame at the RGMII TX pins and decode it (R5, R6).
  //--------------------------------------------------------------------------
  rgmii_tx_monitor u_txmon (
    .clk    (rgmii_rx_clk),
    .txd    (rgmii_txd),
    .tx_ctl (rgmii_tx_ctl)
  );

  int unsigned frame_defects = 0;
  int unsigned last_userref  = 0;

  // The Risk Gateway holds an order until its frame is judged good, and the
  // telemetry latency counts from the parser's stamp, so it now includes the
  // rest of the frame. Upper bound = the usual LAT_MAX plus the wire time of the
  // longest frame (8 ns per byte, plus preamble and FCS). Set in main.
  int lat_max_held = LAT_MAX;

  // Per-order bound from the order's own frame (ct_tb_pkg::lat_tracker).
  lat_tracker lat = new();

  always @(negedge dut.core_clk)
    if (dut.core_rst_n) lat.clk(dut.tx_tvalid, dut.trade_tready, $realtime);

  // Drain the monitor and check each frame. Called from the test process only.
  task automatic check_egress();
    egress_frame fr;
    ouch_enter_t o;
    string       errs[$];
    string       sym;
    string       lat_msg;
    while (u_txmon.frames.size() > 0) begin
      fr = u_txmon.frames.pop_front();
      orders_out++;
      checks += check_egress_frame(fr, dut.DST_MAC, o, errs);
      if (errs.size() == 0) begin
        checks++;
        if (o.qty > LOT_SIZE)
          errs.push_back($sformatf("quantity %0d above LOT_SIZE %0d", o.qty, LOT_SIZE));
        checks++;
        if (o.userref <= last_userref)
          errs.push_back($sformatf("UserRefNum %0d did not advance past %0d",
                                   o.userref, last_userref));
        last_userref = o.userref;
        checks++;
        if (o.latency < LAT_MIN || o.latency > lat_max_held)
          errs.push_back($sformatf("latency %0d ticks outside [%0d, %0d]",
                                   o.latency, LAT_MIN, lat_max_held));
        checks++;
        lat_msg = lat.check(int'(o.latency));
        if (lat_msg != "") errs.push_back(lat_msg);
      end
      if (errs.size() != 0) begin
        errors++;
        frame_defects++;
        foreach (errs[i]) $display("  [FAIL] OUCH frame %0d: %s", orders_out, errs[i]);
      end
      sym = "";
      for (int i = 7; i >= 0; i--)
        if (o.symbol[i*8 +: 8] != 8'h20 && o.symbol[i*8 +: 8] != 8'h00)
          sym = {sym, string'(o.symbol[i*8 +: 8])};
      $display("  [OUCH #%0d] ENTER ref=%0d side=%c qty=%0d symbol=%s price=%.4f latency=%0d",
               orders_out, o.userref, o.side, o.qty, sym,
               real'(o.price) / 10000.0, o.latency);
    end
  endtask

  //--------------------------------------------------------------------------
  // RGMII ingress driver. Nibbles change mid-phase, never on the clock edge --
  // driving on the edge races the DUT's capture flops and the two simulators
  // resolve that race differently.
  //--------------------------------------------------------------------------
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

  // One pre-built frame straight from the hex file, preamble prepended here.
  task automatic send_frame(input int offset, input int len);
    realtime t_first;
    t_first = $realtime;
    for (int i = 0; i < 7; i++) send_byte(8'h55);
    send_byte(8'hD5);
    for (int i = 0; i < len; i++) send_byte(fr_bytes[offset + i]);
    @(negedge rgmii_rx_clk);
    #2;
    rgmii_rx_ctl = 1'b0;
    rgmii_rxd    = 4'h0;
    lat.frame(t_first, $realtime);
    repeat (12) @(posedge rgmii_rx_clk);        // inter-frame gap
  endtask

  //--------------------------------------------------------------------------
  // Compare every asset's top of book against the reference for this frame.
  //--------------------------------------------------------------------------
  task automatic check_tob(input int frame_idx);
    logic [127:0] e;
    bit           bad;
    bad = 1'b0;
    for (int a = 0; a < NUM_ASSETS; a++) begin
      e = exp_tob[frame_idx * NUM_ASSETS + a];
      
      if (dut.tob_bid_price[a] != 0 && dut.tob_ask_price[a] != 0) begin
        last_valid_mid[a] = (real'(dut.tob_bid_price[a]) + real'(dut.tob_ask_price[a])) / 20000.0;
      end
      if (dut.tob_bid_price[a] !== e[127:96] ||
          dut.tob_bid_qty  [a] !== e[95:64]  ||
          dut.tob_ask_price[a] !== e[63:32]  ||
          dut.tob_ask_qty  [a] !== e[31:0]) begin
        if (!bad) begin
          errors++;
          bad = 1'b1;
        end
        $display("  [FAIL] frame %0d asset %0d ToB: got {%0d,%0d / %0d,%0d} expected {%0d,%0d / %0d,%0d}",
                 frame_idx, a,
                 dut.tob_bid_price[a], dut.tob_bid_qty[a],
                 dut.tob_ask_price[a], dut.tob_ask_qty[a],
                 e[127:96], e[95:64], e[63:32], e[31:0]);
      end
    end
    checks++;
    if (bad) tob_mismatch_frames++;
  endtask

  //--------------------------------------------------------------------------
  // Main
  //--------------------------------------------------------------------------
  initial begin
    int offset;
    int exp_wrap;
    realtime start_time;

    void'($value$plusargs("FRAMES=%s", f_frames));
    void'($value$plusargs("LENS=%s",   f_lens));
    void'($value$plusargs("TOB=%s",    f_tob));

    for (int i = 0; i < MAX_FRAMES; i++) fr_lens[i] = 16'd0;

    $readmemh(f_frames, fr_bytes);
    $readmemh(f_lens,   fr_lens);
    $readmemh(f_tob,    exp_tob);

    n_frames = 0;
    for (int i = 0; i < MAX_FRAMES; i++)
      if (fr_lens[i] != 16'd0) n_frames++;
      else break;

    $display("\n==============================================================");
    $display(" CommonTrader market-data replay");
    $display("   frames = %0d, source = %s", n_frames, f_frames);
    $display("==============================================================");

    begin
      int max_len;
      max_len = 0;
      for (int i = 0; i < n_frames; i++)
        if (int'(fr_lens[i]) > max_len) max_len = int'(fr_lens[i]);
      lat_max_held = LAT_MAX + int'(real'(max_len + 24) * 8.0 / CORE_PERIOD_NS) + 1;
      $display("   latency window = [%0d, %0d] ticks (longest frame %0d bytes)",
               LAT_MIN, lat_max_held, max_len);
    end

    if (n_frames == 0) begin
      $display("  [FAIL] no frames loaded -- run sim/csv_to_itch.py first");
      $display("  commontrader_replay_tb : 1 checks, 1 failures");
      $display("  RESULT: 1 FAILURE(S)");
      $finish;
    end

    sys_rst_n      = 1'b0;
    rgmii_rxd      = 4'h0;
    rgmii_rx_ctl   = 1'b0;
    hw_kill_switch_n = 1'b1;   // active-low: idle high = kill NOT asserted

    #10_000;                   // reset key held 10 us (> 5 us SIM_FAST_TIMERS debounce)
    sys_rst_n = 1'b1;
    // phy_rst_n (RX/TX MAC side) is released after core_rst_n; wait for both.
    wait(dut.core_rst_n && dut.phy_rst_n);
    @(posedge dut.core_clk);
    start_time = $realtime;

    offset = 0;
    for (int f = 0; f < n_frames; f++) begin
      send_frame(offset, int'(fr_lens[f]));
      offset += int'(fr_lens[f]);

      // Let the last message of the frame finish resolving and committing:
      // parser resolve/emit is 6-7 cycles and a book update at most 8, both in
      // the 225 MHz domain, so 40 RGMII cycles (320 ns) is comfortably clear.
      repeat (40) @(posedge rgmii_rx_clk);
      check_tob(f);
      check_egress();
    end

    repeat (400) @(posedge rgmii_rx_clk);       // drain any in-flight order
    check_egress();

    $display("\n  replayed %0d frames, %0d bytes", n_frames, offset);
    $display("  outbound OUCH orders generated: %0d", orders_out);
    $display("  %s", lat.report());

    $display("\n==============================================================");
    $display("  Portfolio State Summary");
    $display("==============================================================");
    $display("  Available Cash : $%.2f", real'(dut.u_portfolio.m_portfolio_state.available_cash) / 10000.0);
    $display("  ------------------------------------------------------------");
    $display("  Asset | Position | Total Value | Realized PnL | Unrealized PnL | Avg Entry | Cur Mid");
    $display("  --------------------------------------------------------------------------------------");
    for (int i=0; i<NUM_ASSETS; i++) begin
      automatic string sym = "";
      automatic real avg_entry = real'(dut.u_portfolio.m_portfolio_state.assets[i].avg_entry_price) / 10000.0;
      automatic real current_mid = last_valid_mid[i];
      automatic real unrealized_pnl = 0.0;
      
      if (dut.u_portfolio.m_portfolio_state.assets[i].net_position > 0)
        unrealized_pnl = (current_mid - avg_entry) * real'(dut.u_portfolio.m_portfolio_state.assets[i].net_position);
      else if (dut.u_portfolio.m_portfolio_state.assets[i].net_position < 0)
        unrealized_pnl = (avg_entry - current_mid) * real'(-dut.u_portfolio.m_portfolio_state.assets[i].net_position);

      case (i)
        0: sym = "AAPL";
        1: sym = "MSFT";
        2: sym = "AMZN";
        3: sym = "GOOG";
        4: sym = "TSLA";
      endcase
      $display("  %-5s | %8d | %11.2f | %12.2f | %14.2f | %9.4f | %7.4f",
               sym,
               dut.u_portfolio.m_portfolio_state.assets[i].net_position,
               real'(dut.u_portfolio.m_portfolio_state.assets[i].total_position_value) / 10000.0,
               real'(dut.u_portfolio.m_portfolio_state.assets[i].realized_pnl) / 10000.0,
               unrealized_pnl,
               avg_entry,
               current_mid);
    end
    $display("==============================================================\n");

    check_int("R1 RX CDC FIFO never back-pressured", rx_fifo_stall_n,        0);
    check_int("R1 Order Book never stalled parser",  book_stall_n,           0);
    check_int("R2 frames with a ToB mismatch",       tob_mismatch_frames,    0);
    check_int("R3 TX CDC FIFO never overflowed",     int'(tx_fifo_overflow), 0);
    // The 16-bit counter spans 65536 ticks x CORE_PERIOD_NS = ~291 us. A replay
    // longer than that MUST wrap -- that is the counter working, not a fault.
    // What would actually invalidate FS-12 telemetry is a single measurement
    // exceeding the range, which cannot happen while end-to-end latency is a
    // few dozen ticks. So assert the flag agrees with elapsed time rather than
    // asserting it never sets, which would just be wrong on long runs. Within
    // 1 us of the wrap point the reset-release alignment decides it, so the
    // check is skipped there instead of being flaky.
    begin
      realtime elapsed, wrap_ns;
      elapsed = $realtime - start_time;
      wrap_ns = 65536.0 * CORE_PERIOD_NS;
      $display("  elapsed %0.1f us, counter range %0.1f us", elapsed / 1000.0, wrap_ns / 1000.0);
      if (elapsed > wrap_ns - 1000.0 && elapsed < wrap_ns + 1000.0) begin
        $display("  [skip] R4: elapsed time is within 1 us of the wrap point");
      end else begin
        exp_wrap = (elapsed > wrap_ns) ? 1 : 0;
        check_int("R4 timestamp wrap flag matches elapsed time",
                  int'(ts_wrapped), exp_wrap);
      end
    end

    checks++;
    if (orders_out == 0) begin
      errors++;
      $display("  [FAIL] R5 replay produced no OUCH orders");
    end else begin
      $display("  [ ok ] %-46s %0d", "R5 OUCH orders produced", orders_out);
    end
    check_int("R6 OUCH frames with a defect",        frame_defects,          0);

    $display("\n==============================================================");
    $display("  commontrader_replay_tb : %0d checks, %0d failures", checks, errors);
    if (errors == 0) $display("  RESULT: ALL TESTS PASSED");
    else             $display("  RESULT: %0d FAILURE(S)", errors);
    $display("==============================================================\n");
    $finish;
  end

  initial begin
    #500_000_000;
    $display("  [FAIL] watchdog timeout");
    $display("  commontrader_replay_tb : %0d checks, %0d failures", checks, errors + 1);
    $display("  RESULT: TIMEOUT");
    $finish;
  end

endmodule
