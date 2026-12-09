//==============================================================================
// clk_rst_gen_tb  -  reset sequencing, reset key and link-flap recovery
//
// The PHY model stops rgmii_rx_clk while eth_phy_rst_n is low and restarts it
// 20 us after release (auto-negotiation). link_up lets a test stop the clock
// on its own to model a link flap. The behavioural MMCM in clk_rst_gen drops
// lock when its input clock stops and relocks after RST is released.
//
// Every edge of the signals below is time-stamped by a monitor, and each test
// checks the order and spacing of those edges:
//   P   power-up: debounce 5 ms -> PHY reset 10 ms -> RX clock -> 1 ms stable
//       -> MMCM released -> lock -> core_rst_n -> phy_rst_n
//   T1  reset key held 6 ms: everything resets once, then the same bring-up
//   T2a short bounces only: no reset
//   T2b key held 4 ms (< 5 ms debounce): no reset
//   T2c bounces then a 6 ms hold: exactly one reset, then bring-up
//   T3  link flap (RX clock stops 100 us): both domain resets assert within
//       1 us, PHY is not reset, bring-up again 1 ms after the clock returns
//   T4  lock loss with the clock still running: same recovery
//   T5  lock never returns: MMCM reset re-run every CLK_STABLE + LOCK_TIMEOUT
//       (2 ms), core stays in reset, recovers once lock is possible again
//==============================================================================
`timescale 1ns/1ps
module clk_rst_gen_tb;
  // Board-domain delays at 200 MHz (must match clk_rst_gen's localparams)
  localparam realtime DEBOUNCE_NS = 5_000_000.0;
  localparam realtime PHY_RST_NS  = 10_000_000.0;
  localparam realtime STABLE_NS   = 1_000_000.0;
  localparam realtime TIMEOUT_NS  = 1_000_000.0;
  localparam realtime PHY_ANEG_NS = 20_000.0;     // PHY model: clock starts 20 us after reset
  localparam realtime STEP_NS     = 1_000.0;      // slack for "promptly" / synchroniser delays
  // 200 MHz board clock (5 ns period)
  logic board_clk;
  initial board_clk = 1'b0;
  always #2.5 board_clk = ~board_clk;
  // 125 MHz PHY clock (8 ns period), runs only while the PHY model says so
  logic rgmii_rx_clk;
  logic phy_clock_en;
  logic link_up;
  initial rgmii_rx_clk = 1'b0;
  always #4 if (phy_clock_en && link_up) rgmii_rx_clk = ~rgmii_rx_clk;
  logic sys_rst_n;
  logic core_clk;
  logic core_rst_n;
  logic phy_rst_n;
  logic eth_phy_rst_n;
  clk_rst_gen dut (
    .board_clk     (board_clk),
    .sys_rst_n     (sys_rst_n),
    .rgmii_rx_clk  (rgmii_rx_clk),
    .core_clk      (core_clk),
    .core_rst_n    (core_rst_n),
    .phy_rst_n     (phy_rst_n),
    .eth_phy_rst_n (eth_phy_rst_n)
  );
  //--------------------------------------------------------------------------
  // Check bookkeeping
  //--------------------------------------------------------------------------
  int checks = 0;
  int errors = 0;
  task automatic check(input string name, input bit ok, input string detail = "");
    checks++;
    if (ok) $display("  [ ok ] %s %s", name, detail);
    else begin
      errors++;
      $display("  [FAIL] %s %s", name, detail);
    end
  endtask
  function automatic string us(input realtime t);
    return $sformatf("%0.3f us", t / 1000.0);
  endfunction
  //--------------------------------------------------------------------------
  // PHY model: clock stops in reset, restarts after auto-negotiation
  //--------------------------------------------------------------------------
  realtime t_clk_start = 0;   // last time the RX clock (re)started
  always @(eth_phy_rst_n) begin
    if (eth_phy_rst_n !== 1'b1) begin
      phy_clock_en <= 1'b0;
    end else begin
      #(PHY_ANEG_NS);
      if (eth_phy_rst_n === 1'b1) begin
        phy_clock_en = 1'b1;
        if (link_up) t_clk_start = $realtime;
      end
    end
  end
  //--------------------------------------------------------------------------
  // Edge monitors
  //--------------------------------------------------------------------------
  realtime t_deb_rise, t_deb_fall, t_eth_rise, t_eth_fall;
  realtime t_mrst_rise, t_mrst_rise_prev, t_mrst_fall;
  realtime t_lock_rise, t_core_rise, t_core_fall, t_phy_rise, t_phy_fall;
  int n_eth_fall = 0, n_mrst_rise = 0, n_core_rise = 0, n_core_fall = 0;
  int n_phy_rise = 0, n_phy_fall = 0;
  always @(posedge dut.rst_debounced_n) t_deb_rise = $realtime;
  always @(negedge dut.rst_debounced_n) t_deb_fall = $realtime;
  always @(posedge eth_phy_rst_n)       t_eth_rise = $realtime;
  always @(negedge eth_phy_rst_n)       begin t_eth_fall = $realtime; n_eth_fall++; end
  always @(posedge dut.mmcm_rst_q)      begin t_mrst_rise_prev = t_mrst_rise;
                                              t_mrst_rise = $realtime; n_mrst_rise++; end
  always @(negedge dut.mmcm_rst_q)      t_mrst_fall = $realtime;
  always @(posedge dut.mmcm_locked)     t_lock_rise = $realtime;
  always @(posedge core_rst_n)          begin t_core_rise = $realtime; n_core_rise++; end
  always @(negedge core_rst_n)          begin t_core_fall = $realtime; n_core_fall++; end
  always @(posedge phy_rst_n)           begin t_phy_rise = $realtime; n_phy_rise++; end
  always @(negedge phy_rst_n)           begin t_phy_fall = $realtime; n_phy_fall++; end
  // The PHY-side reset request may only be released while the core domain is
  // already out of reset (otherwise a frame could reach the RX CDC FIFO while
  // its read side is still in reset). Checked on every release, whole run.
  int n_phy_req_rise = 0, n_phy_req_early = 0;
  always @(posedge dut.phy_rst_req_n) begin
    n_phy_req_rise++;
    if (core_rst_n !== 1'b1) n_phy_req_early++;
  end
  // Each reset output must be released on an edge of its own clock, never
  // asynchronously. Count the releases that land off the clock edge.
  realtime t_core_clk_edge = -1.0, t_rx_clk_edge = -1.0;
  int n_rel_off_edge = 0, n_rel_seen = 0;
  always @(posedge core_clk)    t_core_clk_edge = $realtime;
  always @(posedge rgmii_rx_clk) t_rx_clk_edge  = $realtime;
  always @(posedge core_rst_n) begin
    n_rel_seen++;
    if ($realtime != t_core_clk_edge) n_rel_off_edge++;
  end
  always @(posedge phy_rst_n) begin
    n_rel_seen++;
    if ($realtime != t_rx_clk_edge) n_rel_off_edge++;
  end

  // Bring-up after the RX clock (re)started at t_clk_start:
  //   MMCM released CLK_STABLE later, then lock, core_rst_n, phy_rst_n in order.
  task automatic check_bringup(input string label, input realtime t_ref);
    realtime d;
    d = t_mrst_fall - t_ref;
    check({label, " MMCM held in reset for CLK_STABLE after the RX clock ran"},
          d >= STABLE_NS && d < STABLE_NS + STEP_NS, $sformatf("(%s)", us(d)));
    d = t_lock_rise - t_mrst_fall;
    check({label, " lock after MMCM release"}, d > 0 && d < STEP_NS, $sformatf("(%s)", us(d)));
    d = t_core_rise - t_lock_rise;
    check({label, " core_rst_n released after lock"}, d > 0 && d < STEP_NS, $sformatf("(%s)", us(d)));
    d = t_phy_rise - t_core_rise;
    check({label, " phy_rst_n released after core_rst_n"}, d > 0 && d < STEP_NS, $sformatf("(%s)", us(d)));
    check({label, " all outputs released"},
          core_rst_n === 1'b1 && phy_rst_n === 1'b1 && eth_phy_rst_n === 1'b1);
  endtask
  // Wait for the domain resets to come back up after a fault.
  task automatic wait_up();
    wait (core_rst_n === 1'b1 && phy_rst_n === 1'b1);
    #(STEP_NS);
  endtask
  //--------------------------------------------------------------------------
  // Stimulus
  //--------------------------------------------------------------------------
  int      n0_eth, n0_core, n0_phy, n0_mrst, n0_core_r, relock0;
  realtime t_press, t_release, t_stop, d;
  initial begin
    $display("\n==============================================================");
    $display(" clk_rst_gen_tb : reset sequencing and link-flap recovery");
    $display("==============================================================");
    sys_rst_n    = 1'b1;
    phy_clock_en = 1'b0;   // PHY is in reset at power-up: no clock
    link_up      = 1'b1;
    //------------------------------------------------------------------------
    $display("\n[P] Power-up");
    //------------------------------------------------------------------------
    check("P outputs held in reset at start", core_rst_n !== 1'b1 && phy_rst_n !== 1'b1);
    wait_up();
    check("P debounce released after 5 ms",
          t_deb_rise >= DEBOUNCE_NS && t_deb_rise < DEBOUNCE_NS + STEP_NS, $sformatf("(%s)", us(t_deb_rise)));
    d = t_eth_rise - t_deb_rise;
    check("P eth_phy_rst_n held for 10 ms", d >= PHY_RST_NS && d < PHY_RST_NS + STEP_NS, $sformatf("(%s)", us(d)));
    check_bringup("P", t_clk_start);
    check("P one release each for core_rst_n and phy_rst_n", n_core_rise == 1 && n_phy_rise == 1,
          $sformatf("(core %0d, phy %0d)", n_core_rise, n_phy_rise));
    check("P relock_count is 0", dut.relock_count == 0, $sformatf("(%0d)", dut.relock_count));
    #(100_000);
    //------------------------------------------------------------------------
    $display("\n[T1] Reset key held for 6 ms");
    //------------------------------------------------------------------------
    n0_eth = n_eth_fall;
    t_press = $realtime;
    sys_rst_n = 1'b0;
    #(6_000_000);
    t_release = $realtime;
    sys_rst_n = 1'b1;
    d = t_eth_fall - t_press;
    check("T1 eth_phy_rst_n asserted 5 ms after the press",
          n_eth_fall == n0_eth + 1 && d >= DEBOUNCE_NS && d < DEBOUNCE_NS + STEP_NS, $sformatf("(%s)", us(d)));
    d = t_core_fall - t_eth_fall;
    check("T1 core_rst_n asserted with eth_phy_rst_n", d >= 0 && d < 100.0, $sformatf("(%0.1f ns)", d));
    d = t_phy_fall - t_eth_fall;
    check("T1 phy_rst_n asserted with eth_phy_rst_n", d >= 0 && d < 100.0, $sformatf("(%0.1f ns)", d));
    wait_up();
    d = t_eth_rise - t_release;
    check("T1 eth_phy_rst_n released 5 + 10 ms after the key",
          d >= DEBOUNCE_NS + PHY_RST_NS && d < DEBOUNCE_NS + PHY_RST_NS + STEP_NS, $sformatf("(%s)", us(d)));
    check_bringup("T1", t_clk_start);
    #(100_000);
    //------------------------------------------------------------------------
    $display("\n[T2a] Short bounces only: no reset");
    //------------------------------------------------------------------------
    n0_eth = n_eth_fall; n0_core = n_core_fall;
    sys_rst_n = 1'b0; #10;  sys_rst_n = 1'b1; #50;
    sys_rst_n = 1'b0; #20;  sys_rst_n = 1'b1; #30;
    sys_rst_n = 1'b0; #5;   sys_rst_n = 1'b1; #10;
    sys_rst_n = 1'b0; #100; sys_rst_n = 1'b1;
    #(6_000_000);
    check("T2a no PHY reset from bounces", n_eth_fall == n0_eth);
    check("T2a no core reset from bounces", n_core_fall == n0_core && core_rst_n === 1'b1);
    //------------------------------------------------------------------------
    $display("\n[T2b] Key held 4 ms (below the 5 ms debounce): no reset");
    //------------------------------------------------------------------------
    sys_rst_n = 1'b0;
    #(4_000_000);
    sys_rst_n = 1'b1;
    #(6_000_000);
    check("T2b no PHY reset from a 4 ms press", n_eth_fall == n0_eth);
    check("T2b no core reset from a 4 ms press", n_core_fall == n0_core && core_rst_n === 1'b1);
    //------------------------------------------------------------------------
    $display("\n[T2c] Bounces, then a 6 ms hold: one reset");
    //------------------------------------------------------------------------
    sys_rst_n = 1'b0; #10;  sys_rst_n = 1'b1; #50;
    sys_rst_n = 1'b0; #20;  sys_rst_n = 1'b1; #30;
    sys_rst_n = 1'b0; #100; sys_rst_n = 1'b1; #100;
    t_press = $realtime;
    sys_rst_n = 1'b0;
    #(6_000_000);
    sys_rst_n = 1'b1;
    wait_up();
    d = t_eth_fall - t_press;
    check("T2c exactly one PHY reset, 5 ms after the final press",
          n_eth_fall == n0_eth + 1 && d >= DEBOUNCE_NS && d < DEBOUNCE_NS + STEP_NS, $sformatf("(%s)", us(d)));
    check_bringup("T2c", t_clk_start);
    #(100_000);
    //------------------------------------------------------------------------
    $display("\n[T3] Link flap: RX clock stops for 100 us");
    //------------------------------------------------------------------------
    n0_eth = n_eth_fall; relock0 = dut.relock_count;
    @(negedge rgmii_rx_clk);
    t_stop = $realtime;
    link_up = 1'b0;
    #(100_000);
    d = t_core_fall - t_stop;
    check("T3 core_rst_n asserted within 1 us of the clock stopping", d >= 0 && d < STEP_NS, $sformatf("(%0.1f ns)", d));
    d = t_phy_fall - t_stop;
    check("T3 phy_rst_n asserted within 1 us of the clock stopping", d >= 0 && d < STEP_NS, $sformatf("(%0.1f ns)", d));
    d = t_mrst_rise - t_stop;
    check("T3 MMCM reset re-asserted", d >= 0 && d < STEP_NS, $sformatf("(%0.1f ns)", d));
    check("T3 domain resets held while the clock is stopped", core_rst_n === 1'b0 && phy_rst_n === 1'b0);
    check("T3 PHY not hardware-reset by a flap", n_eth_fall == n0_eth && eth_phy_rst_n === 1'b1);
    t_clk_start = $realtime;
    link_up = 1'b1;
    wait_up();
    check_bringup("T3", t_clk_start);
    check("T3 relock_count incremented once", dut.relock_count == relock0 + 1,
          $sformatf("(%0d -> %0d)", relock0, dut.relock_count));
    #(100_000);
    //------------------------------------------------------------------------
    $display("\n[T4] Lock lost while the RX clock keeps running");
    //------------------------------------------------------------------------
    relock0 = dut.relock_count;
    t_stop = $realtime;
    force dut.mmcm_locked = 1'b0;
    #(200);
    release dut.mmcm_locked;
    d = t_core_fall - t_stop;
    check("T4 core_rst_n asserted on lock loss", d >= 0 && d < 100.0, $sformatf("(%0.1f ns)", d));
    d = t_mrst_rise - t_stop;
    check("T4 MMCM reset re-asserted on lock loss", d >= 0 && d < 100.0, $sformatf("(%0.1f ns)", d));
    wait_up();
    // The clock never stopped, so the CLK_STABLE count starts when the
    // sequencer re-enters its wait state (the MMCM reset rising edge).
    check_bringup("T4", t_mrst_rise);
    check("T4 relock_count incremented once", dut.relock_count == relock0 + 1,
          $sformatf("(%0d -> %0d)", relock0, dut.relock_count));
    #(100_000);
    //------------------------------------------------------------------------
    $display("\n[T5] Lock never returns: MMCM reset re-run on timeout");
    //------------------------------------------------------------------------
    relock0 = dut.relock_count; n0_mrst = n_mrst_rise; n0_core_r = n_core_rise;
    force dut.mmcm_locked = 1'b0;
    wait (n_mrst_rise == n0_mrst + 3);     // the fault, then two lock timeouts
    d = t_mrst_rise - t_mrst_rise_prev;
    check("T5 MMCM reset re-run every CLK_STABLE + LOCK_TIMEOUT",
          d >= STABLE_NS + TIMEOUT_NS && d < STABLE_NS + TIMEOUT_NS + STEP_NS, $sformatf("(%s)", us(d)));
    check("T5 relock_count counts each attempt", dut.relock_count == relock0 + 3,
          $sformatf("(%0d -> %0d)", relock0, dut.relock_count));
    check("T5 core_rst_n never released without lock",
          n_core_rise == n0_core_r && core_rst_n === 1'b0 && phy_rst_n === 1'b0);
    release dut.mmcm_locked;
    wait_up();
    check_bringup("T5", t_mrst_rise);
    check("ALL phy_rst_n request only released after core_rst_n (every bring-up)",
          n_phy_req_rise == 6 && n_phy_req_early == 0,   // P, T1, T2c, T3, T4, T5
          $sformatf("(%0d releases, %0d early)", n_phy_req_rise, n_phy_req_early));
    check("Every reset release is on its own clock edge",
          n_rel_seen == 12 && n_rel_off_edge == 0,   // core and phy, six bring-ups
          $sformatf("(%0d releases, %0d off the edge)", n_rel_seen, n_rel_off_edge));
    //------------------------------------------------------------------------
    $display("\n==============================================================");
    $display("  clk_rst_gen_tb : %0d checks, %0d failures", checks, errors);
    if (errors == 0) $display("  RESULT: ALL TESTS PASSED");
    else             $display("  RESULT: %0d FAILURE(S)", errors);
    $display("==============================================================\n");
    $finish;
  end
  // Watchdog: a hung wait() counts as a failure. A full pass takes ~85 ms.
  initial begin
    #(150_000_000);
    $display("  [FAIL] Watchdog timeout (a reset never released)");
    $display("  clk_rst_gen_tb : %0d checks, %0d failures", checks + 1, errors + 1);
    $finish;
  end
endmodule
