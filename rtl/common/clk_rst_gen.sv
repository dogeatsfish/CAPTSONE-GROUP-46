//==============================================================================
// clk_rst_gen
//
// Makes core_clk, releases the reset of each clock domain in order and reads the kill key.
//
// rgmii_rx_clk (125 MHz, PHY) runs both MACs and board_clk (200 MHz) runs this module. An
// MMCM makes core_clk (225 MHz) from rgmii_rx_clk (VCO 125 MHz x 9, divide 5).
//
// The logic relies on two rules.
//   Domain resets assert asynchronously and release synchronously.
//   Every asynchronous reset source (core_rst_req_n, phy_rst_req_n, mmcm_rst_q) is a flop
//   output, never a LUT, so none can glitch.
//
// Sequence. sys_rst_n is debounced, the PHY is held in reset, and the MMCM waits for a
// steady rgmii_rx_clk. On lock core_rst_n is released, then phy_rst_n (which also resets the
// TX MAC) once core_ready is high. The RX MAC cannot be back-pressured, so no frame may reach
// the RX CDC FIFO while the core is in reset or clears its memories.
//
// Watchdog. A stopped rgmii_rx_clk or lost mmcm_locked asserts both resets and restarts at
// the MMCM reset. Gigabit is required, as 100 and 10 Mb/s clocks never lock. The core
// domain may see an unstable clock for a few cycles. relock_count has no port.
//
// Trading hold. The kill key sets trading_hold, and so does a drop while core_used is high.
// Only the reset key clears it, and not while the kill key is down. The kill key is read on
// board_clk, so it works without a link.
//
// Clock is board_clk. Reset release takes 3 cycles of the domain clock.
// See TODO.md, "Speed up the chip".
//==============================================================================

