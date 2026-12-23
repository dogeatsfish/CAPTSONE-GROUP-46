//==============================================================================
// commontrader_crv_tb
//
// Constrained-random test of the whole chip, from the RGMII RX pins to the RGMII TX pins.
// It randomises the traffic and checks rules that hold whatever the strategy decides.
// There is no whole-chip golden model. Only the parser's order table and the order books
// (ct_tb_pkg ref_book) are modelled and the rest is checked as invariants. order_scoreboard
// follows each order from the TX Generator to its frame and to the portfolio.
// Dist variables sit alone in the *_kind classes, since on xsim 2025.2 a dist variable in
// another constraint loses its weights. +SEED makes a run reproducible, and each seed also
// draws the traffic weights (seed_knobs). +SHARED_PCT, +REPLACE_PCT and +ERR_PCT override
// three of them. +STALE_REFS and +NRST (restarts of phase R) are the other knobs.
//
// Phases
//   S  directed start while every book is empty and every position flat. It walks one asset's
//      position through every sign change and sends orders over the value cap from another
//   A  mixed random traffic, gaps and error frames, then a top-up of empty bins and a fixed
//      sequence of rare messages and packets, so no bin or C6 count depends on the seed
//   B  minimum inter-frame gap, packets of 19-byte Deletes
//   C  one asset's best bid flips far above the pool on every message, with a resting ask, so
//      the engine fires on most updates whatever phases A and B left behind (ENGINE_RATE_LIMIT
//      is 0 and the risk refill is fast, to make a real order burst). If phase A's bad frames
//      caught no order, phase C packets with a bad FCS follow until one does
//   D  after the drain. A burst that fills the order queue, one with the token bucket forced
//      empty, then the kill switch is pressed and released, and a last burst must make no order
//      and no frame, because the gateway keeps the kill latched
//   R  restarts in the middle of traffic, by the reset key (alone or with the kill key held)
//      and by the RX clock stopping. No coverage is sampled here
//
// Checks (each compare adds to the check count)
//   P1 top of book, F1 to F9 egress frames and portfolio, I1 to I4 per-cycle rules, C1 to C7
//   overflow and coverage, B1 to B4 bad frames, S0 to S11 the directed fills, D1 and D2 the
//   kill switch. R1 to R5 the chip after each restart (released, memories and counters clear,
//   LED2, portfolio), R6 and R7 orders and monitors after the last restart. While trading is
//   off no order frame may leave.
//   The check messages say what each one tests.
//
// Coverage of the decision path (cg_dec, cg_gate, cg_pos) is sampled from the engine, the
// gateway and the portfolio. Bins that random traffic cannot reach are built in phases S and D.
//
// The driver and I1 run on the 125 MHz RX clock, the TX monitor on rgmii_tx_clk, the rest on
// core_clk. Runs phases S to D, the end-of-run checks, then phase R. Watchdog at 200 ms.
// See TODO.md, "Bigger order book and engine".
//==============================================================================

