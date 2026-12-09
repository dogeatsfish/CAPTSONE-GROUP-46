//==============================================================================
// commontrader_crv_tb  -  constrained-random full-chip integration bench
//
// The directed integration bench proves one hand-built packet produces one
// correct OUCH order. This one randomises the content, shape and timing of the
// traffic and checks properties that hold regardless of what the strategy
// decides.
//
// WHY NOT A GOLDEN MODEL OF THE WHOLE CHIP
//   Modelling ITCH decode + book + EMA strategy + six risk checks + OUCH
//   encoding is a large model, and a buggy model produces false failures that
//   cost more than the bugs they find. A mismatch at the RGMII pins is also six
//   blocks away from its cause.
//
//   So this bench models the parser's order table and the order book, and
//   otherwise checks INVARIANTS: properties that say "the machine never entered
//   an illegal state", which need no knowledge of what the correct order would
//   have been.
//
//------------------------------------------------------------------------------
// STIMULUS: SV classes, randomize(), constraint blocks
//   msg_kind   weighted message type (Add / Delete / Execute / Cancel, plus
//              Replace with +REPLACE_PCT), how an Execute/Cancel reduces the
//              order (partial / exact / more than it has), side, asset
//   shared_kind  new price shared with a live order, or a fresh one
//   pick_body  which live order or which price, and the share count
//   reduce_amt the Execute/Cancel share count, given the order's shares
//   pkt_kind   weighted error-frame type and inter-frame-gap class
//   pkt_body   message count and exact inter-frame gap
//
//   Weighted (`dist`) variables sit alone in the *_kind classes, which are
//   randomised first. On xsim 2025.2 a dist variable that appears in any other
//   constraint loses its weights (see order_book_crv_tb's header).
//
//   +SEED seeds the main process; every object is created from it, so a run is
//   reproducible from the seed it prints.
//
//------------------------------------------------------------------------------
// STIMULUS CONSTRAINTS
//   Order references come from a recycled pool of 1..REF_POOL-1 (1023). The
//   parser indexes its order table with the low 10 bits, so two live orders
//   never share a table slot. A reference is reused only after its order is
//   dead, oldest first.
//
//   Several live orders may share one {asset, side, price}. +SHARED_PCT
//   (default 20) is the percent of Adds and Replace new prices that pick a
//   price already held by a live order on that side, with its level still in
//   the book. The book adds the quantity to that level.
//
//   The parser sends Delete/Cancel/Execute as a REDUCE by min(N, remaining
//   shares); Delete uses all remaining shares. The book subtracts it from the
//   level and removes the level when its quantity is <= the reduce. So an order
//   can die while its level stays (other orders hold it).
//
//   +STALE_REFS (default 1): orders whose level was evicted (book full) are
//   also targeted. The book ignores the REDUCE and counts it in
//   reduce_miss_count (C5). If a later Add re-creates that price, the stale
//   order's reduce hits the new level; the model does the same.
//
//   Replace (+REPLACE_PCT, default 10): REDUCE the old order's remaining shares
//   at the old price, then ADD the new price. The second beat waits for the book.
//
// ERROR FRAMES (phase A, +ERR_PCT percent of packets, default 20)
//   E_FCS       bad Ethernet FCS. The RX MAC is cut-through, so the messages
//               still reach the book (the model applies them). Orders wait in
//               the Risk Gateway queue; the parser's frame_bad pulse drops
//               them, so none reaches the TX Generator (check B1).
//   E_UDP_CSUM  bad UDP checksum: same, via frame_bad.
//   E_PORT      UDP destination port 50002: the parser filter drops it.
//   E_ETHERTYPE EtherType 0x86DD (IPv6): the RX MAC filter drops it.
//   E_PROTO     IPv4 protocol 6 (TCP): the parser filter drops it.
//   A filtered frame carries Adds and Deletes that are NOT applied to the
//   model, so if a filter leaks, the next top-of-book check fails.
//
// PHASES
//   A  mixed random traffic, random gaps, error frames
//   B  minimum inter-frame gap: packets of 6-16 back-to-back 19-byte Deletes
//      (the tightest msg_done spacing the parser sees), with refill packets
//      of Adds when the books run low
//   C  one asset's best bid flips on every message, so the Alpha Engine fires
//      on nearly every update: drop path and TX FIFO depth
//
//   Parameters: ENGINE_RATE_LIMIT 0 and RISK_RATE_PERIOD 64 cycles (one token
//   per ~284 ns, bucket depth 16) so phase C produces a real order burst. The
//   board default refills one token per ms, which would stop orders after the
//   first 16. The bench keeps 16 tokens with this fast refill so phase C
//   produces an order burst.
//
//------------------------------------------------------------------------------
// CHECKS (every compare below adds to the check count)
//   Per packet, all phases, SETTLE_NS after its last byte:
//     P1  every asset's top of book matches the reference model
//   Per egress frame (ct_tb_pkg::check_egress_frame plus):
//     F1  length, preamble, SFD
//     F2  Ethernet, IPv4 (incl. header checksum) and UDP fields
//     F3  OUCH Enter Order fields, quantity 1..LOT_SIZE, known ticker
//     F4  802.3 FCS residue
//     F5  UserRefNum strictly increasing
//     F6  latency telemetry inside [LAT_MIN, LAT_MAX + longest frame + queue
//         drain] core ticks (orders wait for the frame verdict; see below)
//     F7  latency of each order <= max(LAT_MAX, stamp-to-end-of-ITS-frame +
//         LAT_END_C) + its wait for the TX Generator (ct_tb_pkg::lat_tracker)
//   Continuous invariants (counted every cycle):
//     I1  RX CDC FIFO never back-pressures the RX MAC
//     I2  parser's upd_tvalid never waits for upd_tready more than 9 cycles
//     I3  tob_updated never asserts while that book is busy
//     I4  no X on the telemetry or top-of-book buses after reset
//   End of run:
//     C1  TX CDC FIFO never overflowed
//     C2  orders were dropped during phase C (the drop path was reached)
//     C3  at least one egress frame was checked
//     C4  every coverage bin was hit (cg_msg, cg_pkt)
//     C5  the book's reduce_miss_count equals the model's count of misses
//     C6  seen at least once: an Add aggregated into a level, a reduce that
//         killed an order but kept a shared level, a reduce miss, an
//         over-cancel (N > remaining), a Replace
//   Bad frames (independent of the gateway; see TODO "Orders can leave before
//   a bad frame is detected"):
//     B1  no order handed to the TX Generator carries the timestamp of a book
//         update from a bad frame (recorded within the last 20,000 cycles)
//     B2  frame_bad pulses = bad frames sent that pass the packet filter
//     B3  frame_good pulses = good frames sent
//     B4  at least one order was dropped as corrupt (B1 is not vacuous)
//==============================================================================