module clk_rst_gen #(
  parameter int BOARD_CLK_HZ        = 200_000_000,          // board_clk frequency

  // Delays in board_clk cycles. The defaults are the hardware values.
  // commontrader_top shortens the first three for simulation (SIM_FAST_TIMERS).
  parameter int DEBOUNCE_CYCLES     = BOARD_CLK_HZ / 200,   // 5 ms, both keys
  parameter int PHY_RST_CYCLES      = BOARD_CLK_HZ / 100,   // 10 ms
  parameter int CLK_STABLE_CYCLES   = BOARD_CLK_HZ / 1000,  // 1 ms
  parameter int LOCK_TIMEOUT_CYCLES = BOARD_CLK_HZ / 1000,  // 1 ms, the MMCM locks in under 100 us

  // Simulation only. 2222 ps gives 225 MHz, matching ct_pkg::CORE_PERIOD_NS.
  parameter int CORE_HALF_PERIOD_PS = 2222                  // half period of the behavioural core_clk
)(
  input  logic board_clk,         // 200 MHz free-running system clock
  input  logic sys_rst_n,         // board reset, active low, bouncy
  input  logic hw_kill_switch_n,  // kill key, active low, bouncy
  input  logic rgmii_rx_clk,      // 125 MHz from the PHY
  input  logic core_used,         // from core_clk, the chip was in use since its last reset
  input  logic core_ready,        // from core_clk, low from a core reset until frames may arrive
  output logic core_clk,          // 225 MHz
  output logic core_rst_n,        // synchronous to core_clk
  output logic phy_rst_n,         // synchronous to rgmii_rx_clk
  output logic eth_phy_rst_n,     // to the PHY hardware reset pin
  output logic trading_hold       // on board_clk, trading stays off until the reset key
);

  // Module scoped, so it cannot leak into other files like a timescale directive.
  // The behavioural clock below is the only delay in the RTL and xsim needs a time unit for it.
  timeunit      1ns;
  timeprecision 1ps;

  // Sequencer states
  typedef enum logic [1:0] {
    S_WAIT_CLK  = 2'd0,  // MMCM in reset, waiting for the RX clock to run for CLK_STABLE_CYCLES
    S_WAIT_LOCK = 2'd1,  // MMCM released, waiting for lock
    S_RUN       = 2'd2   // locked, the domain resets are released in order
  } seq_state_e;

  // The RX clock toggle flop changes every 8 ns, about every 1.6 board_clk cycles
  localparam int RX_IDLE_CYCLES = 64;  // cycles without a change that mean the clock stopped

  localparam int DEBOUNCE_W = $clog2(DEBOUNCE_CYCLES + 1);
  localparam int PHY_RST_W  = $clog2(PHY_RST_CYCLES + 1);
  localparam int SEQ_W      = $clog2(((CLK_STABLE_CYCLES > LOCK_TIMEOUT_CYCLES)
                                      ? CLK_STABLE_CYCLES : LOCK_TIMEOUT_CYCLES) + 1);
  localparam int RX_IDLE_W  = $clog2(RX_IDLE_CYCLES + 1);

  logic mmcm_locked;  // from the MMCM, or from its behavioural model

  // Reset debounce, on board_clk. The output follows the synchronised input after it holds steady.
  logic [DEBOUNCE_W-1:0] debounce_timer  = '0;
  logic                  rst_debounced_n = 1'b0;
  (* ASYNC_REG = "TRUE" *) logic sys_rst_sync_1;
  (* ASYNC_REG = "TRUE" *) logic sys_rst_sync_2;

  always_ff @(posedge board_clk) begin
    sys_rst_sync_1 <= sys_rst_n;
    sys_rst_sync_2 <= sys_rst_sync_1;
    if (sys_rst_sync_2 == rst_debounced_n) begin
      debounce_timer <= '0;
    end else begin
      debounce_timer <= debounce_timer + 1'b1;
      if (debounce_timer == DEBOUNCE_W'(DEBOUNCE_CYCLES)) begin
        rst_debounced_n <= sys_rst_sync_2;
        debounce_timer  <= '0;
      end
    end
  end

  // Kill key debounce, the same way. It runs on board_clk, so a press counts without a link.
  logic [DEBOUNCE_W-1:0] kill_timer       = '0;
  logic                  kill_debounced_q = 1'b0;  // 1 while the key is down
  (* ASYNC_REG = "TRUE" *) logic kill_meta = 1'b0;
  (* ASYNC_REG = "TRUE" *) logic kill_sync = 1'b0;

  always_ff @(posedge board_clk) begin
    kill_meta <= ~hw_kill_switch_n;
    kill_sync <= kill_meta;
    if (kill_sync == kill_debounced_q) begin
      kill_timer <= '0;
    end else begin
      kill_timer <= kill_timer + 1'b1;
      if (kill_timer == DEBOUNCE_W'(DEBOUNCE_CYCLES)) begin
        kill_debounced_q <= kill_sync;
        kill_timer       <= '0;
      end
    end
  end

  // PHY reset pulse. Low while the key is down and for PHY_RST_CYCLES after it is released.
  logic [PHY_RST_W-1:0] phy_rst_timer = '0;
  logic                 eth_phy_rst_q = 1'b0;

  assign eth_phy_rst_n = eth_phy_rst_q;

  always_ff @(posedge board_clk) begin
    if (!rst_debounced_n) begin
      phy_rst_timer <= '0;
      eth_phy_rst_q <= 1'b0;
    end else begin
      if (phy_rst_timer < PHY_RST_W'(PHY_RST_CYCLES)) begin
        phy_rst_timer <= phy_rst_timer + 1'b1;
        eth_phy_rst_q <= 1'b0;
      end else begin
        eth_phy_rst_q <= 1'b1;
      end
    end
  end

  // RX clock activity detector. The toggle flop is on rgmii_rx_clk and is seen from board_clk.
  logic rx_tog = 1'b0;  // flips on every rgmii_rx_clk rising edge

  always_ff @(posedge rgmii_rx_clk) begin
    rx_tog <= ~rx_tog;
  end

  (* ASYNC_REG = "TRUE" *) logic rx_tog_meta = 1'b0;
  (* ASYNC_REG = "TRUE" *) logic rx_tog_sync = 1'b0;
  logic                 rx_tog_prev   = 1'b0;                        // rx_tog_sync one cycle ago
  logic [RX_IDLE_W-1:0] rx_idle_timer = RX_IDLE_W'(RX_IDLE_CYCLES);  // starts stopped until a change is seen
  logic                 rx_clk_alive;

  always_ff @(posedge board_clk) begin
    rx_tog_meta <= rx_tog;
    rx_tog_sync <= rx_tog_meta;
    rx_tog_prev <= rx_tog_sync;
    if (rx_tog_sync != rx_tog_prev) begin
      rx_idle_timer <= '0;
    end else if (rx_idle_timer != RX_IDLE_W'(RX_IDLE_CYCLES)) begin
      rx_idle_timer <= rx_idle_timer + 1'b1;
    end
  end

  assign rx_clk_alive = (rx_idle_timer != RX_IDLE_W'(RX_IDLE_CYCLES));

  // Synchronisers into board_clk for the MMCM lock, the core being up and core_used
  (* ASYNC_REG = "TRUE" *) logic lock_meta      = 1'b0;
  (* ASYNC_REG = "TRUE" *) logic lock_sync      = 1'b0;
  (* ASYNC_REG = "TRUE" *) logic core_up_meta   = 1'b0;
  (* ASYNC_REG = "TRUE" *) logic core_up_sync   = 1'b0;
  (* ASYNC_REG = "TRUE" *) logic core_used_meta = 1'b0;
  (* ASYNC_REG = "TRUE" *) logic core_used_sync = 1'b0;
  logic core_up_q;  // core out of reset and ready, on a core_clk flop so no LUT feeds core_up_meta

  always_ff @(posedge board_clk) begin
    lock_meta    <= mmcm_locked;
    lock_sync    <= lock_meta;
    core_up_meta <= core_up_q;
    core_up_sync <= core_up_meta;

    core_used_meta <= core_used;
    core_used_sync <= core_used_meta;
  end

  // MMCM and domain reset sequencer, with the lock loss watchdog
  seq_state_e       seq            = S_WAIT_CLK;
  logic [SEQ_W-1:0] seq_timer      = '0;    // cycles of steady RX clock, then of waiting for lock
  logic             mmcm_rst_q     = 1'b1;  // MMCM reset, from a flop so it cannot glitch
  logic             core_rst_req_n = 1'b0;  // asynchronous reset request for core_clk
  logic             phy_rst_req_n  = 1'b0;  // asynchronous reset request for rgmii_rx_clk
  logic [15:0]      relock_count   = '0;    // restarts after start-up, debug only

  logic link_lost;  // the RX clock stopped or the MMCM lost lock
  assign link_lost = !lock_sync || !rx_clk_alive;

  always_ff @(posedge board_clk) begin
    if (!eth_phy_rst_q) begin
      seq            <= S_WAIT_CLK;
      seq_timer      <= '0;
      mmcm_rst_q     <= 1'b1;
      core_rst_req_n <= 1'b0;
      phy_rst_req_n  <= 1'b0;
    end else begin
      // The PHY side follows the core side. It releases only once the core is seen out of
      // reset and ready, and asserts together with it.
      phy_rst_req_n <= core_rst_req_n & core_up_sync;

      case (seq)
        S_WAIT_CLK: begin
          mmcm_rst_q     <= 1'b1;
          core_rst_req_n <= 1'b0;
          if (!rx_clk_alive) begin
            seq_timer <= '0;
          end else if (seq_timer == SEQ_W'(CLK_STABLE_CYCLES - 1)) begin
            seq        <= S_WAIT_LOCK;
            seq_timer  <= '0;
            mmcm_rst_q <= 1'b0;
          end else begin
            seq_timer <= seq_timer + 1'b1;
          end
        end

        S_WAIT_LOCK: begin
          if (!rx_clk_alive || seq_timer == SEQ_W'(LOCK_TIMEOUT_CYCLES - 1)) begin
            seq          <= S_WAIT_CLK;
            seq_timer    <= '0;
            mmcm_rst_q   <= 1'b1;
            relock_count <= relock_count + 1'b1;
          end else if (lock_sync) begin
            seq            <= S_RUN;
            core_rst_req_n <= 1'b1;
          end else begin
            seq_timer <= seq_timer + 1'b1;
          end
        end

        default: begin  // S_RUN
          if (link_lost) begin
            seq            <= S_WAIT_CLK;
            seq_timer      <= '0;
            mmcm_rst_q     <= 1'b1;
            core_rst_req_n <= 1'b0;
            phy_rst_req_n  <= 1'b0;
            relock_count   <= relock_count + 1'b1;
          end
        end
      endcase
    end
  end

  // Trading hold, set by the kill key or by a drop while the core is in use. The reset key
  // clears it, but not while the kill key is down.
  logic trading_hold_q = 1'b0;

  assign trading_hold = trading_hold_q;

  always_ff @(posedge board_clk) begin
    if (kill_debounced_q) begin
      trading_hold_q <= 1'b1;
    end else if (!rst_debounced_n) begin
      trading_hold_q <= 1'b0;
    end else if (seq == S_RUN && link_lost && core_used_sync) begin
      trading_hold_q <= 1'b1;
    end
  end

  // Core clock
`ifdef SYNTHESIS
  logic clk_fb;
  logic core_clk_unbuf;

  MMCME2_BASE #(
    .CLKIN1_PERIOD    (8.0),   // 125 MHz
    .DIVCLK_DIVIDE    (1),
    .CLKFBOUT_MULT_F  (9.0),   // VCO is 125 x 9 = 1125 MHz, inside the Artix-7 range
    .CLKOUT0_DIVIDE_F (5.0),   // 1125 / 5 = 225 MHz
    .STARTUP_WAIT     ("FALSE")
  ) u_mmcm (
    .CLKIN1    (rgmii_rx_clk),
    .CLKFBIN   (clk_fb),
    .CLKFBOUT  (clk_fb),
    .CLKOUT0   (core_clk_unbuf),
    .LOCKED    (mmcm_locked),
    .PWRDWN    (1'b0),
    .RST       (mmcm_rst_q),   // from a flop, so it cannot glitch

    // Unused outputs, left open explicitly so synthesis does not warn
    .CLKFBOUTB (),
    .CLKOUT0B  (),
    .CLKOUT1   (),
    .CLKOUT1B  (),
    .CLKOUT2   (),
    .CLKOUT2B  (),
    .CLKOUT3   (),
    .CLKOUT3B  (),
    .CLKOUT4   (),
    .CLKOUT5   (),
    .CLKOUT6   ()
  );

  BUFG u_bufg_core (
    .I (core_clk_unbuf),
    .O (core_clk)
  );
`else
  // Behavioural core clock. It free-runs, even in reset or when unlocked,
  // because the reset synchronisers below need a clock to release.
  initial begin
    core_clk = 1'b0;
  end

  always #(CORE_HALF_PERIOD_PS * 1ps) begin
    core_clk = ~core_clk;
  end

  localparam int LOCK_CYCLES = 16;  // core_clk cycles from the end of reset to lock

  realtime     last_rx_edge = -1.0e9;  // time of the last rgmii_rx_clk rising edge
  int unsigned lock_timer   = 0;

  initial begin
    mmcm_locked = 1'b0;
  end

  always @(posedge rgmii_rx_clk) begin
    last_rx_edge = $realtime;
  end

  // Lock is low while mmcm_rst_q is high, and drops when rgmii_rx_clk has no rising edge for 20 ns.
  // It returns LOCK_CYCLES after reset is low with the input running.
  always @(posedge core_clk or posedge mmcm_rst_q) begin
    if (mmcm_rst_q || ($realtime - last_rx_edge > 20.0)) begin
      lock_timer  <= 0;
      mmcm_locked <= 1'b0;
    end else if (lock_timer < LOCK_CYCLES) begin
      lock_timer  <= lock_timer + 1;
      mmcm_locked <= 1'b0;
    end else begin
      mmcm_locked <= 1'b1;
    end
  end
`endif

  // Reset synchronisers. Every stage resets asynchronously, so assertion is immediate.
  // ASYNC_REG forbids replication, so a plain output flop follows for max_fanout to copy.
  (* ASYNC_REG = "TRUE" *) logic core_rst_meta;
  (* ASYNC_REG = "TRUE" *) logic core_rst_sync;
  (* ASYNC_REG = "TRUE" *) logic phy_rst_meta;
  (* ASYNC_REG = "TRUE" *) logic phy_rst_sync;

  // The output flops are active high like every load's reset pin, so their copies drive
  // the pins directly. An active-low flop put one inverter LUT in front of all the pins.
  (* max_fanout = 256 *) logic core_rst_q;  // 1 when the core domain is in reset, fanout
  (* max_fanout = 256 *) logic phy_rst_q;   // 1 when the PHY domain is in reset, fanout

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
      core_up_q     <= core_rst_sync && core_ready;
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