`timescale 1ns/1ps

module commontrader_crv_tb
  import ct_pkg::*;
  import ct_tb_pkg::*;
;

  // Knobs, each can be set with a plusarg
  int unsigned SEED        = 32'hBEEF0001;
  int unsigned N_PKT_A     = 80;  // phase A packets
  int unsigned N_PKT_B     = 20;  // phase B packets
  int unsigned N_PKT_C     = 30;  // phase C packets
  int unsigned ERR_PCT     = 20;  // percent of phase A packets that are error frames
  int unsigned REPLACE_PCT = 10;  // weight of Replace among the message types
  int unsigned STALE_REFS  = 1;   // 1 targets orders evicted from the book
  int unsigned SHARED_PCT  = 20;  // percent of Adds that join a live order's price
  int unsigned N_RST       = 8;   // restarts of phase R
  int plusarg_found;  // return of $value$plusargs, which the bench does not need

  localparam int      REF_POOL    = 1024;   // references 1 to REF_POOL-1, the parser table's depth
  localparam int      PRICE_TICKS = 20;     // more than NUM_LEVELS, so books can fill and evict
  localparam int      PRICE_BASE  = 2000;   // lowest price of the pool
  localparam int      PRICE_STEP  = 350;    // distance between pool prices
  localparam int      MIN_IFG     = 12;     // Ethernet minimum gap, in RGMII byte times
  localparam realtime SETTLE_NS   = 320.0;  // last byte until the book is committed

  // Directed traffic of phases S and D. Prices keep price times quantity under the value cap,
  // except for the value asset where the cap is the point.
  localparam int                 WALK_ASSET        = 1;                 // asset whose position walks through zero
  localparam int                 VALUE_ASSET       = 2;                 // asset that gets orders over the value cap
  localparam int                 FLIP_ASSET        = 1;                 // asset of the phase D bursts
  localparam int                 WALK_STEPS        = 10;                // fills of the position walk
  localparam logic [PRICE_W-1:0] PRIME_PRICE       = PRICE_W'(4000);    // bid that sets the average, then goes
  localparam logic [QTY_W-1:0]   PRIME_QTY         = QTY_W'(20);        // shares of that bid
  localparam logic [PRICE_W-1:0] WALK_ASK_PRICE    = PRICE_W'(400);     // far below the average, so the engine buys
  localparam logic [PRICE_W-1:0] WALK_BID_PRICE    = PRICE_W'(9000);    // far above the average, so the engine sells
  localparam logic [PRICE_W-1:0] VALUE_PRIME_PRICE = PRICE_W'(60000);   // sets a high average
  localparam logic [PRICE_W-1:0] VALUE_ASK_PRICE   = PRICE_W'(12000);   // a full lot of it is over the cap
  localparam logic [PRICE_W-1:0] VALUE_BID_PRICE   = PRICE_W'(200000);  // a full lot of it is over the cap
  localparam logic [QTY_W-1:0]   VALUE_QTY         = QTY_W'(LOT_SIZE);  // the engine's largest order
  localparam logic [PRICE_W-1:0] FLIP_ASK_PRICE    = PRICE_W'(9000);    // keeps an ask in the book, so buys can fire
  localparam logic [QTY_W-1:0]   FLIP_ASK_QTY      = QTY_W'(100);       // shares of that ask
  localparam logic [PRICE_W-1:0] FLIP_BID_PRICE    = PRICE_W'(100000);  // lifts the mid far above its average
  localparam logic [QTY_W-1:0]   FLIP_QTY          = QTY_W'(8);         // few enough shares to stay under the cap
  localparam int                 FLIP_PAIRS        = 12;                // Add and Delete pairs in a burst
  localparam int                 DIRECTED_IFG      = 40;                // gap after a directed packet, in RX cycles
  localparam int                 FILL_WAIT_CYCLES  = 4000;              // core cycles to wait for a fill
  localparam int                 KILL_WAIT_NS      = 10_000;            // longer than the kill debounce of SIM_FAST_TIMERS

  localparam logic [3:0] LINK_STATUS_IDLE     = 4'hD;    // RXD between frames, link up at 1000 Mb/s
  localparam int         MAC_ADDR_BITS        = 96;      // bits of the two MAC addresses of a frame
  localparam int         DRAIN_QUIET_CYCLES   = 50;      // core cycles with no order to end a drain
  localparam int         DRAIN_TIMEOUT_CYCLES = 20_000;  // core cycles a drain waits for that

  // Phase R
  localparam int RESET_KEY_NS    = 10_000;   // reset key held, longer than its debounce
  localparam int RESET_WAIT_NS   = 100_000;  // longest wait for a reset to assert or release
  localparam int KEY_PACKETS_MAX = 60;       // packets sent while waiting for the reset key to act
  localparam int LINK_LOW_NS     = 20;       // RX clock stopped, then RX_CTL and RXD go low
  localparam int RESTART_SETTLE  = 10;       // core cycles after the resets release
  localparam int FIXED_RESTARTS  = 4;        // restarts that walk every kind
  localparam int RESTART_REFS    = 300;      // references for the traffic before a restart
  localparam int BOARD_PERIOD_NS = 5;        // period of sys_clk_p

  // The walk, one fill per step. A 1 in WALK_BUY buys and a 0 sells, WALK_QTY shares at a time.
  localparam bit WALK_BUY [WALK_STEPS] = '{1'b1, 1'b1, 1'b0, 1'b0, 1'b0, 1'b1, 1'b1, 1'b0, 1'b1, 1'b0};
  localparam int WALK_QTY [WALK_STEPS] = '{20, 20, 40, 20, 20, 40, 20, 100, 100, 20};

  // Phase C. The flip is far larger than the engine's threshold plus any inventory it can hold.
  localparam logic [PRICE_W-1:0] PHASE_C_BID_PRICE = PRICE_W'(19000);  // PHASE_C_QTY of it stays under the value cap
  localparam logic [QTY_W-1:0]   PHASE_C_QTY       = QTY_W'(50);       // shares of each flipping bid
  localparam logic [PRICE_W-1:0] PHASE_C_ASK_PRICE = PRICE_W'(9000);   // a full lot of it stays under the value cap
  localparam logic [QTY_W-1:0]   PHASE_C_ASK_QTY   = QTY_W'(100);      // shares of the resting ask

  // A phase C packet has PHASE_C_PAIRS Adds and Deletes, which flip the best bid between
  // PHASE_C_BID_PRICE and PHASE_C_TOP_PRICE. Up to BAD_DROP_TRIES bad ones may follow phase C.
  localparam logic [PRICE_W-1:0] PHASE_C_TOP_PRICE = PHASE_C_BID_PRICE + PRICE_W'(PRICE_STEP);
  localparam int                 PHASE_C_PAIRS     = 4;
  localparam int                 PHASE_C_MESSAGES  = 2 * PHASE_C_PAIRS;
  localparam int                 BAD_DROP_TRIES    = 8;

  // Transaction types
  typedef enum int { M_ADD, M_DELETE, M_EXEC, M_CANCEL, M_REPLACE } itch_e;
  typedef enum int { R_PARTIAL, R_EXACT, R_OVER } reduce_e;  // how much an Execute or Cancel takes
  // Error frames of phase A (+ERR_PCT percent of packets). A filtered frame is not
  // applied to the model, so a leaking filter fails P1.
  typedef enum int {
    E_NONE,       // good frame
    E_FCS,        // bad FCS, messages reach the book and frame_bad drops the orders
    E_UDP_CSUM,   // bad UDP checksum, handled like E_FCS
    E_PORT,       // UDP destination port 50002, dropped by the parser filter
    E_ETHERTYPE,  // EtherType 0x86DD, dropped by the RX MAC filter
    E_PROTO       // IPv4 protocol 6, dropped by the parser filter
  } err_e;
  typedef enum int { IFG_MIN, IFG_SHORT, IFG_LONG } ifg_e;
  typedef enum int { PH_S, PH_A, PH_B, PH_C, PH_D, PH_R } phase_e;

  // How phase R restarts the chip
  typedef enum int {
    RESTART_KEY,        // reset key during traffic
    RESTART_LINK,       // the RX clock stops during traffic
    RESTART_LINK_IDLE,  // the RX clock stops before any packet since the last restart
    RESTART_KEY_KILL    // reset key during traffic with the kill key held
  } restart_e;

  // The first restarts of every run, so each kind comes up
  localparam restart_e FIRST_RESTARTS [FIXED_RESTARTS] =
    '{RESTART_KEY, RESTART_LINK_IDLE, RESTART_LINK, RESTART_KEY_KILL};

  // Strategy decision of one engine evaluation. A buy wins if both flags are set, as in the engine.
  typedef enum int { D_BUY, D_SELL, D_NONE } dec_e;

  // What became of an order at the gateway. See the monitor for the order of precedence.
  typedef enum int {
    G_PASS,   // passed every check and went into the order queue
    G_VALUE,  // price times quantity above the value cap
    G_RATE,   // token bucket empty
    G_KILL,   // kill switch latched
    G_QFULL,  // approved, but the order queue was full
    G_BAD     // dropped because its frame was bad, queued or not
  } gate_e;

  // Net position of an asset crossing zero, or leaving or reaching it, in one fill
  typedef enum int {
    PC_FLAT_LONG,   // flat to long
    PC_FLAT_SHORT,  // flat to short
    PC_LONG_FLAT,   // long to flat
    PC_SHORT_FLAT,  // short to flat
    PC_LONG_SHORT,  // long to short in one fill
    PC_SHORT_LONG   // short to long in one fill
  } pos_e;

  // Type, reduce size, side and asset of one message
  class msg_kind;
    int unsigned      w_replace = 0;  // weight of Replace, set before randomize()
    int unsigned      w_add     = 0;  // weight of Add, set before randomize()
    rand itch_e       t;
    rand reduce_e     how;
    rand bit          side;
    rand int unsigned asset;
    rand bit          worst;          // on a full book, add below the last level
    constraint c_t   { t dist { M_ADD := w_add, M_DELETE := 15, M_EXEC := 15,
                                M_CANCEL := 10, M_REPLACE := w_replace }; }
    constraint c_how { how dist { R_PARTIAL := 60, R_EXACT := 30, R_OVER := 10 }; }
    constraint c_w   { worst dist { 1 := 10, 0 := 90 }; }

    // Asset 0 gets 40 percent of the Adds so its books fill up and evict
    constraint c_a   { asset dist { 0 := 40, [1:NUM_ASSETS-1] :/ 60 }; }
  endclass

  // New price shared with a live order, or a fresh one
  class shared_kind;
    int unsigned pct = 20;  // set before randomize()
    rand bit     shared;
    constraint c_sh { shared dist { 1 := pct, 0 := 100 - pct }; }
  endclass

  // Which live order or price, and the share count of an Add
  class pick_body;
    int                    n_pick;  // candidates, set before randomize()
    rand int unsigned      pick;
    rand logic [QTY_W-1:0] shares;
    constraint c_pick { (n_pick >  0) -> pick < n_pick;
                        (n_pick == 0) -> pick == 0; }
    constraint c_sh   { shares inside {[20:400]}; }
  endclass

  // Share count of an Execute or Cancel, given the order's shares
  class reduce_amt;
    reduce_e               how;
    logic [QTY_W-1:0]      cur;  // the order's shares, set before randomize()
    rand logic [QTY_W-1:0] taken;
    constraint c_taken {
      (how == R_PARTIAL && cur > 1)  -> taken inside {[1:cur-1]};
      (how == R_EXACT || cur <= 1)   -> taken == cur;
      (how == R_OVER  && cur > 1)    -> taken inside {[cur+1:cur+200]};
    }
  endclass

  // Whether a packet is an error frame, and its gap class
  class pkt_kind;
    int unsigned err_pct = 20;  // set before randomize()
    int unsigned w_min   = 0;   // weight of the minimum gap, set before randomize()
    int unsigned w_long  = 0;   // weight of a long gap, set before randomize()
    rand bit     is_err;
    rand ifg_e   ifg_kind;
    constraint c_err { is_err dist { 1 := err_pct, 0 := 100 - err_pct }; }
    constraint c_ifg { ifg_kind dist { IFG_MIN := w_min, IFG_SHORT := 30, IFG_LONG := w_long }; }
  endclass

  // Which error, randomised only for error frames. randc walks every type
  // before repeating one, so five error frames cover all five.
  class err_pick;
    randc err_e err;
    constraint c_err { err != E_NONE; }
  endclass

  // Message count and exact gap of a packet, given its gap class
  class pkt_body;
    ifg_e             ifg_kind;          // set before randomize()
    int               nmsg_lo, nmsg_hi;  // set before randomize()
    rand int unsigned ifg;
    rand int unsigned nmsg;
    constraint c_ifg  { (ifg_kind == IFG_MIN)   -> ifg == MIN_IFG;
                        (ifg_kind == IFG_SHORT) -> ifg inside {[MIN_IFG+1:40]};
                        (ifg_kind == IFG_LONG)  -> ifg inside {[41:200]}; }
    constraint c_nmsg { nmsg inside {[nmsg_lo:nmsg_hi]}; }
  endclass

  // Traffic weights of one seed. The ranges use dist, because the Verilator solver does not pick
  // evenly from an inside range.
  class seed_knobs;
    rand int unsigned err_pct;       // percent of phase A packets that are error frames
    rand int unsigned replace_pct;   // weight of Replace
    rand int unsigned shared_pct;    // percent of Adds that join a live order's price
    rand int unsigned add_weight;    // weight of Add
    rand int unsigned gap_min_w;     // weight of the minimum gap
    rand int unsigned gap_long_w;    // weight of a long gap
    rand int unsigned max_messages;  // most messages of a phase A packet
    constraint c_err     { err_pct      dist { [5:50]  :/ 1 }; }
    constraint c_replace { replace_pct  dist { [2:30]  :/ 1 }; }
    constraint c_shared  { shared_pct   dist { [5:60]  :/ 1 }; }
    constraint c_add     { add_weight   dist { [35:65] :/ 1 }; }
    constraint c_min     { gap_min_w    dist { [20:60] :/ 1 }; }
    constraint c_long    { gap_long_w   dist { [10:50] :/ 1 }; }
    constraint c_nmsg    { max_messages dist { [4:12]  :/ 1 }; }
  endclass

  // The bad bit of an E_FCS frame, in a MAC address after the CRC was computed, or in the FCS
  class fcs_error;
    rand bit          in_address;
    rand int unsigned bit_index;  // bit of the two MAC addresses
    rand logic [31:0] fcs_mask;   // bits flipped in the FCS
    constraint c_where { in_address dist { 0 := 1, 1 := 1 }; }
    constraint c_bit   { bit_index dist { [0:MAC_ADDR_BITS-1] :/ 1 }; }
    constraint c_mask  { fcs_mask dist { [32'h0000_0001:32'hFFFF_FFFF] :/ 1 }; }
  endclass

  // What one restart of phase R does
  class restart_kind;
    rand restart_e    kind;           // used after the fixed restarts
    rand bit          cut;            // RESTART_LINK stops inside a packet, else after one
    rand int unsigned cut_pick;       // picks the byte the cut packet stops after
    rand int unsigned key_delay_ns;   // from the start of the key traffic to the press
    rand int unsigned link_delay_ns;  // from a whole packet to the stop of the clock
    rand int unsigned down_ns;        // clock stays stopped after the reset
    constraint c_kind { kind dist { RESTART_KEY := 1, RESTART_LINK := 1,
                                    RESTART_LINK_IDLE := 1, RESTART_KEY_KILL := 1 }; }
    constraint c_cut  { cut dist { 0 := 1, 1 := 1 }; }
    constraint c_pick { cut_pick dist { [0:65535] :/ 1 }; }
    constraint c_key  { key_delay_ns  dist { [0:3000]    :/ 1 }; }
    constraint c_link { link_delay_ns dist { [0:3000]    :/ 1 }; }
    constraint c_down { down_ns       dist { [1000:4000] :/ 1 }; }
  endclass

  // One burst of phase R, and one of its packets
  class burst_kind;
    int unsigned     max_messages = 1;  // set before randomize()
    rand int unsigned n_packets;
    rand bit          flip;             // a flip packet, else a random one
    rand bit          is_err;           // of a random packet
    rand int unsigned nmsg;
    rand int unsigned ifg;
    constraint c_n    { n_packets dist { [3:8] :/ 1 }; }
    constraint c_flip { flip dist { 0 := 1, 1 := 1 }; }
    constraint c_nmsg { nmsg dist { [1:max_messages] :/ 1 }; }
    constraint c_ifg  { ifg dist { [MIN_IFG:200] :/ 1 }; }
    constraint c_err  { is_err dist { 1 := 20, 0 := 80 }; }
  endclass

  // Clocks and reset
  logic sys_clk_p;
  logic sys_clk_n;
  logic sys_rst_n;
  logic rgmii_rx_clk;

  initial sys_clk_p = 1'b0;
  always #2.5 sys_clk_p = ~sys_clk_p;  // 200 MHz differential clock
  assign sys_clk_n = ~sys_clk_p;

  initial rgmii_rx_clk = 1'b0;

  bit rx_clock_on = 1'b1;  // cleared by phase R to drop the link

  always #4 begin  // 125 MHz
    if (rx_clock_on) begin
      rgmii_rx_clk = ~rgmii_rx_clk;
    end
  end

  // DUT and the signals around it
  logic [3:0]  rgmii_rxd;
  logic        rgmii_rx_ctl;
  logic        rgmii_tx_clk;
  logic [3:0]  rgmii_txd;
  logic        rgmii_tx_ctl;
  logic        hw_kill_switch_n;  // active low, the board key idles high
  logic [15:0] order_drop_count;
  logic        tx_fifo_overflow;
  logic        ts_wrapped;

  logic eth_phy_rst_n;
  logic led_heartbeat_n;
  logic led_kill_n;
  logic led_drop_n;
  logic led_overflow_n;

  commontrader_top #(
    .ENGINE_RATE_LIMIT(0),
    .RISK_RATE_PERIOD(64),  // fast refill, so phase C makes an order burst
    .SIM_FAST_TIMERS(1'b1)  // us-scale reset timers, clk_rst_gen_tb covers the real ones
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
    .led_overflow_n   (led_overflow_n),
    .led_rx_bad       ()
  );

  assign order_drop_count = dut.order_drop_count;
  assign tx_fifo_overflow = dut.tx_fifo_overflow;
  assign ts_wrapped       = dut.ts_wrapped;

  // Continuous invariant monitors. They only count, and the main process reads the counts.
  int inv_rx_stall   = 0;  // I1 cycles the RX CDC FIFO back-pressured the RX MAC
  int inv_book_stall = 0;  // I2 cycles beyond 9 that upd_tvalid waited
  int stall_run      = 0;  // current run of cycles upd_tvalid waits
  int stall_max      = 0;  // longest run
  int inv_upd_busy   = 0;  // I3 tob_updated while the book is busy
  int inv_x_seen     = 0;  // I4 X on the telemetry or top-of-book buses

  always @(negedge rgmii_rx_clk) begin
    if (sys_rst_n && dut.mac_tvalid && !dut.rx_fifo_wr_ready) begin
      inv_rx_stall++;
    end
  end

  always @(negedge dut.core_clk) begin
    if (dut.core_rst_n) begin
      if (dut.upd_tvalid && !dut.upd_tready) begin
        stall_run++;
        if (stall_run > stall_max) begin
          stall_max = stall_run;
        end
        if (stall_run > 9) begin
          inv_book_stall++;
        end
      end else begin
        stall_run = 0;
      end

      // A top-of-book strobe while that book is mid-update would let the engine sample a torn top
      for (int a = 0; a < NUM_ASSETS; a++) begin
        if (dut.tob_updated[a] && dut.book_busy[a]) begin
          inv_upd_busy++;
        end
      end

      if ((^order_drop_count === 1'bx) || (^{tx_fifo_overflow, ts_wrapped} === 1'bx)) begin
        inv_x_seen++;
      end
      for (int a = 0; a < NUM_ASSETS; a++) begin
        if ((^dut.tob_bid_price[a] === 1'bx) || (^dut.tob_ask_price[a] === 1'bx)) begin
          inv_x_seen++;
        end
      end
    end else begin
      stall_run = 0;  // a reset ends the wait
    end
  end

  // B1 to B3. Bad-frame monitor, independent of the gateway's drop logic. An order at the
  // TX Generator carrying the stamp of an update from a bad frame fails B1.
  localparam int BAD_STAMP_AGE = 20_000;  // cycles a bad stamp counts, because timestamps wrap

  int pend_stamp [$];         // stamps of updates since the last verdict pulse
  int bad_stamp  [$];         // stamps from bad frames
  int bad_cycle  [$];         // cycle number each bad stamp was recorded
  int mon_cycle         = 0;
  int n_frame_bad_seen  = 0;
  int n_frame_good_seen = 0;
  int n_bad_leak        = 0;  // orders at the TX Generator from a bad frame

  always @(negedge dut.core_clk) begin
    if (dut.core_rst_n) begin
      book_update_t bu;
      trade_t       tr;
      mon_cycle++;
      if (dut.upd_tvalid && dut.upd_tready) begin
        bu = dut.upd_tdata;
        pend_stamp.push_back(int'(bu.timestamp));
      end
      if (dut.frame_bad) begin
        n_frame_bad_seen++;
        foreach (pend_stamp[i]) begin
          bad_stamp.push_back(pend_stamp[i]);
          bad_cycle.push_back(mon_cycle);
        end
        pend_stamp = {};
      end else if (dut.frame_good) begin
        n_frame_good_seen++;
        pend_stamp = {};
      end
      while (bad_cycle.size() > 0 && mon_cycle - bad_cycle[0] > BAD_STAMP_AGE) begin
        void'(bad_stamp.pop_front());
        void'(bad_cycle.pop_front());
      end
      if (dut.tx_tvalid && dut.trade_tready) begin
        tr = dut.tx_tdata;
        foreach (bad_stamp[i]) begin
          if (bad_stamp[i] == int'(tr.timestamp)) begin
            n_bad_leak++;
            $display("  [FAIL] B1 order with timestamp %0d reached the TX Generator, from a bad frame (%0d cycles ago)",
                     tr.timestamp, mon_cycle - bad_cycle[i]);
            break;
          end
        end
      end
    end
  end

  // Reference model of the parser's order table, one entry per order reference
  bit                 order_live   [REF_POOL];
  int                 order_asset  [REF_POOL];
  bit                 order_side   [REF_POOL];
  logic [PRICE_W-1:0] order_price  [REF_POOL];
  logic [QTY_W-1:0]   order_shares [REF_POOL];

  int free_refs [$];  // dead references, oldest first
  int live_refs [$];  // live references, unordered

  ref_book ref_books [NUM_ASSETS][2];  // price-level book of each asset and side

  // Counters for the C5 and C6 checks
  int unsigned n_miss = 0;  // reduces for a price not in the book
  int unsigned n_kept = 0;  // order died and its shared level stayed
  int unsigned n_over = 0;  // Execute or Cancel of more than the remaining shares
  int unsigned n_agg  = 0;  // Adds that joined an existing level

  // Next dead reference, 0 if there is none
  function automatic int alloc_ref();
    if (free_refs.size() == 0) begin
      return 0;
    end
    return free_refs.pop_front();
  endfunction

  function automatic void ref_born(int r, int a, bit s,
                                   logic [PRICE_W-1:0] tick_price, logic [QTY_W-1:0] sh);
    order_live[r]   = 1'b1;
    order_asset[r]  = a;
    order_side[r]   = s;
    order_price[r]  = tick_price;
    order_shares[r] = sh;
    live_refs.push_back(r);
  endfunction

  function automatic void ref_died(int r);
    order_live[r] = 1'b0;
    for (int i = 0; i < live_refs.size(); i++) begin
      if (live_refs[i] == r) begin
        live_refs[i] = live_refs[live_refs.size()-1];
        void'(live_refs.pop_back());
        break;
      end
    end
    free_refs.push_back(r);
  endfunction

  // Reduce a live order by min(n, its remaining shares) at its price and update the order
  // table. The book subtracts by price, whatever order created the level.
  function automatic book_out_e reduce_order(int r, logic [QTY_W-1:0] n);
    logic [QTY_W-1:0] q;
    int               idx;
    book_out_e        b;
    q = (n > order_shares[r]) ? order_shares[r] : n;
    b = ref_books[order_asset[r]][order_side[r]].reduce(order_price[r], q, idx);
    if (n > order_shares[r]) begin
      n_over++;
    end
    if (b == OP_MISS) begin
      n_miss++;
    end
    if (q == order_shares[r]) begin
      if (b == MOD_HIT) begin
        n_kept++;
      end
      ref_died(r);
    end else begin
      order_shares[r] = order_shares[r] - q;
    end
    return b;
  endfunction

  // Prices of live orders on asset a and side s whose level is still in the book
  function automatic void shared_prices(int a, bit s, output logic [PRICE_W-1:0] p[$]);
    p = {};
    foreach (live_refs[i]) begin
      if (order_asset[live_refs[i]] == a && order_side[live_refs[i]] == s &&
          ref_books[a][s].has(order_price[live_refs[i]])) begin
        p.push_back(order_price[live_refs[i]]);
      end
    end
  endfunction

  // Live orders that may be targeted. With STALE_REFS off, only those whose level is in the book.
  function automatic void targets(output int t[$]);
    t = {};
    foreach (live_refs[i]) begin
      int r;
      r = live_refs[i];
      if (STALE_REFS != 0 || ref_books[order_asset[r]][order_side[r]].has(order_price[r])) begin
        t.push_back(r);
      end
    end
  endfunction

  // Prices from the pool with no level in the book on asset a and side s. A stale order
  // may still hold one of them, and a new Add re-creates the level.
  function automatic void free_prices(int a, bit s, output logic [PRICE_W-1:0] p[$]);
    p = {};
    for (int i = 0; i < PRICE_TICKS; i++) begin
      logic [PRICE_W-1:0] tick_price;
      tick_price = PRICE_W'(PRICE_BASE + PRICE_STEP * i);
      if (!ref_books[a][s].has(tick_price)) begin
        p.push_back(tick_price);
      end
    end
  endfunction

  // Coverage of the random messages applied to the model, and of the packets sent
  covergroup cg_msg with function sample(itch_e t, reduce_e how, bit side, int asset,
                                         int depth, book_out_e out);
    option.per_instance = 1;
    cp_type   : coverpoint t {
      bins add    = {M_ADD};
      bins del    = {M_DELETE};
      bins exec   = {M_EXEC};
      bins cancel = {M_CANCEL};
    }
    cp_repl   : coverpoint t {
      bins replace = {M_REPLACE};
    }
    cp_reduce : coverpoint how iff (t == M_EXEC || t == M_CANCEL);
    cp_side   : coverpoint side {
      bins bid = {SIDE_BID};
      bins ask = {SIDE_ASK};
    }
    cp_asset  : coverpoint asset {
      bins a[] = {[0:NUM_ASSETS-1]};
    }

    // Depth of the target book before the message
    cp_depth  : coverpoint depth {
      bins empty   = {0};
      bins shallow = {[1:7]};
      bins deep    = {[8:NUM_LEVELS-1]};
      bins full    = {NUM_LEVELS};
    }

    // What the book did. The REDUCE beat of a Replace is not sampled here.
    cp_out    : coverpoint out {
      bins add_new   = {ADD_NEW};
      bins add_evict = {ADD_EVICT};
      bins add_drop  = {ADD_DROP};
      bins modify    = {MOD_HIT};
      bins remove    = {DEL_HIT};
    }

    // Weight 0 keeps them out of the total, and C4 checks them only when their knob is on
    cp_agg    : coverpoint out {
      option.weight = 0;
      bins add_agg = {ADD_AGG};
    }
    cp_miss   : coverpoint out {
      option.weight = 0;
      bins miss = {OP_MISS};
    }
    x_type_depth : cross cp_type, cp_depth {
      // Only a stale order can target an empty book, so the bin is not required
      ignore_bins no_target = binsof(cp_type) intersect {M_DELETE, M_EXEC, M_CANCEL} &&
                              binsof(cp_depth.empty);
    }
    x_reduce_side : cross cp_reduce, cp_side;
  endgroup

  covergroup cg_pkt with function sample(phase_e ph, err_e err, int nmsg, int ifg);
    option.per_instance = 1;
    // Phase R samples nothing. The bins are listed, since xsim makes no automatic bins for a
    // coverpoint that has an ignore_bins.
    cp_phase : coverpoint ph {
      bins directed = {PH_S};
      bins mixed    = {PH_A};
      bins min_gap  = {PH_B};
      bins flips    = {PH_C};
      bins drained  = {PH_D};
    }
    cp_err   : coverpoint err;
    cp_nmsg  : coverpoint nmsg {
      bins one   = {1};
      bins few   = {[2:4]};
      bins many  = {[5:8]};
      bins dense = {[9:16]};
    }
    cp_ifg   : coverpoint ifg {
      bins minimum   = {MIN_IFG};
      bins short_gap = {[MIN_IFG+1:40]};
      bins long_gap  = {[41:200]};
    }
    x_phase_ifg : cross cp_phase, cp_ifg {
      // Phases B, C and D always run at the minimum gap
      ignore_bins fixed_gap = binsof(cp_phase) intersect {PH_B, PH_C, PH_D} &&
                              !binsof(cp_ifg.minimum);

      // Phase S always runs at DIRECTED_IFG, a short gap
      ignore_bins directed_gap = binsof(cp_phase) intersect {PH_S} &&
                                 !binsof(cp_ifg.short_gap);
    }
  endgroup

  // What the chip decided. The engine's decision with the inventory it used, what the gateway
  // did with each order, and each fill that moves a net position through zero.
  covergroup cg_dec with function sample(dec_e dec, int inv_sign);
    option.per_instance = 1;

    // No bin for the cooldown, which this bench turns off. alpha_engine C1 to C5 cover it.
    cp_dec : coverpoint dec {
      bins buy  = {D_BUY};
      bins sell = {D_SELL};
      bins none = {D_NONE};
    }
    cp_inv : coverpoint inv_sign {
      bins short_inv = {-1};
      bins flat_inv  = {0};
      bins long_inv  = {1};
    }
    x_dec_inv : cross cp_dec, cp_inv {
      // The inventory only matters for an order
      ignore_bins no_order = binsof(cp_dec.none);
    }
  endgroup

  covergroup cg_gate with function sample(gate_e gate, bit is_buy);
    option.per_instance = 1;

    // No bin for max quantity or blacklist. Neither can fail in this build, which C7 checks.
    // risk_gateway TEST 2 and TEST 9 cover both rejects.
    cp_gate : coverpoint gate {
      bins passed     = {G_PASS};
      bins value      = {G_VALUE};
      bins rate       = {G_RATE};
      bins kill       = {G_KILL};
      bins queue_full = {G_QFULL};
      bins bad_frame  = {G_BAD};
    }

    // The queue does not keep the side of an order it drops for a bad frame
    cp_side : coverpoint is_buy iff (gate != G_BAD) {
      bins sell_side = {1'b0};
      bins buy_side  = {1'b1};
    }
    x_side_gate : cross cp_side, cp_gate {
      ignore_bins no_side = binsof(cp_gate.bad_frame);
    }
  endgroup

  covergroup cg_pos with function sample(pos_e change);
    option.per_instance = 1;
    cp_change : coverpoint change;
  endgroup

  cg_msg  cov_msg  = new();
  cg_pkt  cov_pkt  = new();
  cg_dec  cov_dec  = new();
  cg_gate cov_gate = new();
  cg_pos  cov_pos  = new();

  // Hits per bin of x_type_depth (type add, delete, exec, cancel by depth empty, shallow,
  // deep, full), so the generator can aim at the bins still empty
  int x_hit [4][4];

  // Directed top-up. While topup_type >= 0, gen_message builds only that message type.
  int topup_type  = -1;    // itch_e to build, -1 when off
  int topup_asset = -1;    // asset of the target book, -1 for any
  int topup_bin   = -1;    // depth bin of the target book, -1 for any
  bit topup_side  = 1'b0;  // side of the target book

  function automatic int depth_bin(int depth);
    return (depth == 0) ? 0 : (depth < 8) ? 1 : (depth < NUM_LEVELS) ? 2 : 3;
  endfunction

  int out_hit [book_out_e];  // hits per book outcome of an Add
  bit topup_worst = 1'b0;    // top-up Add below the last level of a full book

  function automatic void x_note(itch_e t, int depth, book_out_e bo);
    if (t != M_REPLACE) begin
      x_hit[int'(t)][depth_bin(depth)]++;
    end
    if (t == M_ADD) begin
      out_hit[bo]++;
    end
  endfunction

  // Packet builder. Host 192.168.0.2 to FPGA 192.168.0.1, UDP port 50001 (parser packet filter).
  localparam logic [31:0] SRC_IP   = HOST_IP;
  localparam logic [31:0] DST_IP   = FPGA_IP;
  localparam logic [15:0] SRC_PORT = 16'd1234;
  localparam logic [15:0] DST_PORT = 16'd50001;

  logic [7:0] pkt [0:2047];  // IP packet under construction, from the IPv4 header
  int         pkt_len;       // bytes in pkt

  task automatic put8(input logic [7:0] v);
    pkt[pkt_len] = v;
    pkt_len++;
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

  // IPv4 and UDP headers and the packet header, with the lengths and counts left for finalize_packet
  task automatic build_encap();
    pkt_len = 0;
    put8(8'h45);      // IPv4, 20-byte header
    put8(8'h00);      // type of service
    put16(16'd0);     // total length, patched by finalize_packet
    put16(16'd0);     // identification
    put16(16'h4000);  // flags, don't fragment
    put8(8'd64);      // TTL
    put8(8'd17);      // protocol, UDP
    put16(16'd0);     // header checksum
    put32(SRC_IP);
    put32(DST_IP);
    put16(SRC_PORT);
    put16(DST_PORT);
    put16(16'd0);     // UDP length, patched by finalize_packet
    put16(16'd0);     // UDP checksum, patched by finalize_packet
    for (int i = 0; i < 10; i++) begin
      put8(8'h20);    // session
    end
    put64(64'd1);     // sequence number
    put16(16'd0);     // message count, patched by finalize_packet
  endtask

  task automatic itch_add(input int locate, input int rf, input bit side,
                          input logic [31:0] shares, input logic [31:0] price);
    put16(16'd36);  // message length
    put8("A");
    put16(16'(locate));
    put16(16'd0);
    put48(48'd0);
    put64(64'(rf));
    put8(side == SIDE_BID ? "B" : "S");
    put32(shares);
    put64(64'h4141414120202020);
    put32(price);
  endtask

  task automatic itch_delete(input int locate, input int rf);
    put16(16'd19);  // message length
    put8("D");
    put16(16'(locate));
    put16(16'd0);
    put48(48'd0);
    put64(64'(rf));
  endtask

  task automatic itch_exec(input int locate, input int rf, input logic [31:0] sh);
    put16(16'd31);  // message length
    put8("E");
    put16(16'(locate));
    put16(16'd0);
    put48(48'd0);
    put64(64'(rf));
    put32(sh);
    put64(64'd0);
  endtask

  task automatic itch_cancel(input int locate, input int rf, input logic [31:0] sh);
    put16(16'd23);  // message length
    put8("X");
    put16(16'(locate));
    put16(16'd0);
    put48(48'd0);
    put64(64'(rf));
    put32(sh);
  endtask

  task automatic itch_replace(input int locate, input int orf, input int nrf,
                              input logic [31:0] sh, input logic [31:0] tick_price);
    put16(16'd35);  // message length
    put8("U");
    put16(16'(locate));
    put16(16'd0);
    put48(48'd0);
    put64(64'(orf));
    put64(64'(nrf));
    put32(sh);
    put32(tick_price);
  endtask

  // Patch the lengths, the message count and the UDP checksum, and apply the IP and UDP errors
  task automatic finalize_packet(input int nmsg, input err_e err);
    int unsigned sum;
    int          udp_l;
    logic [15:0] csum;
    logic [7:0]  hi, lo;

    pkt[46] = 8'(nmsg >> 8);
    pkt[47] = 8'(nmsg);
    pkt[2]  = 8'(pkt_len >> 8);
    pkt[3]  = 8'(pkt_len);
    udp_l   = pkt_len - 20;
    pkt[24] = 8'(udp_l >> 8);
    pkt[25] = 8'(udp_l);
    pkt[26] = 8'h00;
    pkt[27] = 8'h00;
    if (err == E_PORT) begin
      pkt[22] = 8'(16'(DST_PORT + 1) >> 8);
      pkt[23] = 8'(DST_PORT + 1);
    end

    // UDP checksum over the pseudo header, the UDP header and the payload
    sum  = 0;
    sum += 32'(SRC_IP[31:16]);
    sum += 32'(SRC_IP[15:0]);
    sum += 32'(DST_IP[31:16]);
    sum += 32'(DST_IP[15:0]);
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
    if (csum == 16'h0000) begin
      csum = 16'hFFFF;
    end
    if (err == E_UDP_CSUM) begin
      csum = csum ^ 16'h0101;  // still non-zero, because 0 would mean no checksum
      if (csum == 16'h0000) begin
        csum = 16'h0202;
      end
    end
    pkt[26] = csum[15:8];
    pkt[27] = csum[7:0];
    if (err == E_PROTO) begin
      pkt[9] = 8'd6;  // IPv4 protocol 6, TCP
    end
  endtask

  // RGMII driver. Nibbles change mid-phase, never on the clock edge.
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

  realtime    t_last_byte;
  int         max_frame_bytes = 0;      // longest frame sent on the wire, for the F6 bound
  lat_tracker lat             = new();  // F7 latency bound from each order's own frame
  realtime    t_first_byte;

  // F1 and F8. Each accepted order, compared with its frame at the pins
  order_scoreboard orders = new(longint'(INITIAL_CASH));

  // F7. Feeds lat_tracker and orders the gateway handshake every core clock
  always @(negedge dut.core_clk) begin
    if (dut.core_rst_n) begin
      lat.clk(dut.tx_tvalid, dut.trade_tready, $realtime);
      if (dut.tx_tvalid && dut.trade_tready) begin
        orders.accept(trade_t'(dut.tx_tdata), dut.tx_tuser, dut.timestamp_now);
      end
    end
  end

  fcs_error    fcs_gen;
  bit          cut_armed = 1'b0;  // the next packet stops part way, with RX_CTL left high
  int unsigned cut_pick  = 0;     // picks the byte it stops after

  // Send one frame with a gap after it. The frame carries pkt, with the faults of err.
  task automatic send_packet(input int ifg_cycles, input err_e err);
    logic [7:0]  frame [0:2047];
    int          frame_len;
    logic [31:0] crc;

    for (int i = 0; i < 6; i++) begin
      frame[i] = 8'hAA;  // destination MAC
    end
    for (int i = 6; i < 12; i++) begin
      frame[i] = 8'hBB;  // source MAC
    end
    if (err == E_ETHERTYPE) begin
      frame[12] = 8'h86;
      frame[13] = 8'hDD;
    end else begin
      frame[12] = 8'h08;
      frame[13] = 8'h00;
    end
    for (int i = 0; i < pkt_len; i++) begin
      frame[14 + i] = pkt[i];
    end
    frame_len = 14 + pkt_len;
    if (frame_len + 12 > max_frame_bytes) begin
      max_frame_bytes = frame_len + 12;  // plus preamble, SFD and FCS
    end

    crc = 32'hFFFF_FFFF;
    for (int i = 0; i < frame_len; i++) begin
      crc = crc32_byte(crc, frame[i]);
    end
    crc = ~crc;

    // Only MAC address bits or FCS bits, because the model applies the messages of this frame
    if (err == E_FCS) begin
      if (fcs_gen.randomize() == 0) begin
        $fatal(1, "fcs_error randomize() failed");
      end
      if (fcs_gen.in_address) begin
        frame[fcs_gen.bit_index / 8][fcs_gen.bit_index % 8] ^= 1'b1;
      end else begin
        crc = crc ^ fcs_gen.fcs_mask;
      end
    end

    t_first_byte = $realtime;
    for (int i = 0; i < 7; i++) begin
      send_byte(8'h55);
    end
    send_byte(8'hD5);
    if (cut_armed) begin
      cut_armed = 1'b0;
      for (int unsigned byte_idx = 0; byte_idx < 1 + cut_pick % frame_len; byte_idx++) begin
        send_byte(frame[byte_idx]);
      end
      return;
    end
    for (int i = 0; i < frame_len; i++) begin
      send_byte(frame[i]);
    end
    send_byte(crc[7:0]);
    send_byte(crc[15:8]);
    send_byte(crc[23:16]);
    send_byte(crc[31:24]);

    @(negedge rgmii_rx_clk);
    #2;
    rgmii_rx_ctl = 1'b0;
    rgmii_rxd    = LINK_STATUS_IDLE;
    t_last_byte  = $realtime;
    lat.frame(t_first_byte, t_last_byte);
    repeat (ifg_cycles) @(posedge rgmii_rx_clk);
  endtask

  // P1. Top-of-book checks, deferred so the next packet can go out at the minimum gap. Each
  // compares the model's top SETTLE_NS after the packet, before the next packet can change it.
  class tob_snap;
    realtime due;  // time to compare
    string   tag;  // names the packet in a failure
    lvl_t    bid [NUM_ASSETS];
    lvl_t    ask [NUM_ASSETS];
  endclass

  tob_snap tob_q [$];
  int      tob_mismatches = 0;
  bit      restarting     = 1'b0;  // a restart is under way, so the model and the chip differ
  bit      brought_up     = 1'b0;  // the first reset has released

  always @(negedge dut.core_rst_n) begin
    if (brought_up) begin
      restarting = 1'b1;
    end
  end

  function automatic void queue_tob_check(string tag);
    tob_snap s;
    if (restarting) begin
      return;
    end
    s     = new();
    s.due = t_last_byte + SETTLE_NS;
    s.tag = tag;
    for (int a = 0; a < NUM_ASSETS; a++) begin
      s.bid[a] = ref_books[a][SIDE_BID].level(0);
      s.ask[a] = ref_books[a][SIDE_ASK].level(0);
    end
    tob_q.push_back(s);
  endfunction

  initial begin : tob_checker
    tob_snap s;
    forever begin
      wait (tob_q.size() > 0);
      s = tob_q.pop_front();
      // The first falling core edge at or after the due time, long before the next packet
      // can reach the book
      while ($realtime < s.due) begin
        @(negedge dut.core_clk);
      end
      if (restarting) begin
        continue;
      end
      for (int a = 0; a < NUM_ASSETS; a++) begin
        checks++;
        if (dut.tob_bid_price[a] !== s.bid[a].level_price || dut.tob_bid_qty[a] !== s.bid[a].qty ||
            dut.tob_ask_price[a] !== s.ask[a].level_price || dut.tob_ask_qty[a] !== s.ask[a].qty) begin
          tob_mismatches++;
          errors++;
          $display("  [FAIL] P1 %s asset %0d ToB: got {%0d,%0d / %0d,%0d} expected {%0d,%0d / %0d,%0d}",
                   s.tag, a,
                   dut.tob_bid_price[a], dut.tob_bid_qty[a],
                   dut.tob_ask_price[a], dut.tob_ask_qty[a],
                   s.bid[a].level_price, s.bid[a].qty, s.ask[a].level_price, s.ask[a].qty);
        end
      end
    end
  end

  // F1 to F8. Egress frames, checked as the monitor delivers them.
  rgmii_tx_monitor u_txmon (
    .clk    (rgmii_tx_clk),
    .txd    (rgmii_txd),
    .tx_ctl (rgmii_tx_ctl)
  );

  int unsigned frames_checked = 0;
  int unsigned frame_defects  = 0;
  int unsigned n_cut_frames   = 0;  // order frames a restart cut short
  int unsigned frames_in [phase_e];  // frames checked per phase
  int unsigned lat_min        = 32'hFFFF_FFFF;
  int unsigned lat_max        = 0;
  int unsigned n_side_buy     = 0;
  int unsigned n_side_sell    = 0;
  phase_e      cur_phase      = PH_S;

  // F6 upper bound. An order waits for its frame's verdict, then for the TX Generator, so the
  // bound adds the wire time of the longest frame and the drain of a full order queue to LAT_MAX.
  localparam int LAT_QUEUE_TICKS = 8 * 207;  // a full order queue, one 920 ns OUCH frame each

  initial begin : egress_checker
    egress_frame fr;
    ouch_enter_t o;
    string       errs[$];
    int          lat_hi;
    string       lat_msg;
    string       order_msg;
    forever begin
      wait (u_txmon.frames.size() > 0);
      fr = u_txmon.frames.pop_front();

      // A reset in the last byte of a frame leaves the length right and shows as TX_ER
      if (restarting && (fr.b.size() < EGRESS_LEN || fr.error_bytes != 0)) begin
        n_cut_frames++;
        continue;
      end
      checks += check_egress_frame(fr, dut.DST_MAC, o, errs);
      if (errs.size() == 0) begin
        checks++;
        if (o.qty > LOT_SIZE) begin
          errs.push_back($sformatf("quantity %0d above LOT_SIZE %0d", o.qty, LOT_SIZE));
        end
        checks++;
        order_msg = orders.check(o);
        if (order_msg != "") begin
          errs.push_back(order_msg);
        end
        checks++;
        lat_hi = LAT_MAX + int'(real'(max_frame_bytes) * 8.0 / CORE_PERIOD_NS) + 1
                 + LAT_QUEUE_TICKS;
        if (int'(o.latency) < LAT_MIN || int'(o.latency) > lat_hi) begin
          errs.push_back($sformatf("latency %0d ticks outside [%0d, %0d]",
                                   o.latency, LAT_MIN, lat_hi));
        end
        checks++;
        lat_msg = lat.check(int'(o.latency));
        if (lat_msg != "") begin
          errs.push_back(lat_msg);
        end
        if (32'(o.latency) < lat_min) begin
          lat_min = 32'(o.latency);
        end
        if (32'(o.latency) > lat_max) begin
          lat_max = 32'(o.latency);
        end
        if (o.side == 8'h42) begin
          n_side_buy++;
        end else begin
          n_side_sell++;
        end
      end else begin
        lat.skip();
        orders.skip();
      end
      if (errs.size() != 0) begin
        errors++;
        frame_defects++;
        foreach (errs[i]) begin
          $display("  [FAIL] egress frame %0d: %s", frames_checked, errs[i]);
        end
      end
      frames_in[cur_phase]++;
      frames_checked++;
    end
  end

  // Decision path monitors, on core_clk. Each event is sampled once.
  int unsigned n_dec  [dec_e];           // engine evaluations per decision
  int unsigned n_gate [gate_e];          // orders per gateway result
  int unsigned n_pos  [pos_e];           // fills per position change
  int          prev_pos [NUM_ASSETS];    // net position of each asset a cycle ago
  int unsigned n_early           = 0;    // orders that failed max quantity or blacklist
  int          s1_inventory_sign = 0;    // inventory sign of the evaluation now in S1
  bit          kill_armed        = 1'b0; // set once the kill was pressed and released
  int unsigned n_tx_after_kill   = 0;    // cycles the gateway offered an order after that
  int unsigned n_engine_orders   = 0;    // orders the engine made

  function automatic int sign_of(int value);
    return (value < 0) ? -1 : (value > 0) ? 1 : 0;
  endfunction

  function automatic void note_gate(gate_e gate, bit is_buy);
    n_gate[gate]++;
    if (cur_phase != PH_R) begin
      cov_gate.sample(gate, is_buy);
    end
  endfunction

  function automatic void note_position(int old_pos, int new_pos);
    int   sign_old;
    int   sign_new;
    pos_e change;
    sign_old = sign_of(old_pos);
    sign_new = sign_of(new_pos);
    if (sign_old != sign_new) begin
      if (sign_old == 0) begin
        change = (sign_new > 0) ? PC_FLAT_LONG : PC_FLAT_SHORT;
      end else if (sign_new == 0) begin
        change = (sign_old > 0) ? PC_LONG_FLAT : PC_SHORT_FLAT;
      end else begin
        change = (sign_old > 0) ? PC_LONG_SHORT : PC_SHORT_LONG;
      end
      n_pos[change]++;
      if (cur_phase != PH_R) begin
        cov_pos.sample(change);
      end
    end
  endfunction

  always @(negedge dut.core_clk) begin
    if (dut.core_rst_n) begin
      dec_e dec;

      // Engine decision, once per evaluation at S2. Its inventory was taken a cycle earlier
      // at S1, so an evaluation entering S1 in this cycle cannot replace it.
      if (dut.u_alpha.s2_valid) begin
        dec = dut.u_alpha.s2_do_buy ? D_BUY : dut.u_alpha.s2_do_sell ? D_SELL : D_NONE;
        n_dec[dec]++;
        if (cur_phase != PH_R) begin
          cov_dec.sample(dec, s1_inventory_sign);
        end
      end
      if (dut.u_alpha.s1_valid) begin
        s1_inventory_sign = sign_of(int'(dut.u_alpha.s1_inventory));
      end

      // Gateway result, once per order at check stage 3. One rule picks the bin when an order
      // has several violations. The kill switch wins, then the value cap, then the rate limit,
      // because the first two do not depend on traffic. A full queue is the queue_drop case.
      if (dut.u_risk.tvalid[3]) begin
        if (dut.u_risk.kill_switch_violation) begin
          note_gate(G_KILL, dut.u_risk.tuser[3]);
        end else if (dut.u_risk.max_value_violation) begin
          note_gate(G_VALUE, dut.u_risk.tuser[3]);
        end else if (dut.u_risk.rate_limit_violation[3]) begin
          note_gate(G_RATE, dut.u_risk.tuser[3]);
        end else if (dut.u_risk.push && dut.u_risk.queue_full) begin
          note_gate(G_QFULL, dut.u_risk.tuser[3]);
        end else if (dut.u_risk.push_keep) begin
          note_gate(G_PASS, dut.u_risk.tuser[3]);
        end

        // Max quantity and blacklist cannot fail in this build. C7 checks that they never do.
        if (dut.u_risk.early_violation) begin
          n_early++;
        end
      end

      // Orders the gateway drops for a bad frame, queued ones and the late one. This is a
      // second event for an order that already passed into the queue.
      for (int unsigned drop = 0; drop < dut.u_risk.bad_q; drop++) begin
        note_gate(G_BAD, 1'b0);
      end

      if (kill_armed && dut.tx_tvalid) begin
        n_tx_after_kill++;
      end
      if (dut.order_tvalid) begin
        n_engine_orders++;
      end

      // Position changes, once per fill that moves an asset through zero
      for (int unsigned asset = 0; asset < NUM_ASSETS; asset++) begin
        note_position(prev_pos[asset], int'(dut.portfolio.assets[asset].net_position));
        prev_pos[asset] = int'(dut.portfolio.assets[asset].net_position);
      end
    end
  end

  // Stimulus generators, one object per class
  msg_kind    msg_gen;
  shared_kind shared_gen;
  pick_body   pick_gen;
  reduce_amt  reduce_gen;
  pkt_kind    pkt_kind_gen;
  err_pick    err_gen;
  pkt_body    pkt_body_gen;

  int unsigned n_type [itch_e];  // messages applied to the model, per type
  int unsigned n_err  [err_e];   // packets sent per error type

  // How gen_message picks the message type
  typedef enum int {
    MODE_MIX,  // a random type
    MODE_DEL,  // Deletes only
    MODE_ADD   // Adds only
  } mode_e;

  // Adds one message to the packet under construction. With apply 0, for a filtered frame,
  // the model is left as it is. emitted is 0 if no message could be built.
  task automatic gen_message(input bit apply, input mode_e mode, output bit emitted);
    itch_e              t;
    int                 a, r, nr, idx, depth;
    bit                 s;
    int                 target_refs[$];
    logic [PRICE_W-1:0] fp[$], shared_list[$];
    logic [PRICE_W-1:0] tick_price;
    logic [QTY_W-1:0]   sh;
    book_out_e          bo;
    bit                 use_shared;

    emitted = 1'b0;
    if (msg_gen.randomize() == 0) begin
      $fatal(1, "msg_kind randomize() failed");
    end
    t = (mode == MODE_DEL) ? M_DELETE : (mode == MODE_ADD) ? M_ADD : msg_gen.t;
    targets(target_refs);

    // Fill the books first, and with nothing to target make an Add
    if (mode == MODE_MIX && (live_refs.size() < 8 || target_refs.size() == 0)) begin
      t = M_ADD;
    end
    if (mode == MODE_DEL && target_refs.size() == 0) begin
      return;
    end

    // Directed top-up (see topup). It fixes the type, the book and the depth bin.
    if (topup_type >= 0) begin
      int sel[$];
      sel = {};
      t = itch_e'(topup_type);
      if (t != M_ADD) begin
        foreach (target_refs[i]) begin
          if ((topup_asset < 0 || (order_asset[target_refs[i]] == topup_asset &&
                                   order_side[target_refs[i]] == topup_side)) &&
              (topup_bin < 0 ||
               depth_bin(ref_books[order_asset[target_refs[i]]]
                                  [order_side[target_refs[i]]].depth()) == topup_bin)) begin
            sel.push_back(target_refs[i]);
          end
        end
        target_refs = sel;
        if (target_refs.size() == 0) begin
          return;
        end
      end
    end

    if (t == M_ADD) begin
      a = int'(msg_gen.asset);
      s = msg_gen.side;

      // With msg_gen.worst, move this Add to a full book if there is one and keep only prices
      // worse than its last level, so the book's drop path (ADD_DROP) is reached on every seed.
      if (msg_gen.worst && ref_books[a][s].depth() != NUM_LEVELS) begin
        for (int aa = 0; aa < NUM_ASSETS; aa++) begin
          for (int ss = 0; ss < 2; ss++) begin
            if (ref_books[aa][ss].depth() == NUM_LEVELS) begin
              a = aa;
              s = bit'(ss);
            end
          end
        end
      end
      if (topup_type >= 0 && topup_asset >= 0) begin
        a = topup_asset;
        s = topup_side;
      end
      if (topup_worst) begin
        msg_gen.worst = 1'b1;
      end
      free_prices(a, s, fp);
      shared_prices(a, s, shared_list);
      if (shared_gen.randomize() == 0) begin
        $fatal(1, "shared_kind randomize() failed");
      end
      use_shared = shared_gen.shared && shared_list.size() > 0 && !msg_gen.worst && topup_type < 0;

      // Use four ticks outside the pool on the worse side. A bid goes below the pool and an
      // ask above the phase C prices.
      if (msg_gen.worst && ref_books[a][s].depth() == NUM_LEVELS) begin
        logic [PRICE_W-1:0] w[$];
        for (int k = 1; k <= 4; k++) begin
          logic [PRICE_W-1:0] outside_price;
          outside_price = (s == SIDE_BID) ? PRICE_W'(PRICE_BASE - PRICE_STEP * k)
                                          : PRICE_W'(PRICE_BASE + PRICE_STEP * (PRICE_TICKS + 1 + k));
          if (!ref_books[a][s].has(outside_price)) begin
            w.push_back(outside_price);
          end
        end
        if (w.size() > 0) begin
          fp = w;
        end
      end
      if (use_shared) begin
        fp = shared_list;
      end
      r = apply ? alloc_ref() : (free_refs.size() > 0 ? free_refs[0] : 0);
      if (fp.size() == 0 || r == 0) begin
        return;
      end
      pick_gen.n_pick = fp.size();
      if (pick_gen.randomize() == 0) begin
        $fatal(1, "pick_body randomize() failed");
      end
      tick_price = fp[pick_gen.pick];
      itch_add(a, r, s, pick_gen.shares, tick_price);
      emitted = 1'b1;
      if (!apply) begin
        return;
      end
      depth = ref_books[a][s].depth();
      bo    = ref_books[a][s].add(tick_price, pick_gen.shares, idx);
      if (bo == ADD_AGG) begin
        n_agg++;
      end
      ref_born(r, a, s, tick_price, pick_gen.shares);
      n_type[M_ADD]++;
      x_note(M_ADD, depth, bo);
      if (cur_phase != PH_R) begin
        cov_msg.sample(M_ADD, msg_gen.how, s, a, depth, bo);
      end
      return;
    end

    pick_gen.n_pick = target_refs.size();
    if (pick_gen.randomize() == 0) begin
      $fatal(1, "pick_body randomize() failed");
    end
    r     = target_refs[pick_gen.pick];
    a     = order_asset[r];
    s     = order_side[r];
    depth = ref_books[a][s].depth();

    case (t)
      M_DELETE: begin
        itch_delete(a, r);
        emitted = 1'b1;
        if (!apply) begin
          return;
        end
        bo = reduce_order(r, order_shares[r]);
      end

      M_EXEC, M_CANCEL: begin
        reduce_gen.how = msg_gen.how;
        reduce_gen.cur = order_shares[r];
        if (reduce_gen.randomize() == 0) begin
          $fatal(1, "reduce_amt randomize() failed");
        end
        if (t == M_EXEC) begin
          itch_exec(a, r, reduce_gen.taken);
        end else begin
          itch_cancel(a, r, reduce_gen.taken);
        end
        emitted = 1'b1;
        if (!apply) begin
          return;
        end
        bo = reduce_order(r, reduce_gen.taken);
      end

      default: begin  // M_REPLACE
        free_prices(a, s, fp);
        shared_prices(a, s, shared_list);
        if (shared_gen.randomize() == 0) begin
          $fatal(1, "shared_kind randomize() failed");
        end
        if (shared_gen.shared && shared_list.size() > 0) begin
          fp = shared_list;
        end
        nr = apply ? alloc_ref() : (free_refs.size() > 0 ? free_refs[0] : 0);
        if (fp.size() == 0 || nr == 0) begin
          return;
        end
        pick_gen.n_pick = fp.size();
        if (pick_gen.randomize() == 0) begin
          $fatal(1, "pick_body randomize() failed");
        end
        tick_price = fp[pick_gen.pick];
        sh         = pick_gen.shares;
        itch_replace(a, r, nr, sh, tick_price);
        emitted = 1'b1;
        if (!apply) begin
          return;
        end
        void'(reduce_order(r, order_shares[r]));
        depth = ref_books[a][s].depth();
        bo    = ref_books[a][s].add(tick_price, sh, idx);
        if (bo == ADD_AGG) begin
          n_agg++;
        end
        ref_born(nr, a, s, tick_price, sh);
      end
    endcase

    n_type[t]++;
    x_note(t, depth, bo);
    if (cur_phase != PH_R) begin
      cov_msg.sample(t, msg_gen.how, s, a, depth, bo);
    end
  endtask

  // Build and send one random packet of up to nmsg messages, or nothing if none can be built
  task automatic run_packet(input phase_e ph, input int nmsg, input int ifg,
                            input err_e err, input mode_e mode, input string tag);
    int built;
    bit ok, apply;
    apply = (err == E_NONE || err == E_FCS || err == E_UDP_CSUM);
    built = 0;
    build_encap();
    for (int m = 0; m < nmsg; m++) begin
      gen_message(apply, mode, ok);
      if (ok) begin
        built++;
      end
    end
    if (built == 0) begin
      return;
    end
    finalize_packet(built, err);
    send_packet(ifg, err);
    queue_tob_check(tag);
    n_err[err]++;
    if (ph != PH_R) begin
      cov_pkt.sample(ph, err, built, ifg);
    end
  endtask

  // Deepest book (book_asset, book_side) whose depth is at most hi. book_depth is -1 if none.
  function automatic void pick_book(input int hi, output int book_asset, output int book_side,
                                    output int book_depth);
    int d;
    book_asset = 0;
    book_side  = 0;
    book_depth = -1;
    for (int aa = 0; aa < NUM_ASSETS; aa++) begin
      for (int ss = 0; ss < 2; ss++) begin
        d = ref_books[aa][ss].depth();
        if (d <= hi && d > book_depth) begin
          book_asset = aa;
          book_side  = ss;
          book_depth = d;
        end
      end
    end
  endfunction

  // Add to a book until its depth is lo. It stops early if x_hit[type_idx][bin_idx] is hit on
  // the way or an Add makes no progress.
  task automatic fill_book(input int book_asset, input int book_side, input int lo,
                           input int type_idx, input int bin_idx);
    int book_depth;
    book_depth  = ref_books[book_asset][book_side].depth();
    topup_asset = book_asset;
    topup_side  = bit'(book_side);
    while (book_depth < lo && (type_idx < 0 || x_hit[type_idx][bin_idx] == 0)) begin
      topup_type = int'(M_ADD);
      run_packet(PH_A, (lo - book_depth > 12) ? 12 : lo - book_depth, 40, E_NONE, MODE_ADD,
                 $sformatf("top-up fill %0d/%0d", type_idx, bin_idx));
      if (ref_books[book_asset][book_side].depth() == book_depth) begin
        break;  // no progress
      end
      book_depth = ref_books[book_asset][book_side].depth();
    end
    topup_type  = -1;
    topup_asset = -1;
  endtask

  // Top-up after phase A. For each x_type_depth bin random traffic left empty, it fills a book
  // to that depth and sends one message of the missing type, so no bin depends on the seed.
  task automatic topup();
    for (int type_idx = int'(M_ADD); type_idx <= int'(M_CANCEL); type_idx++) begin
      for (int bin_idx = 1; bin_idx <= 3; bin_idx++) begin
        for (int tries = 0; x_hit[type_idx][bin_idx] == 0 && tries < 4; tries++) begin
          int lo, hi, book_asset, book_side, book_depth;
          lo = (bin_idx == 1) ? 1 : (bin_idx == 2) ? 8 : NUM_LEVELS;
          hi = (bin_idx == 1) ? 7 : (bin_idx == 2) ? NUM_LEVELS - 1 : NUM_LEVELS;
          pick_book(hi, book_asset, book_side, book_depth);
          if (book_depth < 0) begin
            break;
          end
          fill_book(book_asset, book_side, lo, type_idx, bin_idx);
          if (x_hit[type_idx][bin_idx] == 0) begin
            topup_type  = type_idx;
            topup_bin   = bin_idx;
            topup_asset = book_asset;
            topup_side  = bit'(book_side);
            run_packet(PH_A, 1, 40, E_NONE, MODE_MIX, $sformatf("top-up %0d/%0d", type_idx, bin_idx));
            topup_type  = -1;
            topup_asset = -1;
            topup_bin   = -1;
          end
        end
      end
    end

    // Adds into a full book, to evict the last level or drop below it
    for (int k = 0; k < 2; k++) begin
      book_out_e want;
      want = (k == 0) ? ADD_EVICT : ADD_DROP;
      for (int tries = 0; out_hit[want] == 0 && tries < 8; tries++) begin
        int book_asset, book_side, book_depth;
        pick_book(NUM_LEVELS, book_asset, book_side, book_depth);
        fill_book(book_asset, book_side, NUM_LEVELS, -1, 0);
        topup_type  = int'(M_ADD);
        topup_asset = book_asset;
        topup_side  = bit'(book_side);
        topup_worst = (want == ADD_DROP);
        run_packet(PH_A, 1, 40, E_NONE, MODE_ADD, $sformatf("top-up out %0d", k));
        topup_type  = -1;
        topup_asset = -1;
        topup_worst = 1'b0;
      end
    end
  endtask

  // Rare messages after the top-up. Fresh prices that no random message uses. A bid above the
  // pool or an ask below it is the best of its book, so its Add always makes a level.
  localparam int                 RARE_ASSET     = 3;                // asset of the rare book work
  localparam logic [PRICE_W-1:0] RARE_BID_PRICE = PRICE_W'(PRICE_BASE + PRICE_STEP * PRICE_TICKS + 1);
  localparam logic [PRICE_W-1:0] RARE_ASK_PRICE = PRICE_W'(PRICE_BASE - PRICE_STEP + 1);
  localparam logic [QTY_W-1:0]   RARE_QTY       = QTY_W'(100);      // shares of each rare order
  localparam int                 LONG_IFG       = 100;              // a gap in the long bin of cp_ifg
  localparam int                 REDUCE_TYPES   = 3;                // Delete, Execute and Cancel

  // The rare packets, sent in this order
  typedef enum int {
    RARE_BID_ASSETS,  // an Add and a Delete on the bid side of every asset
    RARE_ASK_ASSETS,  // the same on the ask side
    RARE_FILL,        // fills the bid book of RARE_ASSET with orders of its own
    RARE_FULL,        // works on that full book
    RARE_DRAIN,       // empties it a level at a time
    RARE_ASK_SIDE     // each reduce size on the ask side
  } rare_packet_e;

  localparam int RARE_PACKETS = int'(RARE_ASK_SIDE) + 1;          // packets of rare_packet_e
  localparam int ERROR_TYPES  = int'(E_PROTO) - int'(E_FCS) + 1;  // error types of a frame

  // Fresh references the rare packets take. The two every-asset packets and the fill take one
  // per order, the other packets RARE_MORE_REFS in all.
  localparam int RARE_MORE_REFS = 9;   // four in RARE_FULL, one in RARE_DRAIN, two each in the rest
  localparam int REF_MARGIN     = 8;   // spare references
  localparam int RARE_REFS      = 2 * NUM_ASSETS + NUM_LEVELS + RARE_MORE_REFS + REF_MARGIN;
  localparam int FREE_BATCH     = 16;  // Deletes per freeing packet, as many as phase B sends

  // One message of the rare packet under construction
  typedef struct {
    itch_e              t;
    int                 asset;
    logic               side;
    int                 order_ref;
    int                 new_ref;    // the new order of a Replace
    logic [QTY_W-1:0]   shares;     // of an Add or a Replace, or taken by an Execute or a Cancel
    logic [PRICE_W-1:0] price;      // of an Add or a Replace
  } rare_msg_t;

  rare_msg_t rare_msgs [$];  // the rare packet under construction

  function automatic rare_msg_t rare_msg(input itch_e t, input int a, input logic s,
                                         input int order_ref, input int new_ref,
                                         input logic [QTY_W-1:0] shares,
                                         input logic [PRICE_W-1:0] price);
    rare_msg_t msg;
    msg.t         = t;
    msg.asset     = a;
    msg.side      = s;
    msg.order_ref = order_ref;
    msg.new_ref   = new_ref;
    msg.shares    = shares;
    msg.price     = price;
    return msg;
  endfunction

  // Counts and samples one rare message as gen_message does for a random one, and queues it
  // for the packet
  function automatic void rare_note(input rare_msg_t msg, input reduce_e how, input int depth,
                                    input book_out_e bo);
    n_type[msg.t]++;
    x_note(msg.t, depth, bo);
    cov_msg.sample(msg.t, how, msg.side, msg.asset, depth, bo);
    rare_msgs.push_back(msg);
  endfunction

  // The live order at a price of book (a, s), 0 if there is none
  function automatic int ref_at(input int a, input logic s, input logic [PRICE_W-1:0] price);
    foreach (live_refs[i]) begin
      if (order_asset[live_refs[i]] == a && order_side[live_refs[i]] == s &&
          order_price[live_refs[i]] == price) begin
        return live_refs[i];
      end
    end
    return 0;
  endfunction

  // One rare Add of RARE_QTY shares
  task automatic rare_add(input int a, input logic s, input logic [PRICE_W-1:0] price,
                          output int order_ref);
    int        idx;
    int        depth;
    book_out_e bo;
    order_ref = alloc_ref();
    if (order_ref == 0) begin
      $fatal(1, "reference pool exhausted");
    end
    depth = ref_books[a][s].depth();
    bo    = ref_books[a][s].add(price, RARE_QTY, idx);
    if (bo == ADD_AGG) begin
      n_agg++;
    end
    ref_born(order_ref, a, s, price, RARE_QTY);
    rare_note(rare_msg(M_ADD, a, s, order_ref, 0, RARE_QTY, price), R_PARTIAL, depth, bo);
  endtask

  // One rare Delete, or an Execute or Cancel of n shares
  task automatic rare_reduce(input itch_e t, input int order_ref, input logic [QTY_W-1:0] n);
    int               a;
    logic             s;
    int               depth;
    logic [QTY_W-1:0] remaining;  // shares of the order before the message
    reduce_e          how;
    book_out_e        bo;
    a         = order_asset[order_ref];
    s         = order_side[order_ref];
    depth     = ref_books[a][s].depth();
    remaining = order_shares[order_ref];
    how       = (n < remaining) ? R_PARTIAL : (n == remaining) ? R_EXACT : R_OVER;
    bo        = reduce_order(order_ref, (t == M_DELETE) ? remaining : n);
    rare_note(rare_msg(t, a, s, order_ref, 0, n, '0), how, depth, bo);
  endtask

  // One rare Replace of a live order by a new one at a new price
  task automatic rare_replace(input int order_ref, input logic [PRICE_W-1:0] price);
    int        a;
    logic      s;
    int        new_ref;
    int        idx;
    int        depth;
    book_out_e bo;
    a       = order_asset[order_ref];
    s       = order_side[order_ref];
    new_ref = alloc_ref();
    if (new_ref == 0) begin
      $fatal(1, "reference pool exhausted");
    end
    void'(reduce_order(order_ref, order_shares[order_ref]));
    depth = ref_books[a][s].depth();
    bo    = ref_books[a][s].add(price, RARE_QTY, idx);
    if (bo == ADD_AGG) begin
      n_agg++;
    end
    ref_born(new_ref, a, s, price, RARE_QTY);
    rare_note(rare_msg(M_REPLACE, a, s, order_ref, new_ref, RARE_QTY, price), R_PARTIAL, depth, bo);
  endtask

  // Builds the rare packet and sends it with the faults of err, sampled like a random one. The
  // simulator copies a task into each caller, so the packet is built in this one place.
  task automatic rare_send(input int ifg, input err_e err, input string tag);
    rare_msg_t msg;
    build_encap();
    foreach (rare_msgs[i]) begin
      msg = rare_msgs[i];
      case (msg.t)
        M_ADD:     itch_add(msg.asset, msg.order_ref, msg.side, msg.shares, msg.price);
        M_DELETE:  itch_delete(msg.asset, msg.order_ref);
        M_EXEC:    itch_exec(msg.asset, msg.order_ref, msg.shares);
        M_CANCEL:  itch_cancel(msg.asset, msg.order_ref, msg.shares);
        M_REPLACE: itch_replace(msg.asset, msg.order_ref, msg.new_ref, msg.shares, msg.price);
        default:   $fatal(1, "rare_send: no such message type");
      endcase
    end
    finalize_packet(rare_msgs.size(), err);
    send_packet(ifg, err);
    queue_tob_check(tag);
    n_err[err]++;
    cov_pkt.sample(PH_A, err, rare_msgs.size(), ifg);
    rare_msgs.delete();
  endtask

  // Deletes live orders until this many references are free. A long phase A leaves nearly every
  // reference live.
  task automatic free_references(input int needed);
    int target_refs [$];  // live orders a freeing packet may delete
    int free_count;       // Deletes in the freeing packet
    while (free_refs.size() < needed) begin
      targets(target_refs);
      if (target_refs.size() == 0) begin
        $fatal(1, "free_references: no live order to delete");
      end
      free_count = needed - free_refs.size();
      if (free_count > FREE_BATCH) begin
        free_count = FREE_BATCH;
      end
      if (free_count > target_refs.size()) begin
        free_count = target_refs.size();
      end
      for (int unsigned msg_idx = 0; msg_idx < free_count; msg_idx++) begin
        rare_reduce(M_DELETE, target_refs[msg_idx], '0);
      end
      rare_send(DIRECTED_IFG, E_NONE, "A rare free");
    end
  endtask

  // Rare top-up after phase A. Random traffic only makes these likely, so a fixed sequence
  // reaches them on every seed. They are the cg_msg bins, the C6 counts, and the cg_pkt bins of
  // dense packets and of every gap in phase A. Then a one-Add packet of each error type phase A
  // did not send.
  task automatic rare_topup();
    itch_e              reduce_type [REDUCE_TYPES];  // the reducing types, in turn
    rare_packet_e       packet_kind;
    err_e               err;                         // faults of the packet
    int                 ifg;                         // gap after the packet
    string              tag;                         // names the packet in a failure
    logic               side;                        // side of an every-asset packet
    logic [PRICE_W-1:0] price;                       // price of the next Add
    int                 order_ref;
    int                 fill_refs [NUM_LEVELS];      // orders of the full book, worst first
    int                 drop_ref;                    // the order the full book drops
    int                 ask_refs [2];                // the two orders of the ask side
    int                 steps;                       // levels emptied so far
    logic [PRICE_W-1:0] best_price;                  // best level of the book being emptied
    reduce_type = '{M_DELETE, M_EXEC, M_CANCEL};

    // The packets below take RARE_REFS references
    free_references(RARE_REFS);

    for (int unsigned packet = 0; packet < RARE_PACKETS + ERROR_TYPES; packet++) begin
      err = E_NONE;
      ifg = DIRECTED_IFG;
      if (packet < RARE_PACKETS) begin
        packet_kind = rare_packet_e'(packet);
        tag         = $sformatf("A rare %s", packet_kind.name());
        case (packet_kind)
          // Every asset on one side. Each order is deleted again in its packet.
          RARE_BID_ASSETS, RARE_ASK_ASSETS: begin
            side  = (packet_kind == RARE_BID_ASSETS) ? SIDE_BID : SIDE_ASK;
            price = (packet_kind == RARE_BID_ASSETS) ? RARE_BID_PRICE : RARE_ASK_PRICE;
            for (int unsigned asset = 0; asset < NUM_ASSETS; asset++) begin
              rare_add(asset, side, price, order_ref);
              rare_reduce(M_DELETE, order_ref, '0);
            end
            ifg = (side == SIDE_BID) ? MIN_IFG : DIRECTED_IFG;
          end

          // Better and better bids, so the book holds only these orders and is full
          RARE_FILL: begin
            for (int unsigned level = 0; level < NUM_LEVELS; level++) begin
              price = RARE_BID_PRICE + PRICE_W'(1 + level);
              rare_add(RARE_ASSET, SIDE_BID, price, fill_refs[level]);
            end
            ifg = LONG_IFG;
          end

          // A drop, an eviction, two misses, an aggregate whose level outlives its first order,
          // each reduce size and a Replace
          RARE_FULL: begin
            rare_add(RARE_ASSET, SIDE_BID, RARE_BID_PRICE, drop_ref);
            rare_add(RARE_ASSET, SIDE_BID, RARE_BID_PRICE + PRICE_W'(1 + NUM_LEVELS), order_ref);
            rare_reduce(M_DELETE, fill_refs[0], '0);
            rare_reduce(M_DELETE, drop_ref, '0);
            rare_add(RARE_ASSET, SIDE_BID, order_price[fill_refs[1]], order_ref);
            rare_reduce(M_DELETE, fill_refs[1], '0);
            rare_reduce(M_EXEC, fill_refs[2], RARE_QTY - 1);
            rare_reduce(M_CANCEL, fill_refs[3], RARE_QTY);
            rare_reduce(M_EXEC, fill_refs[4], RARE_QTY + 1);
            rare_replace(fill_refs[5], RARE_BID_PRICE + PRICE_W'(2 + NUM_LEVELS));
            ifg = MIN_IFG;
          end

          // Each reducing type in turn meets the book deep and shallow. Then an Add into the
          // empty book, deleted again.
          RARE_DRAIN: begin
            steps = 0;
            while (ref_books[RARE_ASSET][SIDE_BID].depth() > 0 && steps < 2 * NUM_LEVELS) begin
              best_price = ref_books[RARE_ASSET][SIDE_BID].level(0).level_price;
              order_ref  = ref_at(RARE_ASSET, SIDE_BID, best_price);
              if (order_ref == 0) begin
                $fatal(1, "rare_topup: a level of the rare book has no live order");
              end
              rare_reduce(reduce_type[steps % REDUCE_TYPES], order_ref, order_shares[order_ref]);
              steps++;
            end
            rare_add(RARE_ASSET, SIDE_BID, RARE_BID_PRICE, order_ref);
            rare_reduce(M_DELETE, order_ref, '0);
            ifg = DIRECTED_IFG;
          end

          // Each reduce size of an Execute or a Cancel on the ask side
          RARE_ASK_SIDE: begin
            rare_add(RARE_ASSET, SIDE_ASK, RARE_ASK_PRICE, ask_refs[0]);
            rare_add(RARE_ASSET, SIDE_ASK, RARE_ASK_PRICE - PRICE_W'(1), ask_refs[1]);
            rare_reduce(M_EXEC, ask_refs[0], RARE_QTY - 1);
            rare_reduce(M_CANCEL, ask_refs[0], QTY_W'(1));
            rare_reduce(M_CANCEL, ask_refs[1], RARE_QTY + 1);
            ifg = DIRECTED_IFG;
          end

          default: begin
            ifg = DIRECTED_IFG;  // no other packet
          end
        endcase
      end else begin
        err = err_e'(int'(E_FCS) + packet - RARE_PACKETS);
        tag = $sformatf("A rare %s frame", err.name());

        // A frame that reaches the book changes the model. A filtered one must not change the
        // book, which P1 checks.
        if (n_err[err] == 0 && (err == E_FCS || err == E_UDP_CSUM)) begin
          rare_add(RARE_ASSET, SIDE_BID, RARE_BID_PRICE, order_ref);
        end else if (n_err[err] == 0 && free_refs.size() > 0) begin
          rare_msgs.push_back(rare_msg(M_ADD, RARE_ASSET, SIDE_BID, free_refs[0], 0, RARE_QTY,
                                       RARE_BID_PRICE));
        end
      end
      if (rare_msgs.size() > 0) begin
        rare_send(ifg, err, tag);
      end
    end
  endtask

  // Wait for the deferred top-of-book checks and for every order still in flight, then check F9.
  // A lost order only times out here, and F8 at the end of the run fails for it.
  task automatic drain();
    int    quiet;
    int    waited;
    string portfolio_msg;
    wait (tob_q.size() == 0);
    #(SETTLE_NS);
    repeat (600) @(posedge rgmii_rx_clk);
    wait (u_txmon.frames.size() == 0);
    #1;
    quiet  = 0;
    waited = 0;
    while (quiet < DRAIN_QUIET_CYCLES && waited < DRAIN_TIMEOUT_CYCLES) begin
      @(negedge dut.core_clk);
      if (!dut.tx_tvalid && orders.waiting() == 0) begin
        quiet++;
      end else begin
        quiet = 0;
      end
      waited++;
    end

    portfolio_msg = orders.portfolio_error(dut.portfolio);
    checks++;
    if (portfolio_msg != "") begin
      errors++;
      $display("  [FAIL] F9 portfolio: %s", portfolio_msg);
    end
  endtask

  // One packet that adds an order and deletes it again, so the book ends as it began. The engine
  // evaluates twice, once for the new top of book and once for the old one coming back.
  task automatic send_pulse(input int asset, input bit side, input logic [PRICE_W-1:0] price,
                            input logic [QTY_W-1:0] shares, input phase_e phase, input int ifg,
                            input string tag);
    int order_ref;
    int idx;
    order_ref = alloc_ref();
    if (order_ref == 0) begin
      $fatal(1, "reference pool exhausted");
    end
    build_encap();
    itch_add(asset, order_ref, side, shares, price);
    void'(ref_books[asset][side].add(price, shares, idx));
    ref_born(order_ref, asset, side, price, shares);
    itch_delete(asset, order_ref);
    void'(reduce_order(order_ref, order_shares[order_ref]));
    finalize_packet(2, E_NONE);
    send_packet(ifg, E_NONE);
    queue_tob_check(tag);
    n_type[M_ADD]++;
    n_type[M_DELETE]++;
    n_err[E_NONE]++;
    cov_pkt.sample(phase, E_NONE, 2, ifg);
  endtask

  // One phase C packet. Each pair adds a bid far above the pool and deletes it again, so the
  // best bid flips on every message and the book ends as it began.
  task automatic send_flip_packet(input err_e err, input string tag);
    logic [PRICE_W-1:0] price;
    int                 order_ref;
    int                 idx;

    build_encap();
    for (int unsigned pair = 0; pair < PHASE_C_PAIRS; pair++) begin
      price     = pair[0] ? PHASE_C_TOP_PRICE : PHASE_C_BID_PRICE;
      order_ref = alloc_ref();
      if (order_ref == 0) begin
        $fatal(1, "reference pool exhausted");
      end
      itch_add(0, order_ref, SIDE_BID, PHASE_C_QTY, price);
      void'(ref_books[0][SIDE_BID].add(price, PHASE_C_QTY, idx));
      ref_born(order_ref, 0, SIDE_BID, price, PHASE_C_QTY);
      itch_delete(0, order_ref);
      void'(reduce_order(order_ref, order_shares[order_ref]));
    end
    finalize_packet(PHASE_C_MESSAGES, err);
    send_packet(MIN_IFG, err);
    queue_tob_check(tag);
    n_type[M_ADD]    += PHASE_C_PAIRS;
    n_type[M_DELETE] += PHASE_C_PAIRS;
    n_err[err]++;
    if (cur_phase != PH_R) begin
      cov_pkt.sample(PH_C, err, PHASE_C_MESSAGES, MIN_IFG);
    end
  endtask

  // Phase C packets with a bad FCS until the gateway drops an order for its frame. The engine
  // trades on each of them, and the order waits in the queue for the frame's verdict. Random
  // bad frames in phase A do not always catch an order, so B4 would depend on the seed.
  task automatic bad_frame_drop();
    for (int unsigned tries = 0; tries < BAD_DROP_TRIES; tries++) begin
      if (dut.u_risk.corrupt_drop_count != '0) begin
        break;
      end
      send_flip_packet(E_FCS, $sformatf("C bad frame %0d", tries));
      drain();
    end
  endtask

  // One packet with a single Add that stays in the book
  task automatic add_resting(input int asset, input bit side, input logic [PRICE_W-1:0] price,
                             input logic [QTY_W-1:0] shares, input phase_e phase, input string tag);
    int order_ref;
    int idx;
    order_ref = alloc_ref();
    if (order_ref == 0) begin
      $fatal(1, "reference pool exhausted");
    end
    build_encap();
    itch_add(asset, order_ref, side, shares, price);
    void'(ref_books[asset][side].add(price, shares, idx));
    ref_born(order_ref, asset, side, price, shares);
    finalize_packet(1, E_NONE);
    send_packet(MIN_IFG, E_NONE);
    queue_tob_check(tag);
    n_type[M_ADD]++;
    n_err[E_NONE]++;
    cov_pkt.sample(phase, E_NONE, 1, MIN_IFG);
  endtask

  // Wait for a fill to reach the portfolio, then check the position it left
  task automatic expect_position(input int a, input int expected, input string name);
    int waited;
    waited = 0;
    while (int'(dut.portfolio.assets[a].net_position) != expected && waited < FILL_WAIT_CYCLES) begin
      @(posedge dut.core_clk);
      waited++;
    end
    check_int(name, int'(dut.portfolio.assets[a].net_position), expected);
  endtask

  // Phase S. Every book is empty and every position flat, so the engine's answer is known.
  // The first pulse sets the average. A tiny ask then puts the mid far below it and the engine
  // buys, and a high bid puts the mid far above it and the engine sells. The inventory term is
  // small against that gap. WALK_BUY and WALK_QTY take one asset's position through every sign
  // change, a crossing of zero in one fill included.
  task automatic start_directed();
    int position;
    $display("\n[Phase S] directed fills through zero, then orders over the value cap");
    cur_phase = PH_S;
    send_pulse(WALK_ASSET, SIDE_BID, PRIME_PRICE, PRIME_QTY, PH_S, DIRECTED_IFG, "S prime");
    position = 0;
    for (int unsigned step = 0; step < WALK_STEPS; step++) begin
      if (WALK_BUY[step]) begin
        send_pulse(WALK_ASSET, SIDE_ASK, WALK_ASK_PRICE, QTY_W'(WALK_QTY[step]), PH_S,
                   DIRECTED_IFG, $sformatf("S walk %0d", step));
        position += WALK_QTY[step];
      end else begin
        send_pulse(WALK_ASSET, SIDE_BID, WALK_BID_PRICE, QTY_W'(WALK_QTY[step]), PH_S,
                   DIRECTED_IFG, $sformatf("S walk %0d", step));
        position -= WALK_QTY[step];
      end
      expect_position(WALK_ASSET, position, $sformatf("S%0d position after fill %0d", step, step));
    end

    // A high average, then a full-lot buy and a full-lot sell, both over the value cap. Neither
    // may reach the portfolio. Each is checked on its own, because a buy and a sell that both
    // got through would cancel out.
    send_pulse(VALUE_ASSET, SIDE_BID, VALUE_PRIME_PRICE, PRIME_QTY, PH_S, DIRECTED_IFG, "S value prime");
    send_pulse(VALUE_ASSET, SIDE_ASK, VALUE_ASK_PRICE, VALUE_QTY, PH_S, DIRECTED_IFG, "S value buy");
    drain();
    check_int("S10 value asset position after its rejected buy",
              int'(dut.portfolio.assets[VALUE_ASSET].net_position), 0);
    send_pulse(VALUE_ASSET, SIDE_BID, VALUE_BID_PRICE, VALUE_QTY, PH_S, DIRECTED_IFG, "S value sell");
    drain();
    check_int("S11 value asset position after its rejected sell",
              int'(dut.portfolio.assets[VALUE_ASSET].net_position), 0);
  endtask

  // Phase D burst, all in one packet so the orders arrive faster than the TX generator sends
  // them. A resting ask keeps buys possible. Each pair of messages adds a very high bid and
  // deletes it. The Add lifts the mid far above its average and the engine sells. The Delete
  // drops it back below the average, which the pairs have raised, and the engine buys.
  task automatic flip_burst(input string tag);
    int order_ref;
    int idx;
    build_encap();
    order_ref = alloc_ref();
    if (order_ref == 0) begin
      $fatal(1, "reference pool exhausted");
    end
    itch_add(FLIP_ASSET, order_ref, SIDE_ASK, FLIP_ASK_QTY, FLIP_ASK_PRICE);
    void'(ref_books[FLIP_ASSET][SIDE_ASK].add(FLIP_ASK_PRICE, FLIP_ASK_QTY, idx));
    ref_born(order_ref, FLIP_ASSET, SIDE_ASK, FLIP_ASK_PRICE, FLIP_ASK_QTY);
    for (int unsigned pair = 0; pair < FLIP_PAIRS; pair++) begin
      order_ref = alloc_ref();
      if (order_ref == 0) begin
        $fatal(1, "reference pool exhausted");
      end
      itch_add(FLIP_ASSET, order_ref, SIDE_BID, FLIP_QTY, FLIP_BID_PRICE);
      void'(ref_books[FLIP_ASSET][SIDE_BID].add(FLIP_BID_PRICE, FLIP_QTY, idx));
      ref_born(order_ref, FLIP_ASSET, SIDE_BID, FLIP_BID_PRICE, FLIP_QTY);
      itch_delete(FLIP_ASSET, order_ref);
      void'(reduce_order(order_ref, order_shares[order_ref]));
    end
    finalize_packet(1 + 2 * FLIP_PAIRS, E_NONE);
    send_packet(MIN_IFG, E_NONE);
    queue_tob_check(tag);
    n_type[M_ADD] += 1 + FLIP_PAIRS;
    n_type[M_DELETE] += FLIP_PAIRS;
    n_err[E_NONE]++;
    cov_pkt.sample(PH_D, E_NONE, 1 + 2 * FLIP_PAIRS, MIN_IFG);
  endtask

  // Phase D. A burst fills the order queue, then orders are turned away for the rate limit and
  // for the kill switch.
  task automatic kill_directed();
    int unsigned frames_at_kill;
    cur_phase = PH_D;

    // Orders arrive in pairs faster than the TX generator takes one, so the queue fills and
    // both sides meet it full
    flip_burst("D queue");
    drain();

    // Hold the token bucket empty. Traffic alone never empties it here, because only the orders
    // the TX generator takes keep their token, and it takes them slower than the refill. An
    // order that meets a refill pulse in the same cycle still passes, so the burst has many.
    force dut.u_risk.token_bucket = '0;
    flip_burst("D rate");
    drain();
    release dut.u_risk.token_bucket;

    // Press the kill switch and release it, each past the debounce. Only the gateway's latch
    // keeps the kill alive now. Count from here, after any frame in flight has finished.
    hw_kill_switch_n = 1'b0;
    #(KILL_WAIT_NS);
    hw_kill_switch_n = 1'b1;
    #(KILL_WAIT_NS);
    wait (u_txmon.frames.size() == 0);
    #1;
    frames_at_kill = frames_checked;
    kill_armed     = 1'b1;
    flip_burst("D kill");
    drain();
    check_int("D1 gateway offered no order after the kill", int'(n_tx_after_kill), 0);
    check_int("D2 egress frames after the kill", int'(frames_checked - frames_at_kill), 0);
  endtask

  // Phase R. The state the chip should be in after the restarts so far.
  bit          hold    = 1'b0;  // a link drop while in use keeps trading off (trading_hold)
  bit          latched = 1'b1;  // the gateway has the kill latched, here since phase D
  bit          used    = 1'b1;  // the chip was in use since its last reset (core_used)
  int unsigned n_restart [restart_e];  // restarts per kind

  restart_kind restart_gen;
  burst_kind   burst_gen;

  // The reference models as after a reset of the chip
  function automatic void reset_model();
    live_refs = {};
    free_refs = {};
    for (int unsigned order_ref = 1; order_ref < REF_POOL; order_ref++) begin
      free_refs.push_back(order_ref);
    end
    for (int unsigned order_ref = 0; order_ref < REF_POOL; order_ref++) begin
      order_live[order_ref] = 1'b0;
    end
    for (int unsigned asset = 0; asset < NUM_ASSETS; asset++) begin
      for (int unsigned side = 0; side < 2; side++) begin
        ref_books[asset][side] = new(bit'(side));
      end
    end
    n_miss     = 0;
    pend_stamp = {};
    bad_stamp  = {};
    bad_cycle  = {};
    lat        = new();
    kill_armed = 1'b0;
  endfunction

  // Book and order table entries and top of book values that are not 0, an unknown value counts
  function automatic int used_state();
    int count;
    count = 0;
    for (int unsigned asset = 0; asset < NUM_ASSETS; asset++) begin
      for (int unsigned side = 0; side < 2; side++) begin
        for (int unsigned level = 0; level < NUM_LEVELS; level++) begin
          if (dut.u_order_book.book[asset][side][level] !== '0) begin
            count++;
          end
        end
      end
      if (dut.tob_bid_qty[asset] !== '0) begin
        count++;
      end
      if (dut.tob_ask_qty[asset] !== '0) begin
        count++;
      end
      if (dut.tob_bid_price[asset] !== '0) begin
        count++;
      end
      if (dut.tob_ask_price[asset] !== '0) begin
        count++;
      end
    end
    for (int unsigned entry = 0; entry < NUM_LIVE_ORDERS; entry++) begin
      if (dut.u_parser.ref_table[entry] !== '0) begin
        count++;
      end
    end
    return count;
  endfunction

  // One packet of phase R, a flip packet or a random one. A whole packet puts the chip in use.
  task automatic restart_packet(input bit first);
    bit    flip;
    err_e  err;
    if (burst_gen.randomize() == 0) begin
      $fatal(1, "burst_kind randomize() failed");
    end
    flip = first || burst_gen.flip;
    err  = E_NONE;
    if (flip) begin
      send_flip_packet(E_NONE, "R flip");
    end else begin
      if (burst_gen.is_err) begin
        if (err_gen.randomize() == 0) begin
          $fatal(1, "err_pick randomize() failed");
        end
        err = err_gen.err;
      end
      run_packet(PH_R, burst_gen.nmsg, burst_gen.ifg, err, MODE_MIX, "R pkt");
    end
    used = 1'b1;
  endtask

  // A few packets. While trading is off none of their orders may leave.
  task automatic burst();
    int unsigned n_packets;
    int          frames_before;
    int unsigned orders_before;
    int unsigned accepted_before;
    bit          trading_off;
    trading_off     = hold || latched;
    frames_before   = u_txmon.n_frames;
    orders_before   = n_engine_orders;
    accepted_before = orders.accepted_count;
    if (burst_gen.randomize() == 0) begin
      $fatal(1, "burst_kind randomize() failed");
    end
    n_packets = burst_gen.n_packets;
    for (int unsigned packet = 0; packet < n_packets; packet++) begin
      restart_packet(packet == 0);
    end
    if (!trading_off) begin
      check_min("R4 orders accepted while trading is on",
                int'(orders.accepted_count - accepted_before), 1);
    end else begin
      drain();
      check_min("R4 engine orders while trading is off", int'(n_engine_orders - orders_before), 1);
      check_int("R4 no order frame while trading is off", u_txmon.n_frames - frames_before, 0);
    end
  endtask

  // Stops the RX clock until the core is in reset, holds it down_ns more, then starts it
  task automatic drop_link(input int unsigned down_ns);
    bit down;
    down = 1'b0;
    @(negedge rgmii_rx_clk);
    rx_clock_on = 1'b0;
    #(LINK_LOW_NS);
    rgmii_rx_ctl = 1'b0;
    rgmii_rxd    = 4'h0;
    for (int unsigned waited = 0; waited < RESET_WAIT_NS / BOARD_PERIOD_NS; waited++) begin
      @(posedge sys_clk_p);
      if (!dut.core_rst_n) begin
        down = 1'b1;
        break;
      end
    end
    check_int("R1 link drop asserts the core reset", int'(down), 1);
    // verilator lint_off ZERODLY  // a drawn delay, never 0 but Verilator can't tell
    #(down_ns);
    // verilator lint_on ZERODLY
    rgmii_rxd   = LINK_STATUS_IDLE;
    rx_clock_on = 1'b1;
  endtask

  // One restart, then the checks of the fresh chip before any traffic
  task automatic restart(input int unsigned number, input restart_e kind);
    int unsigned sent;
    int unsigned key_delay_ns;
    bit          up;
    int          leftover;
    string       label;
    string       portfolio_msg;
    label = $sformatf("restart %0d %s", number, kind.name());

    case (kind)
      RESTART_KEY, RESTART_KEY_KILL: begin
        burst();
        if (kind == RESTART_KEY_KILL) begin
          hw_kill_switch_n = 1'b0;
        end
        key_delay_ns = restart_gen.key_delay_ns;

        // The key goes down while packets keep coming, so the reset lands anywhere in one
        fork
          begin
            // verilator lint_off ZERODLY  // a drawn delay, 0 is meant to be possible
            #(key_delay_ns);
            // verilator lint_on ZERODLY
            sys_rst_n = 1'b0;
            #(RESET_KEY_NS);
            sys_rst_n = 1'b1;
          end
        join_none
        sent = 0;
        while (dut.core_rst_n && sent < KEY_PACKETS_MAX) begin
          restart_packet(1'b0);
          sent++;
        end
        if (dut.core_rst_n) begin
          check({"R1 ", label, " reset key asserts the core reset"}, 1'b0);
        end
      end

      RESTART_LINK: begin
        burst();
        if (restart_gen.cut) begin
          cut_pick   = restart_gen.cut_pick;
          cut_armed  = 1'b1;
          restarting = 1'b1;
          send_flip_packet(E_NONE, "R cut");
        end else begin
          send_flip_packet(E_NONE, "R before the drop");
          // verilator lint_off ZERODLY  // a drawn delay, 0 is meant to be possible
          #(restart_gen.link_delay_ns);
          // verilator lint_on ZERODLY
        end
        drop_link(restart_gen.down_ns);
      end

      default: begin  // RESTART_LINK_IDLE
        drop_link(restart_gen.down_ns);
      end
    endcase

    up = 1'b0;
    for (int unsigned waited = 0; waited < RESET_WAIT_NS / BOARD_PERIOD_NS; waited++) begin
      @(posedge sys_clk_p);
      if (eth_phy_rst_n && dut.core_rst_n && dut.phy_rst_n) begin
        up = 1'b1;
        break;
      end
    end
    check_int({"R1 ", label, " resets released"}, int'(up), 1);
    repeat (RESTART_SETTLE) @(posedge dut.core_clk);

    case (kind)
      RESTART_KEY: begin
        hold    = 1'b0;
        latched = 1'b0;
        used    = 1'b0;
      end
      RESTART_KEY_KILL: begin
        hold    = 1'b0;
        latched = 1'b1;
        used    = 1'b1;
      end
      default: begin  // a link drop
        hold    = hold || used;
        latched = 1'b0;
        used    = 1'b0;
      end
    endcase

    leftover = used_state();
    check_int({"R2 ", label, " book and order table clear"}, leftover, 0);
    check_int({"R3 ", label, " order_drop_count"},    int'(order_drop_count),                  0);
    check_int({"R3 ", label, " rx_bad_frame_count"},  int'(dut.rx_bad_frame_count),            0);
    check_int({"R3 ", label, " reduce_miss_count"},   int'(dut.u_order_book.reduce_miss_count), 0);
    check_int({"R3 ", label, " corrupt_drop_count"},  int'(dut.u_risk.corrupt_drop_count),     0);
    check_int({"R3 ", label, " tx_fifo_overflow"},    int'(tx_fifo_overflow),                  0);
    check_int({"R4 ", label, " LED2 lit"},            int'(!led_kill_n),
              int'(hold || !hw_kill_switch_n));
    orders.restart();
    portfolio_msg = orders.portfolio_error(dut.portfolio);
    check({"R5 ", label, " portfolio as at the start"}, portfolio_msg == "", portfolio_msg);

    reset_model();
    wait (tob_q.size() == 0);
    restarting = 1'b0;

    if (kind == RESTART_KEY_KILL) begin
      burst();
      hw_kill_switch_n = 1'b1;
      #(KILL_WAIT_NS);
    end
  endtask

  // Phase R. Restarts in the middle of traffic, then a last burst on the restarted chip.
  task automatic restart_phase();
    restart_e    kind;
    int unsigned frames_after_restarts;
    free_references(RESTART_REFS);
    cur_phase = PH_R;
    $display("\n[Phase R] %0d restarts in the middle of traffic", N_RST);
    for (int unsigned number = 0; number < N_RST; number++) begin
      if (restart_gen.randomize() == 0) begin
        $fatal(1, "restart_kind randomize() failed");
      end
      kind = restart_gen.kind;
      if (number < FIXED_RESTARTS) begin
        kind = FIRST_RESTARTS[number];
      end
      if (number == N_RST - 1) begin
        kind = RESTART_KEY;
      end
      n_restart[kind]++;
      $display("  restart %0d %s: cut %0d, cut_pick %0d, delays key %0d link %0d down %0d ns",
               number, kind.name(), restart_gen.cut, restart_gen.cut_pick,
               restart_gen.key_delay_ns, restart_gen.link_delay_ns, restart_gen.down_ns);
      restart(number, kind);
    end

    frames_after_restarts = frames_checked;
    burst();
    drain();
    check_min("R6 order frames after the last restart",
              int'(frames_checked - frames_after_restarts), 1);
    check_int("R7 packets with a ToB mismatch (per asset)", tob_mismatches, 0);
    check_int("R7 egress frames with a defect",             frame_defects,  0);
    check_int("R7 orders from a bad frame",                 n_bad_leak,     0);
    check_int("R7 RX CDC FIFO back-pressure cycles",        inv_rx_stall,   0);
    check_int("R7 upd_tvalid waits over 9 cycles",          inv_book_stall, 0);
    check_int("R7 tob_updated while busy",                  inv_upd_busy,   0);
    check_int("R7 X on telemetry or top-of-book",           inv_x_seen,     0);
    check_int("R7 accepted orders without a frame",         orders.waiting(), 0);
    $display("  restarts: key %0d, link %0d, link idle %0d, key with kill %0d, cut frames %0d",
             n_restart[RESTART_KEY], n_restart[RESTART_LINK], n_restart[RESTART_LINK_IDLE],
             n_restart[RESTART_KEY_KILL], n_cut_frames);
  endtask

  // Coverage report, one C4 check per coverpoint and cross. The (covered, total) form of
  // get_inst_coverage() crashes the xsim 2025.2 kernel (see order_book_crv_tb).
  task automatic cov_line(input string name, input real pct);
    checks++;
    if (pct < 100.0) begin
      errors++;
      $display("  [FAIL] C4 coverage %-14s %5.1f%%", name, pct);
    end else begin
      $display("  [ ok ] C4 coverage %-14s %5.1f%%", name, pct);
    end
  endtask

  task automatic report_coverage();
    cov_line("cg_msg.type",    cov_msg.cp_type.get_inst_coverage());
    cov_line("cg_msg.replace", cov_msg.cp_repl.get_inst_coverage());
    cov_line("cg_msg.reduce",  cov_msg.cp_reduce.get_inst_coverage());
    if (SHARED_PCT != 0) begin
      cov_line("cg_msg.add_agg", cov_msg.cp_agg.get_inst_coverage());
    end
    if (STALE_REFS != 0) begin
      cov_line("cg_msg.miss",    cov_msg.cp_miss.get_inst_coverage());
    end
    cov_line("cg_msg.side",    cov_msg.cp_side.get_inst_coverage());
    cov_line("cg_msg.asset",   cov_msg.cp_asset.get_inst_coverage());
    cov_line("cg_msg.depth",   cov_msg.cp_depth.get_inst_coverage());
    cov_line("cg_msg.out",     cov_msg.cp_out.get_inst_coverage());
    cov_line("cg_msg.x_depth", cov_msg.x_type_depth.get_inst_coverage());
    cov_line("cg_msg.x_red",   cov_msg.x_reduce_side.get_inst_coverage());
    cov_line("cg_pkt.phase",   cov_pkt.cp_phase.get_inst_coverage());
    cov_line("cg_pkt.err",     cov_pkt.cp_err.get_inst_coverage());
    cov_line("cg_pkt.nmsg",    cov_pkt.cp_nmsg.get_inst_coverage());
    cov_line("cg_pkt.ifg",     cov_pkt.cp_ifg.get_inst_coverage());
    cov_line("cg_pkt.x_ifg",   cov_pkt.x_phase_ifg.get_inst_coverage());
    cov_line("cg_dec.dec",     cov_dec.cp_dec.get_inst_coverage());
    cov_line("cg_dec.inv",     cov_dec.cp_inv.get_inst_coverage());
    cov_line("cg_dec.x_inv",   cov_dec.x_dec_inv.get_inst_coverage());
    cov_line("cg_gate.result", cov_gate.cp_gate.get_inst_coverage());
    cov_line("cg_gate.side",   cov_gate.cp_side.get_inst_coverage());
    cov_line("cg_gate.x_side", cov_gate.x_side_gate.get_inst_coverage());
    cov_line("cg_pos.change",  cov_pos.cp_change.get_inst_coverage());
    $display("  coverage total: %0.1f%%",
             (cov_msg.get_inst_coverage() + cov_pkt.get_inst_coverage() +
              cov_dec.get_inst_coverage() + cov_gate.get_inst_coverage() +
              cov_pos.get_inst_coverage()) / 5.0);
  endtask

  // Main. Reset, phases S to D, the end-of-run checks, then phase R.
  initial begin
    int                 nmsg;
    int                 drops_before_c;
    int                 drops_in_c;
    string              portfolio_msg;
    seed_knobs          knobs;

    plusarg_found = $value$plusargs("SEED=%d",        SEED);
    plusarg_found = $value$plusargs("NPKT_A=%d",      N_PKT_A);
    plusarg_found = $value$plusargs("NPKT_B=%d",      N_PKT_B);
    plusarg_found = $value$plusargs("NPKT_C=%d",      N_PKT_C);
    plusarg_found = $value$plusargs("STALE_REFS=%d",  STALE_REFS);
    plusarg_found = $value$plusargs("NRST=%d",        N_RST);
    process::self().srandom(SEED);

    // The seed draws the weights, and the plusargs override them
    knobs = new();
    if (knobs.randomize() == 0) begin
      $fatal(1, "seed_knobs randomize() failed");
    end
    ERR_PCT       = knobs.err_pct;
    REPLACE_PCT   = knobs.replace_pct;
    SHARED_PCT    = knobs.shared_pct;
    plusarg_found = $value$plusargs("ERR_PCT=%d",     ERR_PCT);
    plusarg_found = $value$plusargs("REPLACE_PCT=%d", REPLACE_PCT);
    plusarg_found = $value$plusargs("SHARED_PCT=%d",  SHARED_PCT);
    if (SHARED_PCT > 100) begin
      SHARED_PCT = 100;
    end
    msg_gen              = new();
    shared_gen           = new();
    shared_gen.pct       = SHARED_PCT;
    pick_gen             = new();
    reduce_gen           = new();
    pkt_kind_gen         = new();
    err_gen              = new();
    pkt_body_gen         = new();
    fcs_gen              = new();
    restart_gen          = new();
    burst_gen            = new();
    msg_gen.w_replace      = REPLACE_PCT;
    msg_gen.w_add          = knobs.add_weight;
    pkt_kind_gen.err_pct   = ERR_PCT;
    pkt_kind_gen.w_min     = knobs.gap_min_w;
    pkt_kind_gen.w_long    = knobs.gap_long_w;
    burst_gen.max_messages = knobs.max_messages;

    $display("\n==============================================================");
    $display(" CommonTrader constrained-random integration bench");
    $display("   seed = %0d   packets = %0d/%0d/%0d (A/B/C)",
             SEED, N_PKT_A, N_PKT_B, N_PKT_C);
    $display("   error frames %0d%%, replace weight %0d, stale refs %0d, shared %0d%%",
             ERR_PCT, REPLACE_PCT, STALE_REFS, SHARED_PCT);
    $display("   add weight %0d, gap weights %0d/30/%0d, up to %0d messages, %0d restarts",
             knobs.add_weight, knobs.gap_min_w, knobs.gap_long_w, knobs.max_messages, N_RST);
    $display("==============================================================");

    sys_rst_n        = 1'b0;
    rgmii_rxd        = LINK_STATUS_IDLE;
    rgmii_rx_ctl     = 1'b0;
    hw_kill_switch_n = 1'b1;  // active low, so idle high means kill not asserted
    t_last_byte      = 0;

    reset_model();
    for (int unsigned kind = RESTART_KEY; kind <= RESTART_KEY_KILL; kind++) begin
      n_restart[restart_e'(kind)] = 0;
    end
    for (int t = M_ADD; t <= M_REPLACE; t++) begin
      n_type[itch_e'(t)] = 0;
    end
    for (int e = E_NONE; e <= E_PROTO; e++) begin
      n_err[err_e'(e)] = 0;
    end
    for (int unsigned phase = PH_S; phase <= PH_R; phase++) begin
      frames_in[phase_e'(phase)] = 0;
    end
    for (int unsigned decision = D_BUY; decision <= D_NONE; decision++) begin
      n_dec[dec_e'(decision)] = 0;
    end
    for (int unsigned result = G_PASS; result <= G_BAD; result++) begin
      n_gate[gate_e'(result)] = 0;
    end
    for (int unsigned change = PC_FLAT_LONG; change <= PC_SHORT_LONG; change++) begin
      n_pos[pos_e'(change)] = 0;
    end

    #10_000;  // reset key held 10 us, longer than the 5 us SIM_FAST_TIMERS debounce
    sys_rst_n = 1'b1;

    // phy_rst_n (RX and TX MAC side) is released after core_rst_n, so wait for both
    wait(dut.core_rst_n && dut.phy_rst_n);
    brought_up = 1'b1;
    @(posedge dut.core_clk);

    start_directed();

    // Phase A. Mixed random traffic, random gaps and error frames.
    $display("\n[Phase A] mixed random traffic, random gaps, %0d%% error frames", ERR_PCT);
    cur_phase = PH_A;
    for (int p = 0; p < N_PKT_A; p++) begin
      err_e err;
      if (pkt_kind_gen.randomize() == 0) begin
        $fatal(1, "pkt_kind randomize() failed");
      end
      err = E_NONE;
      if (pkt_kind_gen.is_err) begin
        if (err_gen.randomize() == 0) begin
          $fatal(1, "err_pick randomize() failed");
        end
        err = err_gen.err;
      end
      pkt_body_gen.ifg_kind = pkt_kind_gen.ifg_kind;
      pkt_body_gen.nmsg_lo  = 1;
      pkt_body_gen.nmsg_hi  = knobs.max_messages;
      if (pkt_body_gen.randomize() == 0) begin
        $fatal(1, "pkt_body randomize() failed");
      end
      run_packet(PH_A, pkt_body_gen.nmsg, pkt_body_gen.ifg, err, MODE_MIX, $sformatf("A pkt %0d", p));
    end

    topup();
    rare_topup();

    // Phase B. Dense packets of Deletes, the shortest ITCH message, at the minimum gap, for the
    // tightest msg_done spacing. Adds refill the books when fewer than 6 orders can be targeted.
    $display("\n[Phase B] minimum inter-frame gap, dense Delete packets");
    cur_phase = PH_B;
    for (int p = 0; p < N_PKT_B; p++) begin
      int target_refs[$];
      targets(target_refs);
      if (target_refs.size() < 6) begin
        run_packet(PH_B, 12, MIN_IFG, E_NONE, MODE_ADD, $sformatf("B refill %0d", p));
      end else begin
        pkt_body_gen.ifg_kind = IFG_MIN;
        pkt_body_gen.nmsg_lo  = 6;
        pkt_body_gen.nmsg_hi  = (target_refs.size() < 16) ? target_refs.size() : 16;
        if (pkt_body_gen.randomize() == 0) begin
          $fatal(1, "pkt_body randomize() failed");
        end
        run_packet(PH_B, pkt_body_gen.nmsg, MIN_IFG, E_NONE, MODE_DEL, $sformatf("B deletes %0d", p));
      end
    end

    // Phase C. Adds and Deletes at two prices far above the pool flip the best bid on every
    // message, so the engine sells on most Adds and buys on most Deletes, whatever book and
    // position phases A and B left. A resting ask keeps buys possible. Each order stays under
    // the gateway's value cap, so orders reach the drop path.
    $display("\n[Phase C] best-bid flip on every message, minimum gap");
    cur_phase = PH_C;
    drops_before_c = int'(order_drop_count);
    add_resting(0, SIDE_ASK, PHASE_C_ASK_PRICE, PHASE_C_ASK_QTY, PH_C, "C resting ask");
    for (int p = 0; p < N_PKT_C; p++) begin
      send_flip_packet(E_NONE, $sformatf("C pkt %0d", p));
    end

    drain();
    drops_in_c = int'(order_drop_count) - drops_before_c;

    // A bad frame that catches an order, if phase A sent none
    bad_frame_drop();

    // Phase D. A rate-limited burst, then the kill switch.
    $display("\n[Phase D] full queue, empty token bucket, then the kill switch");
    kill_directed();

    $display("\n  phase C orders dropped: %0d", drops_in_c);
    $display("  total orders dropped  : %0d", int'(order_drop_count));
    $display("  egress frames         : %0d (S %0d, A %0d, B %0d, C %0d, D %0d), %0d buy / %0d sell",
             frames_checked, frames_in[PH_S], frames_in[PH_A], frames_in[PH_B], frames_in[PH_C],
             frames_in[PH_D], n_side_buy, n_side_sell);
    if (frames_checked > 0) begin
      $display("  latency telemetry     : %0d..%0d ticks", lat_min, lat_max);
      $display("  %s", lat.report());
    end
    $display("  messages              : A %0d, D %0d, E %0d, X %0d, U %0d",
             n_type[M_ADD], n_type[M_DELETE], n_type[M_EXEC], n_type[M_CANCEL],
             n_type[M_REPLACE]);
    $display("  packets by error type : none %0d, fcs %0d, udp_csum %0d, port %0d, ethertype %0d, proto %0d",
             n_err[E_NONE], n_err[E_FCS], n_err[E_UDP_CSUM], n_err[E_PORT],
             n_err[E_ETHERTYPE], n_err[E_PROTO]);
    $display("  decisions             : %0d buy / %0d sell / %0d none",
             n_dec[D_BUY], n_dec[D_SELL], n_dec[D_NONE]);
    $display("  gateway results       : pass %0d, value %0d, rate %0d, kill %0d, queue full %0d, bad frame %0d",
             n_gate[G_PASS], n_gate[G_VALUE], n_gate[G_RATE], n_gate[G_KILL], n_gate[G_QFULL],
             n_gate[G_BAD]);
    $display("  position changes      : flat>long %0d, flat>short %0d, long>flat %0d, short>flat %0d, long>short %0d, short>long %0d",
             n_pos[PC_FLAT_LONG], n_pos[PC_FLAT_SHORT], n_pos[PC_LONG_FLAT], n_pos[PC_SHORT_FLAT],
             n_pos[PC_LONG_SHORT], n_pos[PC_SHORT_LONG]);
    $display("  live orders left      : %0d", live_refs.size());
    $display("  book events           : %0d agg adds, %0d shared-level kept, %0d reduce misses, %0d over-cancels",
             n_agg, n_kept, n_miss, n_over);

    // End-of-run checks
    $display("\n[Checks]");
    check_int("P1 packets with a ToB mismatch (per asset)", tob_mismatches, 0);
    check_int("F  egress frames with a defect",      frame_defects,  0);
    check_int("F8 accepted orders without a frame",  orders.waiting(), 0);
    portfolio_msg = orders.portfolio_error(dut.portfolio);
    check("F9 portfolio matches the accepted orders", portfolio_msg == "", portfolio_msg);
    check_int("I1 RX CDC FIFO never back-pressured", inv_rx_stall,   0);
    $display("  longest upd_tvalid wait: %0d cycles", stall_max);
    check_int("I2 upd_tvalid never waited > 9 cycles", inv_book_stall, 0);
    check_int("I3 tob_updated never asserted while busy", inv_upd_busy, 0);
    check_int("I4 no X on telemetry or top-of-book", inv_x_seen,     0);
    check_int("C1 TX CDC FIFO never overflowed",     int'(tx_fifo_overflow), 0);
    check_min("C2 orders dropped during phase C", drops_in_c, 1);
    check_min("C3 egress frames checked",            int'(frames_checked), 1);
    check_int("C5 book reduce_miss_count vs model",
              int'(dut.u_order_book.reduce_miss_count),
              (n_miss > 32'h0000_FFFF) ? 32'h0000_FFFF : int'(n_miss));
    if (SHARED_PCT != 0) begin
      check_min("C6 Adds aggregated into a level",     int'(n_agg),  1);
      check_min("C6 shared level kept, order died",    int'(n_kept), 1);
    end
    if (STALE_REFS != 0) begin
      check_min("C6 reduce misses",                    int'(n_miss), 1);
    end
    check_min("C6 over-cancels (N > remaining)",     int'(n_over), 1);
    check_min("C6 Replaces",                         int'(n_type[M_REPLACE]), 1);
    check_int("C7 orders that failed max quantity or blacklist", int'(n_early), 0);
    $display("  bad frames sent %0d (fcs %0d, udp_csum %0d); frame_bad %0d, frame_good %0d; corrupt drops %0d",
             n_err[E_FCS] + n_err[E_UDP_CSUM], n_err[E_FCS], n_err[E_UDP_CSUM],
             n_frame_bad_seen, n_frame_good_seen, int'(dut.u_risk.corrupt_drop_count));
    check_int("B1 orders at the TX Generator from a bad frame", n_bad_leak, 0);
    check_int("B2 frame_bad pulses vs bad frames sent",
              n_frame_bad_seen, int'(n_err[E_FCS] + n_err[E_UDP_CSUM]));

    // Only E_FCS flips the FCS, the other error types keep a good one
    check_int("B2b rx_bad_frame_count vs bad-FCS frames sent",
              int'(dut.rx_bad_frame_count), int'(n_err[E_FCS]));
    check_int("B3 frame_good pulses vs good frames sent",
              n_frame_good_seen, int'(n_err[E_NONE]));
    check_min("B4 orders dropped as corrupt",
              int'(dut.u_risk.corrupt_drop_count), 1);

    $display("\n[Coverage]");
    report_coverage();

    if (N_RST > 0) begin
      restart_phase();
    end

    $display("\n==============================================================");
    $display("  commontrader_crv_tb : %0d checks, %0d failures", checks, errors);
    if (errors == 0) begin
      $display("  RESULT: ALL TESTS PASSED");
    end else begin
      $display("  RESULT: %0d FAILURE(S)  (reproduce with +SEED=%0d)",
               errors, SEED);
    end
    $display("==============================================================\n");
    $finish;
  end

  // Watchdog
  initial begin
    #200_000_000;
    $display("  [FAIL] watchdog timeout");
    $display("  commontrader_crv_tb : %0d checks, %0d failures", checks, errors + 1);
    $display("  RESULT: TIMEOUT");
    $finish;
  end

endmodule
