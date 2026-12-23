//==============================================================================
// clk_rst_gen_tb
//
// Tests the reset sequencing, the reset key, the recovery from a link flap, the trading hold and
// the kill key of clk_rst_gen.
//
// A PHY model stops rgmii_rx_clk while eth_phy_rst_n is low and restarts it PHY_ANEG_NS after
// the release. link_up lets a test stop the clock on its own to model a link flap.
// The behavioural MMCM in clk_rst_gen loses lock when its input clock stops and relocks
// after its reset is released. core_used comes from a bench flop in reset with the core, which
// use_core sets. core_ready comes from a bench counter in reset with the core, and goes high
// about READY_NS after the core reset is released.
//
// Monitors time-stamp every edge of the reset signals. Each test checks the order and
// the spacing of those edges against the delays of clk_rst_gen.
//
// Tests
//   P    power-up, debounce, PHY reset, RX clock, MMCM release, lock, core_rst_n, phy_rst_n,
//        with the kill key held
//   T1   reset key held 6 ms, everything resets once and comes back up
//   T2a  short bounces of the key cause no reset
//   T2b  key held 4 ms, below the debounce time, causes no reset
//   T2c  bounces then a 6 ms hold cause exactly one reset
//   T3   link flap, the RX clock stops 100 us, both domain resets assert, the PHY is not reset
//   T4   lock lost while the RX clock keeps running, same recovery
//   T5   lock never returns, the MMCM reset is re-run on every timeout, then recovery
//   T6a  RX clock stops while waiting for lock, the watchdog restarts before the lock timeout
//   T6b  RX clock stops with lock still high, the clock watchdog alone resets both domains
//   T7   the RX clock stops with the core in use, trading_hold is set and stays
//   T8   a later lock loss with the core unused leaves trading_hold set
//   T9   the reset key clears trading_hold, then a lock loss with the core in use sets it
//   T10  with the RX clock stopped a 6 ms kill key press sets trading_hold, a 4 ms one does not
//   T11  the kill key wins over the reset key pressed with it, trading_hold never drops
//   T12  the reset key clears a hold that the kill key set
//   ALL  the PHY reset request waits for core_rst_n and core_ready, and each release is on its
//        own clock edge
//
// Clock is a 200 MHz board_clk and a 125 MHz rgmii_rx_clk. A full pass takes about 171 ms
// of simulated time and a watchdog stops the run at 280 ms.
// See TODO.md, "Speed up the chip".
//==============================================================================