`timescale 1ns/1ps

module commontrader_crv_tb
  import ct_pkg::*;
  import ct_tb_pkg::*;
;

  //--------------------------------------------------------------------------
  // Knobs
  //--------------------------------------------------------------------------
  int unsigned SEED        = 32'hBEEF0001;
  int unsigned N_PKT_A     = 80;     // phase A packets
  int unsigned N_PKT_B     = 20;     // phase B packets
  int unsigned N_PKT_C     = 30;     // phase C packets
  int unsigned ERR_PCT     = 20;     // phase A error frames, percent
  int unsigned REPLACE_PCT = 10;     // Replace weight (see header)
  int unsigned STALE_REFS  = 1;      // 1: target orders evicted from the book
  int unsigned SHARED_PCT  = 20;     // Adds that join a live order's price

  localparam int REF_POOL    = 1024; // refs 1..1023 (parser table is 1024 deep)
  localparam int PRICE_TICKS = 20;   // > NUM_LEVELS so books can fill and evict
  localparam int PRICE_BASE  = 2000;
  localparam int PRICE_STEP  = 350;
  localparam int MIN_IFG     = 12;   // Ethernet minimum, in RGMII byte times
  localparam realtime SETTLE_NS = 320.0;  // last byte -> book committed

  //--------------------------------------------------------------------------
  // Transaction classes
  //--------------------------------------------------------------------------
  typedef enum int { M_ADD, M_DELETE, M_EXEC, M_CANCEL, M_REPLACE } itch_e;
  typedef enum int { R_PARTIAL, R_EXACT, R_OVER } reduce_e;
  typedef enum int { E_NONE, E_FCS, E_UDP_CSUM, E_PORT, E_ETHERTYPE, E_PROTO } err_e;
  typedef enum int { IFG_MIN, IFG_SHORT, IFG_LONG } ifg_e;
  typedef enum int { PH_A, PH_B, PH_C } phase_e;

  class msg_kind;
    int unsigned w_replace = 0;
    rand itch_e       t;
    rand reduce_e     how;
    rand bit          side;
    rand int unsigned asset;
    rand bit          worst;           // on a full book, add below the last level
    constraint c_t   { t dist { M_ADD := 55, M_DELETE := 15, M_EXEC := 15,
                                M_CANCEL := 10, M_REPLACE := w_replace }; }
    constraint c_how { how dist { R_PARTIAL := 60, R_EXACT := 30, R_OVER := 10 }; }
    constraint c_w   { worst dist { 1 := 10, 0 := 90 }; }
    // Asset 0 gets 40% of the Adds so its books fill up and evict; the rest
    // share 60%.
    constraint c_a   { asset dist { 0 := 40, [1:NUM_ASSETS-1] :/ 60 }; }
  endclass

  class shared_kind;
    int unsigned pct = 20;
    rand bit shared;
    constraint c_sh { shared dist { 1 := pct, 0 := 100 - pct }; }
  endclass

  class pick_body;
    int n_pick;                        // candidates; set before randomize()
    rand int unsigned      pick;
    rand logic [QTY_W-1:0] shares;
    constraint c_pick { (n_pick >  0) -> pick < n_pick;
                        (n_pick == 0) -> pick == 0; }
    constraint c_sh   { shares inside {[20:400]}; }
  endclass

  class reduce_amt;
    reduce_e          how;
    logic [QTY_W-1:0] cur;             // the order's shares; set before randomize()
    rand logic [QTY_W-1:0] taken;
    constraint c_taken {
      (how == R_PARTIAL && cur > 1)  -> taken inside {[1:cur-1]};
      (how == R_EXACT || cur <= 1)   -> taken == cur;
      (how == R_OVER  && cur > 1)    -> taken inside {[cur+1:cur+200]};
    }
  endclass

  class pkt_kind;
    int unsigned err_pct = 20;
    rand bit   is_err;
    rand ifg_e ifg_kind;
    constraint c_err { is_err dist { 1 := err_pct, 0 := 100 - err_pct }; }
    constraint c_ifg { ifg_kind dist { IFG_MIN := 40, IFG_SHORT := 30, IFG_LONG := 30 }; }
  endclass

  // Which error, randomised only for error frames. randc walks every type
  // before repeating one, so five error frames cover all five.
  class err_pick;
    randc err_e err;
    constraint c_err { err != E_NONE; }
  endclass

  class pkt_body;
    ifg_e ifg_kind;
    int   nmsg_lo, nmsg_hi;
    rand int unsigned ifg;
    rand int unsigned nmsg;
    constraint c_ifg  { (ifg_kind == IFG_MIN)   -> ifg == MIN_IFG;
                        (ifg_kind == IFG_SHORT) -> ifg inside {[MIN_IFG+1:40]};
                        (ifg_kind == IFG_LONG)  -> ifg inside {[41:200]}; }
    constraint c_nmsg { nmsg inside {[nmsg_lo:nmsg_hi]}; }
  endclass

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
  always #4 rgmii_rx_clk = ~rgmii_rx_clk;   // 125 MHz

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
    .ENGINE_RATE_LIMIT(0),
    .RISK_RATE_PERIOD(64),     // see header: lets phase C burst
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

  task automatic check_int(input string name, input int got, input int exp);
    checks++;
    if (got !== exp) begin
      errors++;
      $display("  [FAIL] %-46s got %0d, expected %0d", name, got, exp);
    end else begin
      $display("  [ ok ] %-46s %0d", name, got);
    end
  endtask

  task automatic check_min(input string name, input int got, input int lo);
    checks++;
    if (got < lo) begin
      errors++;
      $display("  [FAIL] %-46s got %0d, expected >= %0d", name, got, lo);
    end else begin
      $display("  [ ok ] %-46s %0d", name, got);
    end
  endtask

  //--------------------------------------------------------------------------
  // Continuous invariant monitors. They only write counters; the test process
  // reads them at the end.
  //--------------------------------------------------------------------------
  int inv_rx_stall   = 0;
  int inv_book_stall = 0;   // cycles beyond 9 that upd_tvalid waited
  int stall_run      = 0;
  int stall_max      = 0;
  int inv_upd_busy   = 0;
  int inv_x_seen     = 0;

  always @(negedge rgmii_rx_clk)
    if (sys_rst_n && dut.mac_tvalid && !dut.rx_fifo_wr_ready) inv_rx_stall++;

  always @(negedge dut.core_clk) begin
    if (dut.core_rst_n) begin
      if (dut.upd_tvalid && !dut.upd_tready) begin
        stall_run++;
        if (stall_run > stall_max) stall_max = stall_run;
        if (stall_run > 9) inv_book_stall++;
      end else
        stall_run = 0;

      // A top-of-book strobe while that book is still mid-update would let the
      // Alpha Engine sample a torn top of book.
      for (int a = 0; a < NUM_ASSETS; a++)
        if (dut.tob_updated[a] && dut.book_busy[a]) inv_upd_busy++;

      if ((^order_drop_count === 1'bx) || (^{tx_fifo_overflow, ts_wrapped} === 1'bx))
        inv_x_seen++;
      for (int a = 0; a < NUM_ASSETS; a++)
        if ((^dut.tob_bid_price[a] === 1'bx) || (^dut.tob_ask_price[a] === 1'bx))
          inv_x_seen++;
    end
  end

  //--------------------------------------------------------------------------
  // B1-B3: bad-frame monitor. Uses only the parser's frame_* pulses, the book
  // update stream and the gateway output, not the gateway's own drop logic.
  //
  // Every book update the parser emits is remembered by its timestamp until
  // the frame's verdict pulse. On frame_bad those stamps are kept; a later
  // order handed to the TX Generator with one of them was made from a bad
  // frame. Timestamps are 16 bits and wrap, so a stamp only counts for
  // BAD_STAMP_AGE cycles.
  //--------------------------------------------------------------------------
  localparam int BAD_STAMP_AGE = 20_000;

  int pend_stamp [$];       // updates since the last verdict pulse
  int bad_stamp  [$];       // stamps from bad frames
  int bad_cycle  [$];       // cycle number each bad stamp was recorded
  int mon_cycle        = 0;
  int n_frame_bad_seen  = 0;
  int n_frame_good_seen = 0;
  int n_bad_leak        = 0;   // orders at the TX Generator from a bad frame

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
        foreach (bad_stamp[i])
          if (bad_stamp[i] == int'(tr.timestamp)) begin
            n_bad_leak++;
            $display("  [FAIL] B1 order with timestamp %0d reached the TX Generator, from a bad frame (%0d cycles ago)",
                     tr.timestamp, mon_cycle - bad_cycle[i]);
            break;
          end
      end
    end
  end

  //--------------------------------------------------------------------------
  // Reference model: the parser's order table and the price-level books
  //--------------------------------------------------------------------------
  bit                 o_live   [REF_POOL];
  int                 o_asset  [REF_POOL];
  bit                 o_side   [REF_POOL];
  logic [PRICE_W-1:0] o_price  [REF_POOL];
  logic [QTY_W-1:0]   o_shares [REF_POOL];

  int free_refs [$];                 // dead refs, oldest first
  int live_refs [$];                 // live refs, unordered

  ref_book bk [NUM_ASSETS][2];

  function automatic int alloc_ref();
    if (free_refs.size() == 0) return 0;
    return free_refs.pop_front();
  endfunction

  function automatic void ref_born(int r, int a, bit s,
                                   logic [PRICE_W-1:0] px, logic [QTY_W-1:0] sh);
    o_live[r]   = 1'b1;
    o_asset[r]  = a;
    o_side[r]   = s;
    o_price[r]  = px;
    o_shares[r] = sh;
    live_refs.push_back(r);
  endfunction

  function automatic void ref_died(int r);
    o_live[r] = 1'b0;
    for (int i = 0; i < live_refs.size(); i++)
      if (live_refs[i] == r) begin
        live_refs[i] = live_refs[live_refs.size()-1];
        void'(live_refs.pop_back());
        break;
      end
    free_refs.push_back(r);
  endfunction

  // Counters for the C5/C6 checks.
  int unsigned n_miss = 0;           // reduces for a price not in the book
  int unsigned n_kept = 0;           // order died, shared level stayed
  int unsigned n_over = 0;           // Execute/Cancel N above remaining
  int unsigned n_agg  = 0;           // Adds that joined an existing level

  // Reduce a live order by min(n, its remaining shares) at its price, and
  // update the order table. The book subtracts by price, whatever order
  // created the level.
  function automatic book_out_e reduce_order(int r, logic [QTY_W-1:0] n);
    logic [QTY_W-1:0] q;
    int               idx;
    book_out_e        b;
    q = (n > o_shares[r]) ? o_shares[r] : n;
    b = bk[o_asset[r]][o_side[r]].reduce(o_price[r], q, idx);
    if (n > o_shares[r]) n_over++;
    if (b == OP_MISS) n_miss++;
    if (q == o_shares[r]) begin
      if (b == MOD_HIT) n_kept++;
      ref_died(r);
    end else
      o_shares[r] = o_shares[r] - q;
    return b;
  endfunction

  // Prices of live orders on {a, s} whose level is still in the book.
  function automatic void shared_prices(int a, bit s, output logic [PRICE_W-1:0] p[$]);
    p = {};
    foreach (live_refs[i])
      if (o_asset[live_refs[i]] == a && o_side[live_refs[i]] == s &&
          bk[a][s].has(o_price[live_refs[i]]))
        p.push_back(o_price[live_refs[i]]);
  endfunction

  // Live orders that may be targeted (see STIMULUS CONSTRAINTS).
  function automatic void targets(output int t[$]);
    t = {};
    foreach (live_refs[i]) begin
      int r;
      r = live_refs[i];
      if (STALE_REFS != 0 || bk[o_asset[r]][o_side[r]].has(o_price[r]))
        t.push_back(r);
    end
  endfunction

  // Prices from the pool with no level in the book on {a, s}. A stale order
  // may still hold one of them; a new Add re-creates the level.
  function automatic void free_prices(int a, bit s, output logic [PRICE_W-1:0] p[$]);
    p = {};
    for (int i = 0; i < PRICE_TICKS; i++) begin
      logic [PRICE_W-1:0] px;
      px = PRICE_W'(PRICE_BASE + PRICE_STEP * i);
      if (!bk[a][s].has(px)) p.push_back(px);
    end
  endfunction

  //--------------------------------------------------------------------------
  // Coverage
  //--------------------------------------------------------------------------
  covergroup cg_msg with function sample(itch_e t, reduce_e how, bit side, int asset,
                                         int depth, book_out_e out);
    option.per_instance = 1;
    cp_type   : coverpoint t     { bins add = {M_ADD}; bins del = {M_DELETE};
                                   bins exec = {M_EXEC}; bins cancel = {M_CANCEL}; }
    cp_repl   : coverpoint t     { bins replace = {M_REPLACE}; }
    cp_reduce : coverpoint how iff (t == M_EXEC || t == M_CANCEL);
    cp_side   : coverpoint side  { bins bid = {SIDE_BID}; bins ask = {SIDE_ASK}; }
    cp_asset  : coverpoint asset { bins a[] = {[0:NUM_ASSETS-1]}; }
    // Depth of the target book before the message.
    cp_depth  : coverpoint depth { bins empty   = {0};
                                   bins shallow = {[1:7]};
                                   bins deep    = {[8:NUM_LEVELS-1]};
                                   bins full    = {NUM_LEVELS}; }
    // What the book did (DELETE beat for a Replace is not sampled here).
    cp_out    : coverpoint out   { bins add_new   = {ADD_NEW};
                                   bins add_evict = {ADD_EVICT};
                                   bins add_drop  = {ADD_DROP};
                                   bins modify    = {MOD_HIT};
                                   bins remove    = {DEL_HIT}; }
    // Weight 0: reported only when +SHARED_PCT / +STALE_REFS ask for them.
    cp_agg    : coverpoint out   { option.weight = 0; bins add_agg = {ADD_AGG}; }
    cp_miss   : coverpoint out   { option.weight = 0; bins miss = {OP_MISS}; }
    x_type_depth : cross cp_type, cp_depth {
      // A targeted order's level is in the book, so its book is never empty.
      ignore_bins no_target = binsof(cp_type) intersect {M_DELETE, M_EXEC, M_CANCEL} &&
                              binsof(cp_depth.empty);
    }
    x_reduce_side : cross cp_reduce, cp_side;
  endgroup

  covergroup cg_pkt with function sample(phase_e ph, err_e err, int nmsg, int ifg);
    option.per_instance = 1;
    cp_phase : coverpoint ph;
    cp_err   : coverpoint err;
    cp_nmsg  : coverpoint nmsg { bins one = {1}; bins few = {[2:4]};
                                 bins many = {[5:8]}; bins dense = {[9:16]}; }
    cp_ifg   : coverpoint ifg  { bins minimum = {MIN_IFG}; bins short_gap = {[MIN_IFG+1:40]};
                                 bins long_gap = {[41:200]}; }
    x_phase_ifg : cross cp_phase, cp_ifg {
      // Phases B and C always run at the minimum gap.
      ignore_bins fixed_gap = binsof(cp_phase) intersect {PH_B, PH_C} &&
                              !binsof(cp_ifg.minimum);
    }
  endgroup

  cg_msg cov_msg = new();
  cg_pkt cov_pkt = new();

  // Hits per bin of x_type_depth (type add/del/exec/cancel x depth empty/shallow/
  // deep/full), so the generator can aim at bins still empty.
  int x_hit [4][4];
  // Directed top-up: when f_type >= 0, gen_message builds that type (itch_e) on
  // book {f_a, f_s} (f_a < 0: any) whose depth is in bin f_bin (< 0: any).
  int f_type = -1, f_a = -1, f_bin = -1;
  bit f_s    = 1'b0;

  function automatic int depth_bin(int depth);
    return (depth == 0) ? 0 : (depth < 8) ? 1 : (depth < NUM_LEVELS) ? 2 : 3;
  endfunction

  int out_hit [book_out_e];   // hits per book outcome of an Add
  bit f_worst = 1'b0;         // top-up: Add below the last level of a full book

  function automatic void x_note(itch_e t, int depth, book_out_e bo);
    if (t != M_REPLACE) x_hit[int'(t)][depth_bin(depth)]++;
    if (t == M_ADD) out_hit[bo]++;
  endfunction

  //--------------------------------------------------------------------------
  // Packet builder
  //--------------------------------------------------------------------------
  // Host 192.168.0.2 -> FPGA 192.168.0.1, UDP port 50001 (parser packet filter).
  localparam logic [31:0] SRC_IP   = HOST_IP;
  localparam logic [31:0] DST_IP   = FPGA_IP;
  localparam logic [15:0] SRC_PORT = 16'd1234;
  localparam logic [15:0] DST_PORT = 16'd50001;

  logic [7:0] pkt [0:2047];
  int         pkt_len;

  task automatic put8 (input logic [7:0]  v); pkt[pkt_len] = v; pkt_len++; endtask
  task automatic put16(input logic [15:0] v); put8(v[15:8]);   put8(v[7:0]);   endtask
  task automatic put32(input logic [31:0] v); put16(v[31:16]); put16(v[15:0]); endtask
  task automatic put48(input logic [47:0] v); put16(v[47:32]); put32(v[31:0]); endtask
  task automatic put64(input logic [63:0] v); put32(v[63:32]); put32(v[31:0]); endtask

  task automatic build_encap();
    pkt_len = 0;
    put8(8'h45); put8(8'h00);
    put16(16'd0); put16(16'd0); put16(16'h4000);
    put8(8'd64); put8(8'd17);
    put16(16'd0);
    put32(SRC_IP); put32(DST_IP);
    put16(SRC_PORT); put16(DST_PORT);
    put16(16'd0); put16(16'd0);
    for (int i = 0; i < 10; i++) put8(8'h20);
    put64(64'd1);
    put16(16'd0);                       // message count, patched by finalize
  endtask

  task automatic itch_add(input int locate, input int rf, input bit side,
                          input logic [31:0] shares, input logic [31:0] price);
    put16(16'd36);
    put8("A"); put16(16'(locate)); put16(16'd0); put48(48'd0);
    put64(64'(rf)); put8(side == SIDE_BID ? "B" : "S"); put32(shares);
    put64(64'h4141414120202020);
    put32(price);
  endtask

  task automatic itch_delete(input int locate, input int rf);
    put16(16'd19);
    put8("D"); put16(16'(locate)); put16(16'd0); put48(48'd0); put64(64'(rf));
  endtask

  task automatic itch_exec(input int locate, input int rf, input logic [31:0] sh);
    put16(16'd31);
    put8("E"); put16(16'(locate)); put16(16'd0); put48(48'd0);
    put64(64'(rf)); put32(sh); put64(64'd0);
  endtask

  task automatic itch_cancel(input int locate, input int rf, input logic [31:0] sh);
    put16(16'd23);
    put8("X"); put16(16'(locate)); put16(16'd0); put48(48'd0);
    put64(64'(rf)); put32(sh);
  endtask

  task automatic itch_replace(input int locate, input int orf, input int nrf,
                              input logic [31:0] sh, input logic [31:0] px);
    put16(16'd35);
    put8("U"); put16(16'(locate)); put16(16'd0); put48(48'd0);
    put64(64'(orf)); put64(64'(nrf)); put32(sh); put32(px);
  endtask

  // Patch lengths, message count and checksum; apply the IP/UDP-level errors.
  task automatic finalize_packet(input int nmsg, input err_e err);
    int unsigned sum;
    int          udp_l;
    logic [15:0] csum;
    logic [7:0]  hi, lo;

    pkt[46] = 8'(nmsg >> 8);   pkt[47] = 8'(nmsg);
    pkt[2]  = 8'(pkt_len >> 8); pkt[3]  = 8'(pkt_len);
    udp_l   = pkt_len - 20;
    pkt[24] = 8'(udp_l >> 8);   pkt[25] = 8'(udp_l);
    pkt[26] = 8'h00;            pkt[27] = 8'h00;
    if (err == E_PORT) begin
      pkt[22] = 8'(16'(DST_PORT + 1) >> 8);
      pkt[23] = 8'(DST_PORT + 1);
    end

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
    if (csum == 16'h0000) csum = 16'hFFFF;
    if (err == E_UDP_CSUM) begin
      csum = csum ^ 16'h0101;           // still non-zero (0 would mean "none")
      if (csum == 16'h0000) csum = 16'h0202;
    end
    pkt[26] = csum[15:8];  pkt[27] = csum[7:0];
    if (err == E_PROTO) pkt[9] = 8'd6;  // after the checksum: IPv4 says TCP
  endtask

  //--------------------------------------------------------------------------
  // RGMII driver -- nibbles change mid-phase, never on the clock edge.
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

  realtime t_last_byte;
  int      max_frame_bytes = 0;   // longest frame sent on the wire (for the F6 bound)
  lat_tracker lat = new();        // F7: latency bound from each order's own frame
  realtime t_first_byte;

  always @(negedge dut.core_clk)
    if (dut.core_rst_n) lat.clk(dut.tx_tvalid, dut.trade_tready, $realtime);

  task automatic send_packet(input int ifg_cycles, input err_e err);
    logic [7:0]  frame [0:2047];
    int          flen_l;
    logic [31:0] crc;

    for (int i = 0; i < 6;  i++) frame[i] = 8'hAA;
    for (int i = 6; i < 12; i++) frame[i] = 8'hBB;
    if (err == E_ETHERTYPE) begin frame[12] = 8'h86; frame[13] = 8'hDD; end
    else                    begin frame[12] = 8'h08; frame[13] = 8'h00; end
    for (int i = 0; i < pkt_len; i++) frame[14 + i] = pkt[i];
    flen_l = 14 + pkt_len;
    if (flen_l + 12 > max_frame_bytes) max_frame_bytes = flen_l + 12;   // + preamble, SFD, FCS

    crc = 32'hFFFF_FFFF;
    for (int i = 0; i < flen_l; i++) crc = crc32_byte(crc, frame[i]);
    crc = ~crc;
    if (err == E_FCS) crc = crc ^ 32'h0000_0100;

    t_first_byte = $realtime;
    for (int i = 0; i < 7; i++) send_byte(8'h55);
    send_byte(8'hD5);
    for (int i = 0; i < flen_l; i++) send_byte(frame[i]);
    send_byte(crc[7:0]);  send_byte(crc[15:8]);
    send_byte(crc[23:16]); send_byte(crc[31:24]);

    @(negedge rgmii_rx_clk);
    #2;
    rgmii_rx_ctl = 1'b0;
    rgmii_rxd    = 4'h0;
    t_last_byte  = $realtime;
    lat.frame(t_first_byte, t_last_byte);
    repeat (ifg_cycles) @(posedge rgmii_rx_clk);
  endtask

  //--------------------------------------------------------------------------
  // P1: top-of-book checks, deferred so the next packet can go out at the
  // minimum gap. Each entry is the model's expected top of book right after a
  // packet, compared SETTLE_NS after that packet's last byte -- after its last
  // message has committed and well before the next packet's first message can
  // (that is at least ~800 ns later).
  //--------------------------------------------------------------------------
  class tob_snap;
    realtime due;
    string   tag;
    lvl_t    bid [NUM_ASSETS];
    lvl_t    ask [NUM_ASSETS];
  endclass

  tob_snap tob_q [$];
  int      tob_mismatches = 0;

  function automatic void queue_tob_check(string tag);
    tob_snap s;
    s     = new();
    s.due = t_last_byte + SETTLE_NS;
    s.tag = tag;
    for (int a = 0; a < NUM_ASSETS; a++) begin
      s.bid[a] = bk[a][SIDE_BID].level(0);
      s.ask[a] = bk[a][SIDE_ASK].level(0);
    end
    tob_q.push_back(s);
  endfunction

  initial begin : tob_checker
    tob_snap s;
    forever begin
      wait (tob_q.size() > 0);
      s = tob_q.pop_front();
      if ($realtime < s.due) #(s.due - $realtime);
      for (int a = 0; a < NUM_ASSETS; a++) begin
        checks++;
        if (dut.tob_bid_price[a] !== s.bid[a].px || dut.tob_bid_qty[a] !== s.bid[a].qty ||
            dut.tob_ask_price[a] !== s.ask[a].px || dut.tob_ask_qty[a] !== s.ask[a].qty) begin
          tob_mismatches++;
          errors++;
          $display("  [FAIL] P1 %s asset %0d ToB: got {%0d,%0d / %0d,%0d} expected {%0d,%0d / %0d,%0d}",
                   s.tag, a,
                   dut.tob_bid_price[a], dut.tob_bid_qty[a],
                   dut.tob_ask_price[a], dut.tob_ask_qty[a],
                   s.bid[a].px, s.bid[a].qty, s.ask[a].px, s.ask[a].qty);
        end
      end
    end
  end

  //--------------------------------------------------------------------------
  // F1-F6: egress frames, checked as the monitor delivers them.
  //--------------------------------------------------------------------------
  rgmii_tx_monitor u_txmon (
    .clk    (rgmii_rx_clk),
    .txd    (rgmii_txd),
    .tx_ctl (rgmii_tx_ctl)
  );

  int unsigned frames_checked = 0;
  int unsigned frame_defects  = 0;
  int unsigned last_userref   = 0;
  int unsigned frames_in [phase_e];
  int unsigned lat_min = 32'hFFFF_FFFF, lat_max = 0;
  int unsigned n_side_buy = 0, n_side_sell = 0;
  phase_e      cur_phase = PH_A;

  // Telemetry latency counts from the parser's stamp, and the Risk Gateway holds
  // an order until its frame is judged good, then until the TX Generator is
  // free. So the upper bound is LAT_MAX plus the wire time of the longest frame
  // sent so far (8 ns per byte) plus the full 8-entry order queue draining at
  // one order per ~207 ticks (a 920 ns OUCH frame on the wire).
  localparam int LAT_QUEUE_TICKS = 8 * 207;

  initial begin : egress_checker
    egress_frame fr;
    ouch_enter_t o;
    string       errs[$];
    int          lat_hi;
    string       lat_msg;
    forever begin
      wait (u_txmon.frames.size() > 0);
      fr = u_txmon.frames.pop_front();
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
        lat_hi = LAT_MAX + int'(real'(max_frame_bytes) * 8.0 / CORE_PERIOD_NS) + 1
                 + LAT_QUEUE_TICKS;
        if (o.latency < LAT_MIN || o.latency > lat_hi)
          errs.push_back($sformatf("latency %0d ticks outside [%0d, %0d]",
                                   o.latency, LAT_MIN, lat_hi));
        checks++;
        lat_msg = lat.check(int'(o.latency));
        if (lat_msg != "") errs.push_back(lat_msg);
        if (o.latency < lat_min) lat_min = o.latency;
        if (o.latency > lat_max) lat_max = o.latency;
        if (o.side == 8'h42) n_side_buy++; else n_side_sell++;
      end
      if (errs.size() != 0) begin
        errors++;
        frame_defects++;
        foreach (errs[i]) $display("  [FAIL] egress frame %0d: %s", frames_checked, errs[i]);
      end
      frames_in[cur_phase]++;
      frames_checked++;
    end
  end

  //--------------------------------------------------------------------------
  // Stimulus
  //--------------------------------------------------------------------------
  msg_kind   mk;
  shared_kind sk;
  pick_body  pb;
  reduce_amt ra;
  pkt_kind   pk;
  err_pick   ep;
  pkt_body   pbd;

  int unsigned n_type [itch_e];
  int unsigned n_err  [err_e];

  // One message into the packet under construction. apply = 0 builds it from
  // the current state without changing the model (filtered frames).
  // mode: MODE_MIX random type, MODE_DEL Deletes only, MODE_ADD Adds only.
  // emitted = 0 if nothing could be built.
  typedef enum int { MODE_MIX, MODE_DEL, MODE_ADD } mode_e;

  task automatic gen_message(input bit apply, input mode_e mode, output bit emitted);
    itch_e               t;
    int                  a, r, nr, idx, depth;
    bit                  s;
    int                  tg[$];
    logic [PRICE_W-1:0]  fp[$], sp[$];
    logic [PRICE_W-1:0]  px;
    logic [QTY_W-1:0]    sh;
    book_out_e           bo;
    bit                  use_sh;

    emitted = 1'b0;
    if (!mk.randomize()) $fatal(1, "msg_kind randomize() failed");
    t = (mode == MODE_DEL) ? M_DELETE : (mode == MODE_ADD) ? M_ADD : mk.t;
    targets(tg);
    // Fill the books first; and nothing to target means an Add.
    if (mode == MODE_MIX && (live_refs.size() < 8 || tg.size() == 0)) t = M_ADD;
    if (mode == MODE_DEL && tg.size() == 0) return;

    // Directed top-up (see topup()): fixed type, book and depth bin.
    if (f_type >= 0) begin
      int sel[$];
      sel = {};
      t = itch_e'(f_type);
      if (t != M_ADD) begin
        foreach (tg[i])
          if ((f_a < 0 || (o_asset[tg[i]] == f_a && o_side[tg[i]] == f_s)) &&
              (f_bin < 0 || depth_bin(bk[o_asset[tg[i]]][o_side[tg[i]]].depth()) == f_bin))
            sel.push_back(tg[i]);
        tg = sel;
        if (tg.size() == 0) return;
      end
    end

    if (t == M_ADD) begin
      a = int'(mk.asset);
      s = mk.side;
      // mk.worst: move this Add to a full book if there is one, and keep only
      // prices worse than its last level, so the book's drop path (ADD_DROP)
      // is reached on every seed.
      if (mk.worst && bk[a][s].depth() != NUM_LEVELS)
        for (int aa = 0; aa < NUM_ASSETS; aa++)
          for (int ss = 0; ss < 2; ss++)
            if (bk[aa][ss].depth() == NUM_LEVELS) begin a = aa; s = ss; end
      if (f_type >= 0 && f_a >= 0) begin a = f_a; s = f_s; end
      if (f_worst) mk.worst = 1'b1;
      free_prices(a, s, fp);
      shared_prices(a, s, sp);
      if (!sk.randomize()) $fatal(1, "shared_kind randomize() failed");
      use_sh = sk.shared && sp.size() > 0 && !mk.worst && f_type < 0;
      // Use four ticks just outside the pool on the worse side: below the
      // lowest bid, above the highest phase C ask.
      if (mk.worst && bk[a][s].depth() == NUM_LEVELS) begin
        logic [PRICE_W-1:0] w[$];
        for (int k = 1; k <= 4; k++) begin
          logic [PRICE_W-1:0] px_out;
          px_out = (s == SIDE_BID) ? PRICE_W'(PRICE_BASE - PRICE_STEP * k)
                                   : PRICE_W'(PRICE_BASE + PRICE_STEP * (PRICE_TICKS + 1 + k));
          if (!bk[a][s].has(px_out)) w.push_back(px_out);
        end
        if (w.size() > 0) fp = w;
      end
      if (use_sh) fp = sp;
      r = apply ? alloc_ref() : (free_refs.size() > 0 ? free_refs[0] : 0);
      if (fp.size() == 0 || r == 0) return;
      pb.n_pick = fp.size();
      if (!pb.randomize()) $fatal(1, "pick_body randomize() failed");
      px = fp[pb.pick];
      itch_add(a, r, s, pb.shares, px);
      emitted = 1'b1;
      if (!apply) return;
      depth = bk[a][s].depth();
      bo    = bk[a][s].add(px, pb.shares, idx);
      if (bo == ADD_AGG) n_agg++;
      ref_born(r, a, s, px, pb.shares);
      n_type[M_ADD]++;
      x_note(M_ADD, depth, bo);
      cov_msg.sample(M_ADD, mk.how, s, a, depth, bo);
      return;
    end

    pb.n_pick = tg.size();
    if (!pb.randomize()) $fatal(1, "pick_body randomize() failed");
    r     = tg[pb.pick];
    a     = o_asset[r];
    s     = o_side[r];
    depth = bk[a][s].depth();

    case (t)
      M_DELETE: begin
        itch_delete(a, r);
        emitted = 1'b1;
        if (!apply) return;
        bo = reduce_order(r, o_shares[r]);
      end

      M_EXEC, M_CANCEL: begin
        ra.how = mk.how;
        ra.cur = o_shares[r];
        if (!ra.randomize()) $fatal(1, "reduce_amt randomize() failed");
        if (t == M_EXEC) itch_exec  (a, r, ra.taken);
        else             itch_cancel(a, r, ra.taken);
        emitted = 1'b1;
        if (!apply) return;
        bo = reduce_order(r, ra.taken);
      end

      default: begin                   // M_REPLACE
        free_prices(a, s, fp);
        shared_prices(a, s, sp);
        if (!sk.randomize()) $fatal(1, "shared_kind randomize() failed");
        if (sk.shared && sp.size() > 0) fp = sp;
        nr = apply ? alloc_ref() : (free_refs.size() > 0 ? free_refs[0] : 0);
        if (fp.size() == 0 || nr == 0) return;
        pb.n_pick = fp.size();
        if (!pb.randomize()) $fatal(1, "pick_body randomize() failed");
        px = fp[pb.pick];
        sh = pb.shares;
        itch_replace(a, r, nr, sh, px);
        emitted = 1'b1;
        if (!apply) return;
        void'(reduce_order(r, o_shares[r]));
        depth = bk[a][s].depth();
        bo    = bk[a][s].add(px, sh, idx);
        if (bo == ADD_AGG) n_agg++;
        ref_born(nr, a, s, px, sh);
      end
    endcase

    n_type[t]++;
    x_note(t, depth, bo);
    cov_msg.sample(t, mk.how, s, a, depth, bo);
  endtask

  // Build and send one random packet. Returns the number of messages in it.
  task automatic run_packet(input phase_e ph, input int nmsg, input int ifg,
                            input err_e err, input mode_e mode, input string tag);
    int  built;
    bit  ok, apply;
    apply = (err == E_NONE || err == E_FCS || err == E_UDP_CSUM);
    built = 0;
    build_encap();
    for (int m = 0; m < nmsg; m++) begin
      gen_message(apply, mode, ok);
      if (ok) built++;
    end
    if (built == 0) return;
    finalize_packet(built, err);
    send_packet(ifg, err);
    queue_tob_check(tag);
    n_err[err]++;
    cov_pkt.sample(ph, err, built, ifg);
  endtask

  // After phase A, reach every x_type_depth bin that random traffic left empty
  // (a random target seldom sits in a full book, so which bins were hit would
  // depend on the seed). For each missing bin: take the deepest book not above
  // the bin, fill it with Adds up to the bin, then send one message of the
  // missing type into it. Does nothing when every bin was hit.
  // Deepest book {ba, bs} whose depth is <= hi; bd = its depth (-1: none).
  function automatic void pick_book(input int hi, output int ba, output int bs,
                                    output int bd);
    int d;
    ba = 0; bs = 0; bd = -1;
    for (int aa = 0; aa < NUM_ASSETS; aa++)
      for (int ss = 0; ss < 2; ss++) begin
        d = bk[aa][ss].depth();
        if (d <= hi && d > bd) begin ba = aa; bs = ss; bd = d; end
      end
  endfunction

  // Add to book {ba, bs} until its depth is lo (stops early if x_hit[ty][db]
  // gets hit on the way or an Add makes no progress).
  task automatic fill_book(input int ba, input int bs, input int lo,
                           input int ty, input int db);
    int bd;
    bd  = bk[ba][bs].depth();
    f_a = ba;  f_s = bit'(bs);
    while (bd < lo && (ty < 0 || x_hit[ty][db] == 0)) begin
      f_type = int'(M_ADD);
      run_packet(PH_A, (lo - bd > 12) ? 12 : lo - bd, 40, E_NONE, MODE_ADD,
                 $sformatf("top-up fill %0d/%0d", ty, db));
      if (bk[ba][bs].depth() == bd) break;          // no progress
      bd = bk[ba][bs].depth();
    end
    f_type = -1;  f_a = -1;
  endtask

  task automatic topup();
    for (int ty = int'(M_ADD); ty <= int'(M_CANCEL); ty++)
      for (int db = 1; db <= 3; db++)
        for (int tries = 0; x_hit[ty][db] == 0 && tries < 4; tries++) begin
          int lo, hi, ba, bs, bd;
          lo = (db == 1) ? 1 : (db == 2) ? 8 : NUM_LEVELS;
          hi = (db == 1) ? 7 : (db == 2) ? NUM_LEVELS - 1 : NUM_LEVELS;
          pick_book(hi, ba, bs, bd);
          if (bd < 0) break;
          fill_book(ba, bs, lo, ty, db);
          if (x_hit[ty][db] == 0) begin
            f_type = ty;  f_bin = db;  f_a = ba;  f_s = bit'(bs);
            run_packet(PH_A, 1, 40, E_NONE, MODE_MIX, $sformatf("top-up %0d/%0d", ty, db));
            f_type = -1;  f_a = -1;  f_bin = -1;
          end
        end

    // Adds into a full book: evict the last level, or drop below it.
    for (int k = 0; k < 2; k++) begin
      book_out_e want;
      want = (k == 0) ? ADD_EVICT : ADD_DROP;
      for (int tries = 0; out_hit[want] == 0 && tries < 8; tries++) begin
        int ba, bs, bd;
        pick_book(NUM_LEVELS, ba, bs, bd);
        fill_book(ba, bs, NUM_LEVELS, -1, 0);
        f_type = int'(M_ADD);  f_a = ba;  f_s = bit'(bs);  f_worst = (want == ADD_DROP);
        run_packet(PH_A, 1, 40, E_NONE, MODE_ADD, $sformatf("top-up out %0d", k));
        f_type = -1;  f_a = -1;  f_worst = 1'b0;
      end
    end
  endtask

  //--------------------------------------------------------------------------
  // Coverage report: one check per coverpoint/cross. Uses the no-argument
  // get_inst_coverage(); see order_book_crv_tb.
  //--------------------------------------------------------------------------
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
    if (SHARED_PCT != 0)
      cov_line("cg_msg.add_agg", cov_msg.cp_agg.get_inst_coverage());
    if (STALE_REFS != 0)
      cov_line("cg_msg.miss",    cov_msg.cp_miss.get_inst_coverage());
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
    $display("  coverage total: %0.1f%%",
             (cov_msg.get_inst_coverage() + cov_pkt.get_inst_coverage()) / 2.0);
  endtask

  //--------------------------------------------------------------------------
  // Main
  //--------------------------------------------------------------------------
  initial begin
    int nmsg, drops_before_c;
    logic [PRICE_W-1:0] pc [2];

    void'($value$plusargs("SEED=%d",        SEED));
    void'($value$plusargs("NPKT_A=%d",      N_PKT_A));
    void'($value$plusargs("NPKT_B=%d",      N_PKT_B));
    void'($value$plusargs("NPKT_C=%d",      N_PKT_C));
    void'($value$plusargs("ERR_PCT=%d",     ERR_PCT));
    void'($value$plusargs("REPLACE_PCT=%d", REPLACE_PCT));
    void'($value$plusargs("STALE_REFS=%d",  STALE_REFS));
    void'($value$plusargs("SHARED_PCT=%d",  SHARED_PCT));
    if (SHARED_PCT > 100) SHARED_PCT = 100;
    process::self().srandom(SEED);
    mk  = new();
    sk  = new();
    sk.pct = SHARED_PCT;
    pb  = new();
    ra  = new();
    pk  = new();
    ep  = new();
    pbd = new();
    mk.w_replace = REPLACE_PCT;
    pk.err_pct   = ERR_PCT;

    $display("\n==============================================================");
    $display(" CommonTrader constrained-random integration bench");
    $display("   seed = %0d   packets = %0d/%0d/%0d (A/B/C)",
             SEED, N_PKT_A, N_PKT_B, N_PKT_C);
    $display("   error frames %0d%%, replace weight %0d, stale refs %0d, shared %0d%%",
             ERR_PCT, REPLACE_PCT, STALE_REFS, SHARED_PCT);
    $display("==============================================================");

    sys_rst_n        = 1'b0;
    rgmii_rxd        = 4'h0;
    rgmii_rx_ctl     = 1'b0;
    hw_kill_switch_n = 1'b1;   // active-low: idle high = kill NOT asserted
    t_last_byte      = 0;

    for (int r = 1; r < REF_POOL; r++) free_refs.push_back(r);
    for (int r = 0; r < REF_POOL; r++) o_live[r] = 1'b0;
    for (int a = 0; a < NUM_ASSETS; a++)
      for (int s = 0; s < 2; s++)
        bk[a][s] = new(s);
    for (int t = M_ADD; t <= M_REPLACE; t++) n_type[itch_e'(t)] = 0;
    for (int e = E_NONE; e <= E_PROTO; e++)  n_err[err_e'(e)]   = 0;
    for (int p = PH_A; p <= PH_C; p++)       frames_in[phase_e'(p)] = 0;

    #10_000;                   // reset key held 10 us (> 5 us SIM_FAST_TIMERS debounce)
    sys_rst_n = 1'b1;
    // phy_rst_n (RX/TX MAC side) is released after core_rst_n; wait for both.
    wait(dut.core_rst_n && dut.phy_rst_n);
    @(posedge dut.core_clk);

    //------------------------------------------------------------------------
    $display("\n[Phase A] mixed random traffic, random gaps, %0d%% error frames", ERR_PCT);
    //------------------------------------------------------------------------
    cur_phase = PH_A;
    for (int p = 0; p < N_PKT_A; p++) begin
      err_e err;
      if (!pk.randomize()) $fatal(1, "pkt_kind randomize() failed");
      err = E_NONE;
      if (pk.is_err) begin
        if (!ep.randomize()) $fatal(1, "err_pick randomize() failed");
        err = ep.err;
      end
      pbd.ifg_kind = pk.ifg_kind;
      pbd.nmsg_lo  = 1;
      pbd.nmsg_hi  = 12;
      if (!pbd.randomize()) $fatal(1, "pkt_body randomize() failed");
      run_packet(PH_A, pbd.nmsg, pbd.ifg, err, MODE_MIX, $sformatf("A pkt %0d", p));
    end

    topup();

    //------------------------------------------------------------------------
    $display("\n[Phase B] minimum inter-frame gap, dense Delete packets");
    //------------------------------------------------------------------------
    // 19-byte Deletes are the shortest ITCH message, giving the tightest
    // spacing between the parser's msg_done pulses. Refill with Adds when
    // fewer than 6 orders can be targeted.
    cur_phase = PH_B;
    for (int p = 0; p < N_PKT_B; p++) begin
      int tg[$];
      targets(tg);
      if (tg.size() < 6) begin
        run_packet(PH_B, 12, MIN_IFG, E_NONE, MODE_ADD, $sformatf("B refill %0d", p));
      end else begin
        pbd.ifg_kind = IFG_MIN;
        pbd.nmsg_lo  = 6;
        pbd.nmsg_hi  = (tg.size() < 16) ? tg.size() : 16;
        if (!pbd.randomize()) $fatal(1, "pkt_body randomize() failed");
        run_packet(PH_B, pbd.nmsg, MIN_IFG, E_NONE, MODE_DEL, $sformatf("B deletes %0d", p));
      end
    end

    //------------------------------------------------------------------------
    $display("\n[Phase C] best-bid flip on every message, minimum gap");
    //------------------------------------------------------------------------
    // Two prices above the whole pool, so each Add takes the best bid and each
    // Delete hands it back. price * LOT_SIZE stays under the gateway's
    // 1,000,000 order-value cap, so the orders reach the drop path instead of
    // being rejected on value.
    cur_phase = PH_C;
    drops_before_c = int'(order_drop_count);
    pc[0] = PRICE_W'(PRICE_BASE + PRICE_STEP * PRICE_TICKS);        // 9000
    pc[1] = PRICE_W'(PRICE_BASE + PRICE_STEP * (PRICE_TICKS + 1));  // 9350
    for (int p = 0; p < N_PKT_C; p++) begin
      int idx;
      build_encap();
      for (int m = 0; m < 4; m++) begin
        int r;
        r = alloc_ref();
        if (r == 0) $fatal(1, "reference pool exhausted");
        itch_add(0, r, SIDE_BID, 32'd50, pc[m % 2]);
        void'(bk[0][SIDE_BID].add(pc[m % 2], 32'd50, idx));
        ref_born(r, 0, SIDE_BID, pc[m % 2], 32'd50);
        itch_delete(0, r);
        void'(reduce_order(r, o_shares[r]));
      end
      finalize_packet(8, E_NONE);
      send_packet(MIN_IFG, E_NONE);
      queue_tob_check($sformatf("C pkt %0d", p));
      n_type[M_ADD] += 4;
      n_type[M_DELETE] += 4;
      n_err[E_NONE]++;
      cov_pkt.sample(PH_C, E_NONE, 8, MIN_IFG);
    end

    // Drain: deferred ToB checks, then any order still in flight.
    wait (tob_q.size() == 0);
    #(SETTLE_NS);
    repeat (600) @(posedge rgmii_rx_clk);
    wait (u_txmon.frames.size() == 0);
    #1;

    $display("\n  phase C orders dropped: %0d", int'(order_drop_count) - drops_before_c);
    $display("  total orders dropped  : %0d", int'(order_drop_count));
    $display("  egress frames         : %0d (A %0d, B %0d, C %0d), %0d buy / %0d sell",
             frames_checked, frames_in[PH_A], frames_in[PH_B], frames_in[PH_C],
             n_side_buy, n_side_sell);
    if (frames_checked > 0)
    begin
      $display("  latency telemetry     : %0d..%0d ticks", lat_min, lat_max);
      $display("  %s", lat.report());
    end
    $display("  messages              : A %0d, D %0d, E %0d, X %0d, U %0d",
             n_type[M_ADD], n_type[M_DELETE], n_type[M_EXEC], n_type[M_CANCEL],
             n_type[M_REPLACE]);
    $display("  packets by error type : none %0d, fcs %0d, udp_csum %0d, port %0d, ethertype %0d, proto %0d",
             n_err[E_NONE], n_err[E_FCS], n_err[E_UDP_CSUM], n_err[E_PORT],
             n_err[E_ETHERTYPE], n_err[E_PROTO]);
    $display("  live orders left      : %0d", live_refs.size());
    $display("  book events           : %0d agg adds, %0d shared-level kept, %0d reduce misses, %0d over-cancels",
             n_agg, n_kept, n_miss, n_over);

    //------------------------------------------------------------------------
    $display("\n[Checks]");
    //------------------------------------------------------------------------
    check_int("P1 packets with a ToB mismatch (per asset)", tob_mismatches, 0);
    check_int("F  egress frames with a defect",      frame_defects,  0);
    check_int("I1 RX CDC FIFO never back-pressured", inv_rx_stall,   0);
    $display("  longest upd_tvalid wait: %0d cycles", stall_max);
    check_int("I2 upd_tvalid never waited > 9 cycles", inv_book_stall, 0);
    check_int("I3 tob_updated never asserted while busy", inv_upd_busy, 0);
    check_int("I4 no X on telemetry or top-of-book", inv_x_seen,     0);
    check_int("C1 TX CDC FIFO never overflowed",     int'(tx_fifo_overflow), 0);
    check_min("C2 orders dropped during phase C",
              int'(order_drop_count) - drops_before_c, 1);
    check_min("C3 egress frames checked",            int'(frames_checked), 1);
    check_int("C5 book reduce_miss_count vs model",
              int'(dut.u_order_book.reduce_miss_count),
              (n_miss > 16'hFFFF) ? 16'hFFFF : int'(n_miss));
    if (SHARED_PCT != 0) begin
      check_min("C6 Adds aggregated into a level",     int'(n_agg),  1);
      check_min("C6 shared level kept, order died",    int'(n_kept), 1);
    end
    if (STALE_REFS != 0)
      check_min("C6 reduce misses",                    int'(n_miss), 1);
    check_min("C6 over-cancels (N > remaining)",     int'(n_over), 1);
    check_min("C6 Replaces",                         int'(n_type[M_REPLACE]), 1);
    $display("  bad frames sent %0d (fcs %0d, udp_csum %0d); frame_bad %0d, frame_good %0d; corrupt drops %0d",
             n_err[E_FCS] + n_err[E_UDP_CSUM], n_err[E_FCS], n_err[E_UDP_CSUM],
             n_frame_bad_seen, n_frame_good_seen, int'(dut.u_risk.corrupt_drop_count));
    check_int("B1 orders at the TX Generator from a bad frame", n_bad_leak, 0);
    check_int("B2 frame_bad pulses vs bad frames sent",
              n_frame_bad_seen, int'(n_err[E_FCS] + n_err[E_UDP_CSUM]));
    // Only E_FCS flips the FCS; the other error types keep a good FCS.
    check_int("B2b rx_bad_frame_count vs bad-FCS frames sent",
              int'(dut.rx_bad_frame_count), int'(n_err[E_FCS]));
    check_int("B3 frame_good pulses vs good frames sent",
              n_frame_good_seen, int'(n_err[E_NONE]));
    check_min("B4 orders dropped as corrupt",
              int'(dut.u_risk.corrupt_drop_count), 1);

    $display("\n[Coverage]");
    report_coverage();

    $display("\n==============================================================");
    $display("  commontrader_crv_tb : %0d checks, %0d failures", checks, errors);
    if (errors == 0) $display("  RESULT: ALL TESTS PASSED");
    else             $display("  RESULT: %0d FAILURE(S)  (reproduce with +SEED=%0d)",
                              errors, SEED);
    $display("==============================================================\n");
    $finish;
  end

  initial begin
    #200_000_000;
    $display("  [FAIL] watchdog timeout");
    $display("  commontrader_crv_tb : %0d checks, %0d failures", checks, errors + 1);
    $display("  RESULT: TIMEOUT");
    $finish;
  end

endmodule
