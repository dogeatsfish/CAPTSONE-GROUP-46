//==============================================================================
// clk_rst_gen  -  core clock synthesis and per-domain reset sequencing
//
// The design has two clock domains:
//   rgmii_rx_clk  125 MHz   RX MAC (recovered from the PHY)
//   core_clk      225 MHz   everything between the CDC FIFOs
//   gmii_tx_clk   125 MHz   TX MAC (see note below)
//
// core_clk is synthesised from the 125 MHz RGMII reference by an MMCM
// (VCO 1125 MHz = 125 x 9, output divide 5). Under simulation the MMCM is
// replaced by a behavioural clock source so the whole chip elaborates without
// vendor libraries -- the same `ifdef SYNTHESIS` pattern tx_mac_core already
// uses for its ODDR stage.
//
// SEQUENCING (all of it in the free-running board_clk domain)
//   1. sys_rst_n is debounced (5 ms).
//   2. eth_phy_rst_n holds the PHY in hardware reset for 10 ms.
//   3. The MMCM is held in reset until rgmii_rx_clk has been running without a
//      gap for 1 ms (CLK_STABLE), then released.
//   4. Once MMCM lock is seen, core_rst_n is released.
//   5. Once core_rst_n is seen released, phy_rst_n is released. The RX MAC
//      cannot be back-pressured, so the PHY-side reset is released last: no
//      frame can be written into the RX CDC FIFO while its read side is still
//      in reset (that used to overflow it silently at power-up).
//
// WATCHDOG (link flap)
//   The PHY stops (or changes) rgmii_rx_clk when the link drops, and the MMCM
//   loses lock. The sequencer watches both from board_clk, which keeps running:
//     - an RX-clock activity detector (a toggle flop on rgmii_rx_clk, sampled
//       in board_clk; no toggle for RX_IDLE_CYCLES = clock stopped), and
//     - mmcm_locked, synchronised into board_clk.
//   If either fails after start-up, core_rst_n and phy_rst_n are asserted
//   together (asynchronously, so both CDC FIFO sides reset even with a dead
//   clock) and the sequence restarts at step 3. If lock does not arrive within
//   LOCK_TIMEOUT after the MMCM is released, the MMCM reset is re-run. The PHY
//   itself is not reset again; only the reset key or power-up does that.
//   relock_count (internal, no port) counts these restarts.
//
//   A PHY that keeps a slow RX clock running with the link down (2.5 or
//   25 MHz) passes the activity check but the MMCM cannot lock to it, so the
//   sequencer retries every CLK_STABLE + LOCK_TIMEOUT (2 ms) until the link
//   returns at 1 Gb/s. Between lock loss and the domain resets asserting there
//   are a few board_clk cycles (synchroniser + sequencer, ~15-30 ns) in which
//   the core domain may see an unstable clock; the resets then clear it.
//
// RESET DISCIPLINE
//   Both domain resets are ASYNCHRONOUSLY ASSERTED and SYNCHRONOUSLY RELEASED.
//   Asserting synchronously is unsafe (no clock, no reset); releasing
//   asynchronously is unsafe (flops on either side of the domain can leave reset
//   on different cycles and the FIFO pointers desynchronise). The reset
//   synchronisers at the bottom (2 ASYNC_REG stages + an output register) are
//   the standard fix for both.
//
//   Every asynchronous reset source here (core_rst_req_n, phy_rst_req_n) and
//   the MMCM RST input (mmcm_rst_q) is driven straight from a flip-flop, never
//   from a LUT, so none of them can glitch (methodology check LUTAR-1).
//
// TX CLOCK NOTE
//   gmii_tx_clk is driven from rgmii_rx_clk here. That is correct ONLY because
//   the PHY is the clock master for both directions in this design. If the board
//   is ever strapped so TX runs from an independent 125 MHz source, this becomes
//   a third domain and the TX CDC FIFO's read side must follow it instead.
//==============================================================================
module clk_rst_gen #(
  // board_clk frequency; the board-domain delays below default to it.
  parameter int BOARD_CLK_HZ        = 200_000_000,
  // Board-domain delays, in board_clk cycles. The defaults are the hardware
  // values. commontrader_top overrides them only for simulation (its
  // SIM_FAST_TIMERS parameter), so that system benches do not spend most of
  // their run waiting for reset; clk_rst_gen_tb uses the defaults.
  parameter int DEBOUNCE_CYCLES     = BOARD_CLK_HZ / 200,    // 5 ms
  parameter int PHY_RST_CYCLES      = BOARD_CLK_HZ / 100,    // 10 ms
  parameter int CLK_STABLE_CYCLES   = BOARD_CLK_HZ / 1000,   // 1 ms
  parameter int LOCK_TIMEOUT_CYCLES = BOARD_CLK_HZ / 1000,   // 1 ms (MMCM lock is ~100 us max)
  // Simulation-only: half period of the behavioural core clock, in ps.
  // 2222 ps -> 4.444 ns period -> 225 MHz, matching ct_pkg::CORE_PERIOD_NS.
  parameter int CORE_HALF_PERIOD_PS = 2222
)(
  input  logic board_clk,       // 200 MHz free-running system clock
  input  logic sys_rst_n,       // board reset, active low, bouncy
  input  logic rgmii_rx_clk,    // 125 MHz from PHY
  output logic core_clk,        // 225 MHz
  output logic core_rst_n,      // synchronous to core_clk
  output logic phy_rst_n,       // synchronous to rgmii_rx_clk
  output logic eth_phy_rst_n    // to PHY hardware reset pin
);
  // Module-scoped, so it cannot leak into other files the way a `timescale
  // directive does. This is the only RTL module that contains a delay (the
  // behavioural clock source below) and xsim will not elaborate a delay in a
  // module with no time unit.
  timeunit      1ns;
  timeprecision 1ps;
  //--------------------------------------------------------------------------
  // RX clock activity limit, in board_clk cycles
  //--------------------------------------------------------------------------
  // The toggle flop changes every 8 ns at 125 MHz, i.e. about every 1.6
  // board_clk cycles. 64 cycles (320 ns) without a change = clock stopped.
  localparam int RX_IDLE_CYCLES      = 64;
  localparam int DEB_W = $clog2(DEBOUNCE_CYCLES + 1);
  localparam int PHY_W = $clog2(PHY_RST_CYCLES + 1);
  localparam int SEQ_W = $clog2(((CLK_STABLE_CYCLES > LOCK_TIMEOUT_CYCLES)
                                 ? CLK_STABLE_CYCLES : LOCK_TIMEOUT_CYCLES) + 1);
  localparam int IDL_W = $clog2(RX_IDLE_CYCLES + 1);
  logic mmcm_locked;
  //--------------------------------------------------------------------------
  // 1. Debounce sys_rst_n using the free-running board_clk
  //--------------------------------------------------------------------------
  logic [DEB_W-1:0] debounce_cnt = '0;
  logic rst_debounced_n = 1'b0;
  (* ASYNC_REG = "TRUE" *) logic sys_rst_sync_1, sys_rst_sync_2;
  always_ff @(posedge board_clk) begin
    sys_rst_sync_1 <= sys_rst_n;
    sys_rst_sync_2 <= sys_rst_sync_1;
    if (sys_rst_sync_2 == rst_debounced_n) begin
      debounce_cnt <= '0;
    end else begin
      debounce_cnt <= debounce_cnt + 1'b1;
      if (debounce_cnt == DEB_W'(DEBOUNCE_CYCLES)) begin
        rst_debounced_n <= sys_rst_sync_2;
        debounce_cnt    <= '0;
      end
    end
  end
  //--------------------------------------------------------------------------
  // 2. Generate a clean 10 ms eth_phy_rst_n pulse
  //--------------------------------------------------------------------------
  logic [PHY_W-1:0] phy_rst_timer = '0;
  logic             eth_phy_rst_q = 1'b0;
  assign eth_phy_rst_n = eth_phy_rst_q;
  always_ff @(posedge board_clk) begin
    if (!rst_debounced_n) begin
      phy_rst_timer <= '0;
      eth_phy_rst_q <= 1'b0;
    end else begin
      if (phy_rst_timer < PHY_W'(PHY_RST_CYCLES)) begin
        phy_rst_timer <= phy_rst_timer + 1'b1;
        eth_phy_rst_q <= 1'b0;
      end else begin
        eth_phy_rst_q <= 1'b1;
      end
    end
  end
  //--------------------------------------------------------------------------
  // 3. RX clock activity detector
  //--------------------------------------------------------------------------
  logic rx_tog = 1'b0;                  // rgmii_rx_clk domain
  always_ff @(posedge rgmii_rx_clk) rx_tog <= ~rx_tog;
  (* ASYNC_REG = "TRUE" *) logic rx_tog_meta = 1'b0, rx_tog_sync = 1'b0;
  logic             rx_tog_d    = 1'b0;
  logic [IDL_W-1:0] rx_idle_cnt = IDL_W'(RX_IDLE_CYCLES);   // "stopped" until seen
  logic             rx_clk_alive;
  always_ff @(posedge board_clk) begin
    rx_tog_meta <= rx_tog;
    rx_tog_sync <= rx_tog_meta;
    rx_tog_d    <= rx_tog_sync;
    if (rx_tog_sync != rx_tog_d)
      rx_idle_cnt <= '0;
    else if (rx_idle_cnt != IDL_W'(RX_IDLE_CYCLES))
      rx_idle_cnt <= rx_idle_cnt + 1'b1;
  end
  assign rx_clk_alive = (rx_idle_cnt != IDL_W'(RX_IDLE_CYCLES));
  //--------------------------------------------------------------------------
  // 4. MMCM / domain-reset sequencer and lock-loss watchdog
  //--------------------------------------------------------------------------
  (* ASYNC_REG = "TRUE" *) logic lock_meta = 1'b0, lock_sync = 1'b0;
  (* ASYNC_REG = "TRUE" *) logic core_up_meta = 1'b0, core_up_sync = 1'b0;
  logic core_up_q;   // core_clk domain, 1 = core reset released (synchroniser below)
  always_ff @(posedge board_clk) begin
    lock_meta    <= mmcm_locked;
    lock_sync    <= lock_meta;
    core_up_meta <= core_up_q;
    core_up_sync <= core_up_meta;
  end
  typedef enum logic [1:0] {
    S_WAIT_CLK  = 2'd0,   // MMCM in reset, waiting for CLK_STABLE of RX clock
    S_WAIT_LOCK = 2'd1,   // MMCM released, waiting for lock
    S_RUN       = 2'd2    // locked; domain resets released in order
  } seq_t;
  seq_t             seq            = S_WAIT_CLK;
  logic [SEQ_W-1:0] seq_cnt        = '0;
  logic             mmcm_rst_q     = 1'b1;
  logic             core_rst_req_n = 1'b0;
  logic             phy_rst_req_n  = 1'b0;
  logic [15:0]      relock_count   = '0;   // restarts after start-up (debug, no port)
  always_ff @(posedge board_clk) begin
    if (!eth_phy_rst_q) begin
      seq            <= S_WAIT_CLK;
      seq_cnt        <= '0;
      mmcm_rst_q     <= 1'b1;
      core_rst_req_n <= 1'b0;
      phy_rst_req_n  <= 1'b0;
    end else begin
      // The PHY-side reset follows the core one: released only once core_rst_n
      // is seen high, asserted together with it.
      phy_rst_req_n <= core_rst_req_n & core_up_sync;
      case (seq)
        S_WAIT_CLK: begin
          mmcm_rst_q     <= 1'b1;
          core_rst_req_n <= 1'b0;
          if (!rx_clk_alive) begin
            seq_cnt <= '0;
          end else if (seq_cnt == SEQ_W'(CLK_STABLE_CYCLES - 1)) begin
            seq        <= S_WAIT_LOCK;
            seq_cnt    <= '0;
            mmcm_rst_q <= 1'b0;
          end else begin
            seq_cnt <= seq_cnt + 1'b1;
          end
        end
        S_WAIT_LOCK: begin
          if (!rx_clk_alive || seq_cnt == SEQ_W'(LOCK_TIMEOUT_CYCLES - 1)) begin
            seq          <= S_WAIT_CLK;
            seq_cnt      <= '0;
            mmcm_rst_q   <= 1'b1;
            relock_count <= relock_count + 1'b1;
          end else if (lock_sync) begin
            seq            <= S_RUN;
            core_rst_req_n <= 1'b1;
          end else begin
            seq_cnt <= seq_cnt + 1'b1;
          end
        end
        default: begin   // S_RUN
          if (!lock_sync || !rx_clk_alive) begin
            seq            <= S_WAIT_CLK;
            seq_cnt        <= '0;
            mmcm_rst_q     <= 1'b1;
            core_rst_req_n <= 1'b0;
            phy_rst_req_n  <= 1'b0;
            relock_count   <= relock_count + 1'b1;
          end
        end
      endcase
    end
  end
  //--------------------------------------------------------------------------
  // Core clock
  //--------------------------------------------------------------------------
`ifdef SYNTHESIS
  logic clk_fb, clkout0, core_clk_unbuf;
  MMCME2_BASE #(
    .CLKIN1_PERIOD    (8.0),    // 125 MHz
    .DIVCLK_DIVIDE    (1),
    .CLKFBOUT_MULT_F  (9.0),    // VCO = 1125 MHz (inside the Artix-7 range, exact multiple of 0.125)
    .CLKOUT0_DIVIDE_F (5.0),    // 1125 / 5 = 225 MHz
    .STARTUP_WAIT     ("FALSE")
  ) u_mmcm (
    .CLKIN1   (rgmii_rx_clk),
    .CLKFBIN  (clk_fb),
    .CLKFBOUT (clk_fb),
    .CLKOUT0  (core_clk_unbuf),
    .LOCKED   (mmcm_locked),
    .PWRDWN   (1'b0),
    .RST      (mmcm_rst_q),      // registered (LUTAR-1)
    // Unused outputs, left open explicitly (Synth 8-7071 / 8-7023).
    .CLKFBOUTB(),
    .CLKOUT0B (),
    .CLKOUT1  (), .CLKOUT1B (),
    .CLKOUT2  (), .CLKOUT2B (),
    .CLKOUT3  (), .CLKOUT3B (),
    .CLKOUT4  (),
    .CLKOUT5  (),
    .CLKOUT6  ()
  );
  BUFG u_bufg_core (.I(core_clk_unbuf), .O(core_clk));
`else
  //--------------------------------------------------------------------------
  // Behavioural equivalent. The clock free-runs: it does NOT stop under reset
  // or when unlocked, because the reset synchronisers below need a clock in
  // order to release. Lock follows the real MMCM's behaviour closely enough to
  // exercise the sequencer:
  //   - held low while RST (mmcm_rst_q) is high,
  //   - dropped as soon as rgmii_rx_clk stops (no edge for 20 ns, 2.5 periods),
  //   - regained LOCK_CYCLES core cycles after RST is low and the input runs.
  //--------------------------------------------------------------------------
  initial core_clk = 1'b0;
  always #(CORE_HALF_PERIOD_PS * 1ps) core_clk = ~core_clk;
  localparam int LOCK_CYCLES = 16;
  realtime     last_rx_edge = -1.0e9;
  int unsigned lock_cnt     = 0;
  initial mmcm_locked = 1'b0;
  always @(posedge rgmii_rx_clk) last_rx_edge = $realtime;
  always @(posedge core_clk or posedge mmcm_rst_q) begin
    if (mmcm_rst_q || ($realtime - last_rx_edge > 20.0)) begin
      lock_cnt    <= 0;
      mmcm_locked <= 1'b0;
    end else if (lock_cnt < LOCK_CYCLES) begin
      lock_cnt    <= lock_cnt + 1;
      mmcm_locked <= 1'b0;
    end else begin
      mmcm_locked <= 1'b1;
    end
  end
`endif
  //--------------------------------------------------------------------------
  // Reset synchronisers: async assert, sync release.
  //
  // Two ASYNC_REG stages (_meta, _sync) form the synchroniser, then a plain
  // output register (_q) drives the domain. ASYNC_REG forbids replication,
  // so it must not sit on the high-fanout flop; the separate output stage can
  // still be replicated by max_fanout. Release takes 3 cycles of the domain
  // clock; assertion is immediate (all three stages reset asynchronously).
  //
  // ACTIVE-HIGH output flops (TIMING, H1 run, -2.43 ns). Every load uses the
  // reset as an active-high R (FDRE) or CLR (FDCE) pin. With an active-low
  // output flop, synthesis replicated the flop but then put ONE inverter LUT
  // after a replica, and that LUT drove all ~3000 reset pins. The output flops
  // now hold the active-high value and the ports are its inverse, so each load's
  // `!core_rst_n` folds back to the flop and max_fanout replicates the flop that
  // actually drives the R/CLR pins. core_up_q is a separate active-low copy for
  // the board_clk handshake, so no LUT sits in front of core_up_meta.
  //--------------------------------------------------------------------------
  (* ASYNC_REG = "TRUE" *) logic core_rst_meta, core_rst_sync;
  (* ASYNC_REG = "TRUE" *) logic phy_rst_meta,  phy_rst_sync;
  (* max_fanout = 256 *) logic core_rst_q;   // 1 = core domain in reset
  (* max_fanout = 256 *) logic phy_rst_q;    // 1 = PHY domain in reset
  assign core_rst_n = ~core_rst_q;
  assign phy_rst_n  = ~phy_rst_q;
  always_ff @(posedge core_clk or negedge core_rst_req_n) begin
    if (!core_rst_req_n) begin
      core_rst_meta <= 1'b0;
      core_rst_sync <= 1'b0;
      core_rst_q    <= 1'b1;
      core_up_q     <= 1'b0;
    end else begin
      core_rst_meta <= 1'b1;
      core_rst_sync <= core_rst_meta;
      core_rst_q    <= ~core_rst_sync;
      core_up_q     <= core_rst_sync;
    end
  end
  always_ff @(posedge rgmii_rx_clk or negedge phy_rst_req_n) begin
    if (!phy_rst_req_n) begin
      phy_rst_meta <= 1'b0;
      phy_rst_sync <= 1'b0;
      phy_rst_q    <= 1'b1;
    end else begin
      phy_rst_meta <= 1'b1;
      phy_rst_sync <= phy_rst_meta;
      phy_rst_q    <= ~phy_rst_sync;
    end
  end
endmodule