`timescale 1ns/1ps

module clk_rst_gen_tb;
  import ct_tb_pkg::*;

  // Delays of clk_rst_gen at its default parameters, in ns. They must match the RTL.
  localparam realtime DEBOUNCE_NS = 5_000_000.0;   // reset key debounce
  localparam realtime PHY_RST_NS  = 10_000_000.0;  // PHY reset hold
  localparam realtime STABLE_NS   = 1_000_000.0;   // RX clock stable time before the MMCM is released
  localparam realtime TIMEOUT_NS  = 1_000_000.0;   // wait for lock before the MMCM reset is re-run

  localparam realtime PHY_ANEG_NS = 20_000.0;  // PHY model, from the PHY reset release to the clock start
  localparam realtime STEP_NS     = 1_000.0;   // slack for synchroniser delays

  // Core model, core_ready rises READY_CYCLES core_clk edges after the core reset release
  localparam int      READY_CYCLES = 101;
  localparam realtime READY_NS     = 440.0;  // just under READY_CYCLES in ns

  // 200 MHz board clock
  logic board_clk;

  initial begin
    board_clk = 1'b0;
  end

  always #2.5 board_clk = ~board_clk;

  // 125 MHz PHY clock, runs only while the PHY model and link_up allow it
  logic rgmii_rx_clk;
  logic phy_clock_en;  // set by the PHY model
  logic link_up;       // set by a test to stop the clock

  initial begin
    rgmii_rx_clk = 1'b0;
  end

  always #4 begin
    if (phy_clock_en && link_up) begin
      rgmii_rx_clk = ~rgmii_rx_clk;
    end
  end

  // Device under test
  logic sys_rst_n;
  logic hw_kill_switch_n;
  logic core_clk;
  logic core_rst_n;
  logic phy_rst_n;
  logic eth_phy_rst_n;
  logic core_used;
  logic core_ready;
  logic trading_hold;

  clk_rst_gen dut (
    .board_clk        (board_clk),
    .sys_rst_n        (sys_rst_n),
    .hw_kill_switch_n (hw_kill_switch_n),
    .rgmii_rx_clk     (rgmii_rx_clk),
    .core_used        (core_used),
    .core_ready       (core_ready),
    .core_clk         (core_clk),
    .core_rst_n       (core_rst_n),
    .phy_rst_n        (phy_rst_n),
    .eth_phy_rst_n    (eth_phy_rst_n),
    .trading_hold     (trading_hold)
  );

  // Model of the core. core_used is a flop in reset with the core, set while use_core is 1.
  bit use_core = 1'b0;  // set by a test

  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      core_used <= 1'b0;
    end else if (use_core) begin
      core_used <= 1'b1;
    end
  end

  // core_ready rises READY_CYCLES edges after the core reset release
  int ready_count;  // edges seen since the release

  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      ready_count <= 0;
      core_ready  <= 1'b0;
    end else if (ready_count < READY_CYCLES - 1) begin
      ready_count <= ready_count + 1;
    end else begin
      core_ready <= 1'b1;
    end
  end

  // A time in us for a check detail
  function automatic string us(input realtime t);
    return $sformatf("%0.3f us", t / 1000.0);
  endfunction

  // PHY model. The clock stops in reset and restarts after auto-negotiation.
  realtime t_clk_start = 0;  // last time the RX clock (re)started

  always @(eth_phy_rst_n) begin
    if (eth_phy_rst_n !== 1'b1) begin
      phy_clock_en <= 1'b0;
    end else begin
      #(PHY_ANEG_NS);
      if (eth_phy_rst_n === 1'b1) begin
        phy_clock_en = 1'b1;
        if (link_up) begin
          t_clk_start = $realtime;
        end
      end
    end
  end

  // Time of the last edge of each signal, and how many edges were seen
  realtime t_deb_rise;
  realtime t_deb_fall;
  realtime t_eth_rise;
  realtime t_eth_fall;
  realtime t_mrst_rise;
  realtime t_mrst_rise_prev;  // the MMCM reset rise before the last one
  realtime t_mrst_fall;
  realtime t_lock_rise;
  realtime t_core_rise;
  realtime t_core_fall;
  realtime t_phy_rise;
  realtime t_phy_fall;
  realtime t_hold_rise;
  int      n_hold_fall  = 0;
  int      n_eth_fall   = 0;
  int      n_mrst_rise  = 0;
  int      n_core_rise  = 0;
  int      n_core_fall  = 0;
  int      n_phy_rise   = 0;
  int      n_phy_fall   = 0;

  always @(posedge dut.rst_debounced_n) begin
    t_deb_rise = $realtime;
  end

  always @(negedge dut.rst_debounced_n) begin
    t_deb_fall = $realtime;
  end

  always @(posedge eth_phy_rst_n) begin
    t_eth_rise = $realtime;
  end

  always @(negedge eth_phy_rst_n) begin
    t_eth_fall = $realtime;
    n_eth_fall++;
  end

  always @(posedge dut.mmcm_rst_q) begin
    t_mrst_rise_prev = t_mrst_rise;
    t_mrst_rise      = $realtime;
    n_mrst_rise++;
  end

  always @(negedge dut.mmcm_rst_q) begin
    t_mrst_fall = $realtime;
  end

  always @(posedge dut.mmcm_locked) begin
    t_lock_rise = $realtime;
  end

  always @(posedge core_rst_n) begin
    t_core_rise = $realtime;
    n_core_rise++;
  end

  always @(negedge core_rst_n) begin
    t_core_fall = $realtime;
    n_core_fall++;
  end

  always @(posedge phy_rst_n) begin
    t_phy_rise = $realtime;
    n_phy_rise++;
  end

  always @(negedge phy_rst_n) begin
    t_phy_fall = $realtime;
    n_phy_fall++;
  end

  always @(posedge trading_hold) begin
    t_hold_rise = $realtime;
  end

  always @(negedge trading_hold) begin
    n_hold_fall++;
  end

  // The PHY-side reset request may only be released once the core is out of reset and ready.
  // Otherwise a frame could reach the RX CDC FIFO while the core cannot take it.
  int n_phy_req_rise  = 0;  // releases seen
  int n_phy_req_early = 0;  // releases while core_rst_n or core_ready was low

  always @(posedge dut.phy_rst_req_n) begin
    n_phy_req_rise++;
    if (core_rst_n !== 1'b1 || core_ready !== 1'b1) begin
      n_phy_req_early++;
    end
  end

  // Each reset output must be released on an edge of its own clock, never asynchronously
  realtime t_core_clk_edge = -1.0;  // last core_clk rising edge
  realtime t_rx_clk_edge   = -1.0;  // last rgmii_rx_clk rising edge
  int      n_rel_off_edge  = 0;     // releases that landed off the clock edge
  int      n_rel_seen      = 0;     // releases seen

  always @(posedge core_clk) begin
    t_core_clk_edge = $realtime;
  end

  always @(posedge rgmii_rx_clk) begin
    t_rx_clk_edge = $realtime;
  end

  always @(posedge core_rst_n) begin
    n_rel_seen++;
    if ($realtime != t_core_clk_edge) begin
      n_rel_off_edge++;
    end
  end

  always @(posedge phy_rst_n) begin
    n_rel_seen++;
    if ($realtime != t_rx_clk_edge) begin
      n_rel_off_edge++;
    end
  end

  // Checks a bring-up that starts at t_ref, when the RX clock starts or the MMCM reset rises.
  // The MMCM is released CLK_STABLE later, then lock, core_rst_n and phy_rst_n follow in order.
  task automatic check_bringup(input string label, input realtime t_ref);
    realtime delta;

    delta = t_mrst_fall - t_ref;
    check({label, " MMCM held in reset for CLK_STABLE after the RX clock ran"},
          delta >= STABLE_NS && delta < STABLE_NS + STEP_NS, $sformatf("(%s)", us(delta)));
    delta = t_lock_rise - t_mrst_fall;
    check({label, " lock after MMCM release"},
          delta > 0 && delta < STEP_NS, $sformatf("(%s)", us(delta)));
    delta = t_core_rise - t_lock_rise;
    check({label, " core_rst_n released after lock"},
          delta > 0 && delta < STEP_NS, $sformatf("(%s)", us(delta)));
    delta = t_phy_rise - t_core_rise;
    check({label, " phy_rst_n released after core_ready"},
          delta >= READY_NS && delta < READY_NS + STEP_NS, $sformatf("(%s)", us(delta)));
    check({label, " all outputs released"},
          core_rst_n === 1'b1 && phy_rst_n === 1'b1 && eth_phy_rst_n === 1'b1);
  endtask

  // Sequencer state as an int, xsim does not wake a wait on the enum cast of a hierarchical signal
  int seq_i = 0;
  always @(dut.seq) seq_i = int'(dut.seq);

  // Wait for the domain resets to come back up after a fault
  task automatic wait_up();
    wait (core_rst_n === 1'b1 && phy_rst_n === 1'b1);
    #(STEP_NS);
  endtask

  // Test sequence. A test saves counts and times in these to check against.
  int      n0_eth_fall;
  int      n0_core_fall;
  int      n0_phy;
  int      n0_mrst_rise;
  int      n0_core_rise;
  int      n0_relock;
  int      n0_hold_fall;
  realtime t_press;
  realtime t_release;
  realtime t_stop;
  realtime delta;  // a measured time difference

  initial begin
    $display("\n==============================================================");
    $display(" clk_rst_gen_tb : reset sequencing and link-flap recovery");
    $display("==============================================================");
    sys_rst_n        = 1'b1;
    hw_kill_switch_n = 1'b0;  // held from power-up until T1
    phy_clock_en     = 1'b0;  // the PHY is in reset at power-up, so no clock
    link_up          = 1'b1;

    // P. Power-up releases the resets in order, each after its delay
    $display("\n[P] Power-up");
    check("P outputs held in reset at start", core_rst_n !== 1'b1 && phy_rst_n !== 1'b1);
    wait_up();
    check("P debounce released after 5 ms",
          t_deb_rise >= DEBOUNCE_NS && t_deb_rise < DEBOUNCE_NS + STEP_NS,
          $sformatf("(%s)", us(t_deb_rise)));
    delta = t_eth_rise - t_deb_rise;
    check("P eth_phy_rst_n held for 10 ms",
          delta >= PHY_RST_NS && delta < PHY_RST_NS + STEP_NS, $sformatf("(%s)", us(delta)));
    check_bringup("P", t_clk_start);
    check("P one release each for core_rst_n and phy_rst_n", n_core_rise == 1 && n_phy_rise == 1,
          $sformatf("(core %0d, phy %0d)", n_core_rise, n_phy_rise));
    check("P relock_count is 0", dut.relock_count == 0, $sformatf("(%0d)", dut.relock_count));
    check("P a kill key held at power-up sets trading_hold before the core starts",
          trading_hold === 1'b1 && t_hold_rise < t_core_rise, $sformatf("(%s)", us(t_hold_rise)));
    #(100_000);

    // T1. A 6 ms press of the reset key resets everything once, then the bring-up repeats
    $display("\n[T1] Reset key held for 6 ms");
    n0_eth_fall      = n_eth_fall;
    t_press          = $realtime;
    sys_rst_n        = 1'b0;
    hw_kill_switch_n = 1'b1;
    #(6_000_000);
    t_release = $realtime;
    sys_rst_n = 1'b1;
    delta = t_eth_fall - t_press;
    check("T1 eth_phy_rst_n asserted 5 ms after the press",
          n_eth_fall == n0_eth_fall + 1 && delta >= DEBOUNCE_NS && delta < DEBOUNCE_NS + STEP_NS,
          $sformatf("(%s)", us(delta)));
    delta = t_core_fall - t_eth_fall;
    check("T1 core_rst_n asserted with eth_phy_rst_n",
          delta >= 0 && delta < 100.0, $sformatf("(%0.1f ns)", delta));
    delta = t_phy_fall - t_eth_fall;
    check("T1 phy_rst_n asserted with eth_phy_rst_n",
          delta >= 0 && delta < 100.0, $sformatf("(%0.1f ns)", delta));
    wait_up();
    delta = t_eth_rise - t_release;
    check("T1 eth_phy_rst_n released 5 + 10 ms after the key",
          delta >= DEBOUNCE_NS + PHY_RST_NS && delta < DEBOUNCE_NS + PHY_RST_NS + STEP_NS,
          $sformatf("(%s)", us(delta)));
    check_bringup("T1", t_clk_start);
    check("T1 trading_hold cleared once the kill key is released", trading_hold === 1'b0);
    #(100_000);

    // T2a. Short bounces of the key cause no reset
    $display("\n[T2a] Short bounces only: no reset");
    n0_eth_fall  = n_eth_fall;
    n0_core_fall = n_core_fall;

    sys_rst_n = 1'b0;
    #10;
    sys_rst_n = 1'b1;
    #50;
    sys_rst_n = 1'b0;
    #20;
    sys_rst_n = 1'b1;
    #30;
    sys_rst_n = 1'b0;
    #5;
    sys_rst_n = 1'b1;
    #10;
    sys_rst_n = 1'b0;
    #100;
    sys_rst_n = 1'b1;
    #(6_000_000);
    check("T2a no PHY reset from bounces", n_eth_fall == n0_eth_fall);
    check("T2a no core reset from bounces", n_core_fall == n0_core_fall && core_rst_n === 1'b1);

    // T2b. Key held 4 ms, below the debounce time, causes no reset
    $display("\n[T2b] Key held 4 ms (below the 5 ms debounce): no reset");
    sys_rst_n = 1'b0;
    #(4_000_000);
    sys_rst_n = 1'b1;
    #(6_000_000);
    check("T2b no PHY reset from a 4 ms press", n_eth_fall == n0_eth_fall);
    check("T2b no core reset from a 4 ms press", n_core_fall == n0_core_fall && core_rst_n === 1'b1);

    // T2c. Bounces then a 6 ms hold cause one reset
    $display("\n[T2c] Bounces, then a 6 ms hold: one reset");
    sys_rst_n = 1'b0;
    #10;
    sys_rst_n = 1'b1;
    #50;
    sys_rst_n = 1'b0;
    #20;
    sys_rst_n = 1'b1;
    #30;
    sys_rst_n = 1'b0;
    #100;
    sys_rst_n = 1'b1;
    #100;
    t_press   = $realtime;
    sys_rst_n = 1'b0;
    #(6_000_000);
    sys_rst_n = 1'b1;
    wait_up();
    delta = t_eth_fall - t_press;
    check("T2c exactly one PHY reset, 5 ms after the final press",
          n_eth_fall == n0_eth_fall + 1 && delta >= DEBOUNCE_NS && delta < DEBOUNCE_NS + STEP_NS,
          $sformatf("(%s)", us(delta)));
    check_bringup("T2c", t_clk_start);
    #(100_000);

    // T3. A 100 us link flap resets both clock domains and the MMCM but not the PHY, then all recover
    $display("\n[T3] Link flap: RX clock stops for 100 us");
    n0_eth_fall = n_eth_fall;
    n0_relock   = int'(dut.relock_count);
    @(negedge rgmii_rx_clk);
    t_stop  = $realtime;
    link_up = 1'b0;
    #(100_000);
    delta = t_core_fall - t_stop;
    check("T3 core_rst_n asserted within 1 us of the clock stopping",
          delta >= 0 && delta < STEP_NS, $sformatf("(%0.1f ns)", delta));
    delta = t_phy_fall - t_stop;
    check("T3 phy_rst_n asserted within 1 us of the clock stopping",
          delta >= 0 && delta < STEP_NS, $sformatf("(%0.1f ns)", delta));
    delta = t_mrst_rise - t_stop;
    check("T3 MMCM reset re-asserted", delta >= 0 && delta < STEP_NS, $sformatf("(%0.1f ns)", delta));
    check("T3 domain resets held while the clock is stopped", core_rst_n === 1'b0 && phy_rst_n === 1'b0);
    check("T3 PHY not hardware-reset by a flap", n_eth_fall == n0_eth_fall && eth_phy_rst_n === 1'b1);
    t_clk_start = $realtime;
    link_up     = 1'b1;
    wait_up();
    check_bringup("T3", t_clk_start);
    check("T3 no trading_hold after a drop with the core unused", trading_hold === 1'b0);
    check("T3 relock_count incremented once", int'(dut.relock_count) == n0_relock + 1,
          $sformatf("(%0d -> %0d)", n0_relock, dut.relock_count));
    #(100_000);

    // T4. Lock loss with the RX clock running resets the core and the MMCM, then both recover
    $display("\n[T4] Lock lost while the RX clock keeps running");
    n0_relock = int'(dut.relock_count);
    t_stop    = $realtime;
    force dut.mmcm_locked = 1'b0;
    #(200);
    release dut.mmcm_locked;
    delta = t_core_fall - t_stop;
    check("T4 core_rst_n asserted on lock loss",
          delta >= 0 && delta < 100.0, $sformatf("(%0.1f ns)", delta));
    delta = t_mrst_rise - t_stop;
    check("T4 MMCM reset re-asserted on lock loss",
          delta >= 0 && delta < 100.0, $sformatf("(%0.1f ns)", delta));
    wait_up();

    // The clock never stopped, so CLK_STABLE counts from the MMCM reset rise
    check_bringup("T4", t_mrst_rise);
    check("T4 no trading_hold after a drop with the core unused", trading_hold === 1'b0);
    check("T4 relock_count incremented once", int'(dut.relock_count) == n0_relock + 1,
          $sformatf("(%0d -> %0d)", n0_relock, dut.relock_count));
    #(100_000);

    // T5. Lock never returns, the MMCM reset is re-run on timeout
    $display("\n[T5] Lock never returns: MMCM reset re-run on timeout");
    n0_relock    = int'(dut.relock_count);
    n0_mrst_rise = n_mrst_rise;
    n0_core_rise = n_core_rise;
    force dut.mmcm_locked = 1'b0;
    wait (n_mrst_rise == n0_mrst_rise + 3);  // the fault, then two lock timeouts
    delta = t_mrst_rise - t_mrst_rise_prev;
    check("T5 MMCM reset re-run every CLK_STABLE + LOCK_TIMEOUT",
          delta >= STABLE_NS + TIMEOUT_NS && delta < STABLE_NS + TIMEOUT_NS + STEP_NS,
          $sformatf("(%s)", us(delta)));
    check("T5 relock_count counts each attempt", int'(dut.relock_count) == n0_relock + 3,
          $sformatf("(%0d -> %0d)", n0_relock, dut.relock_count));
    check("T5 core_rst_n never released without lock",
          n_core_rise == n0_core_rise && core_rst_n === 1'b0 && phy_rst_n === 1'b0);
    release dut.mmcm_locked;
    wait_up();
    check_bringup("T5", t_mrst_rise);
    #(100_000);

    // T6a. The RX clock stops while the MMCM waits for lock (lock held low), the watchdog restarts at once
    $display("\n[T6a] RX clock stops while waiting for lock");
    n0_relock = int'(dut.relock_count);
    force dut.mmcm_locked = 1'b0;
    wait (seq_i == 1);  // S_WAIT_LOCK, reached after the lock loss and CLK_STABLE
    #(10_000);
    @(negedge rgmii_rx_clk);
    link_up = 1'b0;
    #(5_000);
    check("T6a back to waiting for the clock, MMCM in reset long before the lock timeout",
          int'(dut.seq) == 0 && dut.mmcm_rst_q === 1'b1);
    check("T6a relock_count counts the lock loss and the clock loss",
          int'(dut.relock_count) == n0_relock + 2, $sformatf("(%0d -> %0d)", n0_relock, int'(dut.relock_count)));
    release dut.mmcm_locked;
    t_clk_start = $realtime;
    link_up     = 1'b1;
    wait_up();
    check_bringup("T6a", t_clk_start);
    #(100_000);

    // T6b. The RX clock stops while mmcm_locked still reads high, the clock watchdog alone resets both domains
    $display("\n[T6b] RX clock stops, lock still reads high");
    n0_relock = int'(dut.relock_count);
    force dut.mmcm_locked = 1'b1;
    @(negedge rgmii_rx_clk);
    t_stop  = $realtime;
    link_up = 1'b0;
    #(5_000);
    delta = t_core_fall - t_stop;
    check("T6b core_rst_n asserted by the clock watchdog", delta >= 0 && delta < STEP_NS,
          $sformatf("(%0.1f ns)", delta));
    delta = t_phy_fall - t_stop;
    check("T6b phy_rst_n asserted by the clock watchdog", delta >= 0 && delta < STEP_NS,
          $sformatf("(%0.1f ns)", delta));
    check("T6b relock_count incremented once", int'(dut.relock_count) == n0_relock + 1,
          $sformatf("(%0d -> %0d)", n0_relock, dut.relock_count));
    release dut.mmcm_locked;
    t_clk_start = $realtime;
    link_up     = 1'b1;
    wait_up();
    check_bringup("T6b", t_clk_start);
    #(100_000);

    // T7. A drop while the core is in use sets the hold, and recovery keeps it
    $display("\n[T7] RX clock stops with the core in use");
    use_core = 1'b1;
    #(10_000);
    use_core = 1'b0;  // core_used stays 1 until the core resets
    @(negedge rgmii_rx_clk);
    link_up = 1'b0;
    #(100_000);
    check("T7 trading_hold set while the clock is stopped", trading_hold === 1'b1);
    t_clk_start = $realtime;
    link_up     = 1'b1;
    wait_up();
    check_bringup("T7", t_clk_start);
    check("T7 trading_hold still set after the recovery", trading_hold === 1'b1);
    #(100_000);

    // T8. A later drop with the core unused does not clear the hold
    $display("\n[T8] Lock lost with the core unused");
    force dut.mmcm_locked = 1'b0;
    #(200);
    release dut.mmcm_locked;
    wait_up();
    check("T8 trading_hold still set after a drop with the core unused", trading_hold === 1'b1);
    #(100_000);

    // T9. Only the reset key clears the hold
    $display("\n[T9] Reset key clears the hold, the next drop in use sets it again");
    sys_rst_n = 1'b0;
    #(6_000_000);
    check("T9 trading_hold cleared by the reset key",
          eth_phy_rst_n === 1'b0 && trading_hold === 1'b0);
    sys_rst_n = 1'b1;
    wait_up();
    check("T9 trading_hold still clear after the bring-up", trading_hold === 1'b0);
    use_core = 1'b1;
    #(10_000);
    use_core = 1'b0;
    force dut.mmcm_locked = 1'b0;
    #(200);
    release dut.mmcm_locked;
    wait_up();
    check("T9 trading_hold set by a lock loss with the core in use", trading_hold === 1'b1);
    #(100_000);

    // T10. The kill key counts while the RX clock is stopped, but not below its debounce time
    $display("\n[T10] Kill key with the RX clock stopped");
    @(negedge rgmii_rx_clk);
    link_up   = 1'b0;
    sys_rst_n = 1'b0;  // clears the hold of T9
    #(6_000_000);
    sys_rst_n = 1'b1;
    #(6_000_000);
    check("T10 trading_hold clear after the reset key", trading_hold === 1'b0);
    hw_kill_switch_n = 1'b0;
    #(4_000_000);
    hw_kill_switch_n = 1'b1;
    #(1_000_000);
    check("T10 a 4 ms press does not set trading_hold", trading_hold === 1'b0);
    t_press          = $realtime;
    hw_kill_switch_n = 1'b0;
    #(6_000_000);
    delta = t_hold_rise - t_press;
    check("T10 trading_hold set 5 ms after the press",
          trading_hold === 1'b1 && delta >= DEBOUNCE_NS && delta < DEBOUNCE_NS + STEP_NS,
          $sformatf("(%s)", us(delta)));
    check("T10 the core is still in reset", core_rst_n === 1'b0);
    hw_kill_switch_n = 1'b1;
    #(6_000_000);
    check("T10 trading_hold still set after the key is released", trading_hold === 1'b1);
    t_clk_start = $realtime;
    link_up     = 1'b1;
    wait_up();
    check_bringup("T10", t_clk_start);
    check("T10 trading_hold still set once the link is up", trading_hold === 1'b1);
    #(100_000);

    // T11. Both keys go down and up at the same time, and the kill key wins at both edges
    $display("\n[T11] Kill key held through a reset");
    n0_hold_fall     = n_hold_fall;
    hw_kill_switch_n = 1'b0;
    sys_rst_n        = 1'b0;
    #(6_000_000);
    check("T11 the reset key still resets the PHY", eth_phy_rst_n === 1'b0);
    hw_kill_switch_n = 1'b1;
    sys_rst_n        = 1'b1;
    wait_up();
    check_bringup("T11", t_clk_start);
    check("T11 trading_hold never dropped", trading_hold === 1'b1 && n_hold_fall == n0_hold_fall);

    // T12. The reset key clears a hold that the kill key set
    $display("\n[T12] Reset key after the kill key");
    sys_rst_n = 1'b0;
    #(6_000_000);
    check("T12 trading_hold cleared by the reset key",
          eth_phy_rst_n === 1'b0 && trading_hold === 1'b0);

    // Checks over the whole run, fourteen bring-ups (P, T1, T2c, T3 to T8, T9 twice, T10, T11)
    check("ALL phy_rst_n request only released after core_rst_n and core_ready (every bring-up)",
          n_phy_req_rise == 14 && n_phy_req_early == 0,
          $sformatf("(%0d releases, %0d early)", n_phy_req_rise, n_phy_req_early));
    check("Every reset release is on its own clock edge",
          n_rel_seen == 28 && n_rel_off_edge == 0,  // core and phy, fourteen bring-ups
          $sformatf("(%0d releases, %0d off the edge)", n_rel_seen, n_rel_off_edge));

    // Summary
    $display("\n==============================================================");
    $display("  clk_rst_gen_tb : %0d checks, %0d failures", checks, errors);
    if (errors == 0) begin
      $display("  RESULT: ALL TESTS PASSED");
    end else begin
      $display("  RESULT: %0d FAILURE(S)", errors);
    end
    $display("==============================================================\n");
    $finish;
  end

  // Watchdog. A hung wait counts as a failure.
  initial begin
    #(280_000_000);
    $display("  [FAIL] Watchdog timeout (a reset never released)");
    $display("  clk_rst_gen_tb : %0d checks, %0d failures", checks + 1, errors + 1);
    $finish;
  end
endmodule
