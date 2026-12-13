//==============================================================================
// order_book_crv_tb  -  constrained-random bench for order_book_array
//
// The directed bench (order_book_array_tb) proves specific transactions work.
// This one explores the state space: thousands of randomised updates against a
// reference book, checking the FULL 16-level array after every transaction,
// not just the top of book.
//
// WHY THIS BLOCK: it is the most stateful in the design. Four different
// mutation paths (aggregate-in-place, insert + shift down, reduce-in-place,
// remove + shift up) all have to keep one invariant -- each side price-ordered
// with no gaps -- across 5 assets x 2 sides x 16 levels.
//
//------------------------------------------------------------------------------
// STIMULUS: SV classes, randomize(), constraint blocks
//   book_kind  the weighted choices: symbol (90% legal, 10% out of range),
//              message type (ADD 55 / REDUCE 35 / DELETE 5 / RSVD 5; the last
//              two are ignored by the book), side, whether a REDUCE targets a
//              price that may not be live, how big it is (partial / exact /
//              over-reduction), the spacing class before the update
//              (back-to-back / short / long), and whether the next update is
//              presented while this one is still in flight.
//   book_body  everything that depends on the book's current state: the price
//              tick, the quantity, which live level a REDUCE targets,
//              and the exact idle gap.
//
//   The split is an xsim workaround, verified on 2025.2: if a variable with a
//   `dist` constraint also appears in any other constraint (an implication, a
//   solve-before, or an inline `with` on the same class), xsim ignores the dist
//   weights and draws uniformly. So the dist variables live alone in book_kind,
//   are randomised first, and book_body reads them as plain state.
//
//   Seeding: +SEED seeds the main process, and both objects are created and
//   seeded from it, so a run is reproducible from the seed it prints.
//
//   Reproduce a failure with:  python sim/run_tb.py order_book_crv +SEED=12345
//
//------------------------------------------------------------------------------
// STIMULUS CONSTRAINTS
//   price     : one of 24 ticks against a 16-level book, so books fill up and
//               the worst level gets evicted.
//   REDUCE    : mostly targets a live price, in three sizes: partial (level
//               stays), exact (quantity == level), over (more than the level
//               holds). 25% target a random tick, which is often a miss (price
//               not in the book, or a level that was pushed past level 16 and
//               forgotten). A miss must change nothing and bump
//               reduce_miss_count.
//   spacing   : the next update is presented 0..MAX_GAP cycles after the book
//               returns to IDLE. 0 is the tightest legal spacing. In 15% of
//               transactions the next update is instead presented while this
//               one is busy; the bench holds tvalid until s_axis_tready (high
//               only in IDLE) and the model sees the updates in order.
//
// REFERENCE MODEL
//   ct_tb_pkg::ref_book, a sorted list per {asset, side} (find / insert /
//   reduce / truncate). It does not copy the DUT's comparator.
//
// CHECKS after every transaction:
//   C1  full 16-level array matches the reference model, both sides
//   C2  top-of-book outputs match reference level 0
//   C3  price ordering invariant holds on the DUT (checked on the DUT alone, so
//       a bug in the model cannot mask it)
//   C4  tob_updated pulsed on this asset if and only if its top of book
//       changed, and on no other asset
//   C5  book_busy stays high for at most BOOK_MAX_BUSY cycles
//   C8  reduce_miss_count equals the model's count of REDUCE misses
//   C9  s_axis_tready is low while an update is held against a busy book
// At the end:
//   C6  total tob_updated pulses seen == top-of-book changes expected
//   C7  every coverage bin was hit (see cg_book)
//==============================================================================

`timescale 1ns/1ps

module order_book_crv_tb
  import ct_pkg::*;
  import ct_tb_pkg::*;
;

  //--------------------------------------------------------------------------
  // Knobs (override from the command line)
  //--------------------------------------------------------------------------
  int unsigned SEED  = 32'hC0FFEE01;
  int unsigned NTXN  = 2000;

  localparam int PRICE_TICKS = 24;      // distinct prices per side (> NUM_LEVELS)
  localparam int PRICE_BASE  = 10_000;
  localparam int PRICE_STEP  = 10;
  localparam int MAX_GAP     = 24;      // idle cycles between updates, upper bound

  // book_busy is high from LOAD to STORE: 8 cycles for an applied update,
  // fewer for a rejected one.
  localparam int BOOK_MAX_BUSY = 8;

  //--------------------------------------------------------------------------
  // Transaction classes
  //--------------------------------------------------------------------------
  typedef enum int { GAP_B2B, GAP_SHORT, GAP_LONG } gap_e;

  // Weighted choices only. Nothing else may constrain these (see header).
  class book_kind;
    rand logic [SYMBOL_W-1:0] sym;
    rand msg_type_e           mt;
    rand bit                  side;
    rand gap_e                gap_kind;
    rand bit                  pick_last;    // REDUCE the deepest live level
    rand bit                  red_miss;     // REDUCE a random tick, may not be live
    rand int unsigned         red_mode;     // 0 partial, 1 exact, 2 over
    rand bit                  overlap;      // present the next update while busy

    constraint c_sym { sym dist { [0:NUM_ASSETS-1] :/ 90, [NUM_ASSETS:7] :/ 10 }; }
    constraint c_mt  { mt dist { MSG_ADD := 55, MSG_REDUCE := 35,
                                 MSG_DELETE := 5, MSG_RSVD := 5 }; }
    constraint c_gap { gap_kind dist { GAP_B2B := 30, GAP_SHORT := 35, GAP_LONG := 35 }; }
    // A uniform pick reaches level 15 of a full book 1 time in 16; bias it so
    // the bottom-level REDUCE bins are hit on every seed.
    constraint c_last { pick_last dist { 1 := 20, 0 := 80 }; }
    constraint c_miss { red_miss  dist { 1 := 25, 0 := 75 }; }
    constraint c_mode { red_mode  dist { 0 := 50, 1 := 20, 2 := 30 }; }
    constraint c_ovl  { overlap   dist { 1 := 15, 0 := 85 }; }
  endclass

  // State-dependent fields. gap_kind and n_live are set before randomize().
  class book_body;
    gap_e gap_kind;
    int   n_live;                         // live levels on the target book

    rand int unsigned        tick;
    rand logic [QTY_W-1:0]   qty;
    rand int unsigned        live_pick;
    rand int unsigned        gap;

    constraint c_tick { tick < PRICE_TICKS; }
    constraint c_qty  { qty inside {[1:5000]}; }
    constraint c_pick { (n_live >  0) -> live_pick < n_live;
                        (n_live == 0) -> live_pick == 0; }
    constraint c_gap  { (gap_kind == GAP_B2B)   -> gap == 0;
                        (gap_kind == GAP_SHORT) -> gap inside {[1:4]};
                        (gap_kind == GAP_LONG)  -> gap inside {[5:MAX_GAP]}; }
  endclass

  // What happened to one transaction, for coverage.
  typedef enum int {
    T_ADD_NEW, T_ADD_AGG, T_ADD_EVICT, T_ADD_DROP,
    T_REDUCE,       // REDUCE, level kept with less quantity
    T_REMOVE,       // REDUCE, quantity <= N, level removed
    T_RED_MISS,     // REDUCE of a price not in the book
    T_IGNORED,      // DELETE / RSVD
    T_BAD_SYMBOL
  } txn_out_e;

  //--------------------------------------------------------------------------
  // Clock / reset
  //--------------------------------------------------------------------------
  logic core_clk;
  logic core_rst_n;

  initial core_clk = 1'b0;
  always #(CORE_PERIOD_NS/2.0) core_clk = ~core_clk;

  //--------------------------------------------------------------------------
  // DUT
  //--------------------------------------------------------------------------
  logic [BOOK_UPDATE_W-1:0] s_axis_tdata;
  logic                     s_axis_tvalid;
  logic                     s_axis_tready;

  logic [PRICE_W-1:0]     tob_bid_price [NUM_ASSETS];
  logic [QTY_W-1:0]       tob_bid_qty   [NUM_ASSETS];
  logic [PRICE_W-1:0]     tob_ask_price [NUM_ASSETS];
  logic [QTY_W-1:0]       tob_ask_qty   [NUM_ASSETS];
  logic [TIMESTAMP_W-1:0] tob_timestamp [NUM_ASSETS];
  logic [NUM_ASSETS-1:0]  tob_updated;
  logic [NUM_ASSETS-1:0]  book_busy;
  logic [15:0]            reduce_miss_count;

  logic [DEPTH_ADDR_W-1:0] depth_rd_addr;
  logic                    depth_rd_en;
  logic [LEVEL_W-1:0]      depth_rd_data;

  order_book_array dut (
    .core_clk      (core_clk),
    .core_rst_n    (core_rst_n),
    .s_axis_tdata  (s_axis_tdata),
    .s_axis_tvalid (s_axis_tvalid),
    .s_axis_tready (s_axis_tready),
    .tob_bid_price (tob_bid_price),
    .tob_bid_qty   (tob_bid_qty),
    .tob_ask_price (tob_ask_price),
    .tob_ask_qty   (tob_ask_qty),
    .tob_timestamp (tob_timestamp),
    .tob_updated   (tob_updated),
    .book_busy     (book_busy),
    .reduce_miss_count (reduce_miss_count),
    .depth_rd_addr (depth_rd_addr),
    .depth_rd_en   (depth_rd_en),
    .depth_rd_data (depth_rd_data)
  );

  //--------------------------------------------------------------------------
  // Scoreboard
  //--------------------------------------------------------------------------
  int unsigned checks = 0;
  int unsigned errors = 0;
  int unsigned txn_id = 0;

  int unsigned n_out [txn_out_e];       // per-outcome tallies for the summary
  int unsigned n_strobe_exp = 0;        // top-of-book changes the model predicts
  int unsigned max_busy     = 0;
  int unsigned n_miss_exp   = 0;        // REDUCE misses the model predicts
  int unsigned n_overlap    = 0;        // updates presented against a busy book

  task automatic fail(input string msg);
    errors++;
    $display("  [FAIL] txn %0d: %s", txn_id, msg);
  endtask

  // Every tob_updated pulse after reset, counted by a monitor that only writes.
  int unsigned strobe_total = 0;
  always @(posedge core_clk)
    if (core_rst_n)
      for (int a = 0; a < NUM_ASSETS; a++)
        if (tob_updated[a]) strobe_total++;

  //--------------------------------------------------------------------------
  // Reference model
  //--------------------------------------------------------------------------
  ref_book rb [NUM_ASSETS][2];

  //--------------------------------------------------------------------------
  // Coverage
  //--------------------------------------------------------------------------
  covergroup cg_book with function sample(msg_type_e mt, bit side, int sym,
                                          int depth, int idx, txn_out_e out,
                                          int gap, bit tob_chg);
    option.per_instance = 1;

    cp_mt    : coverpoint mt   { bins add    = {MSG_ADD};
                                 bins reduce = {MSG_REDUCE};
                                 bins delete = {MSG_DELETE};
                                 bins rsvd   = {MSG_RSVD}; }
    cp_side  : coverpoint side { bins bid = {SIDE_BID}; bins ask = {SIDE_ASK}; }
    cp_asset : coverpoint sym  { bins asset[]      = {[0:NUM_ASSETS-1]};
                                 bins out_of_range = {[NUM_ASSETS:255]}; }
    // Depth of the target book BEFORE the update.
    cp_depth : coverpoint depth iff (sym < NUM_ASSETS)
                               { bins empty   = {0};
                                 bins shallow = {[1:7]};
                                 bins deep    = {[8:NUM_LEVELS-1]};
                                 bins full    = {NUM_LEVELS}; }
    // Level the update landed on or hit.
    cp_level : coverpoint idx iff (idx >= 0)
                               { bins top    = {0};
                                 bins upper  = {[1:7]};
                                 bins lower  = {[8:NUM_LEVELS-2]};
                                 bins bottom = {NUM_LEVELS-1}; }
    cp_out   : coverpoint out;
    // Idle cycles between the book returning to IDLE and this update.
    cp_gap   : coverpoint gap  { bins back_to_back = {0};
                                 bins short_gap    = {[1:4]};
                                 bins long_gap     = {[5:MAX_GAP]}; }
    cp_tob   : coverpoint tob_chg iff (sym < NUM_ASSETS)
                               { bins changed = {1}; bins unchanged = {0}; }

    x_mt_depth : cross cp_mt, cp_depth;
    x_mt_level : cross cp_mt, cp_level {
      // DELETE / RSVD and REDUCE misses land on no level (idx = -1).
      ignore_bins no_level = binsof(cp_mt.delete) || binsof(cp_mt.rsvd);
    }
    x_mt_gap   : cross cp_mt, cp_gap;
  endgroup

  cg_book cov = new();

  // Which x_mt_depth bins were hit, kept in a plain array so the top-up below
  // can see the gaps. Same bins as cp_mt and cp_depth; legal assets only.
  bit mt_depth_hit [4][4];              // [message type][depth bin]

  function automatic int depth_bin(input int d);
    return (d == 0) ? 0 : (d <= 7) ? 1 : (d < NUM_LEVELS) ? 2 : 3;
  endfunction

  //--------------------------------------------------------------------------
  // Checkers
  //--------------------------------------------------------------------------
  task automatic check_book(input int a);
    lvl_t e;
    for (int s = 0; s < 2; s++) begin
      for (int l = 0; l < NUM_LEVELS; l++) begin
        e = rb[a][s].level(l);
        checks++;
        if (dut.book[a][s][l].price    !== e.px ||
            dut.book[a][s][l].quantity !== e.qty) begin
          fail($sformatf(
            "book[%0d][%0d][%0d] = {px %0d, qty %0d}, expected {px %0d, qty %0d}",
            a, s, l, dut.book[a][s][l].price, dut.book[a][s][l].quantity,
            e.px, e.qty));
        end
      end
    end
  endtask

  task automatic check_tob(input int a);
    lvl_t b, k;
    b = rb[a][SIDE_BID].level(0);
    k = rb[a][SIDE_ASK].level(0);
    checks++;
    if (tob_bid_price[a] !== b.px || tob_bid_qty[a] !== b.qty)
      fail($sformatf("ToB bid asset %0d = {%0d, %0d}, expected {%0d, %0d}", a,
                     tob_bid_price[a], tob_bid_qty[a], b.px, b.qty));
    checks++;
    if (tob_ask_price[a] !== k.px || tob_ask_qty[a] !== k.qty)
      fail($sformatf("ToB ask asset %0d = {%0d, %0d}, expected {%0d, %0d}", a,
                     tob_ask_price[a], tob_ask_qty[a], k.px, k.qty));
  endtask

  // Absolute invariant, independent of the reference model: each side is
  // price-ordered, strictly, with every empty level below every occupied one.
  task automatic check_ordering(input int a);
    for (int s = 0; s < 2; s++) begin
      bit seen_empty;
      seen_empty = 1'b0;
      for (int l = 0; l < NUM_LEVELS; l++) begin
        if (dut.book[a][s][l].quantity == 0) begin
          seen_empty = 1'b1;
        end else begin
          checks++;
          if (seen_empty)
            fail($sformatf("book[%0d][%0d]: occupied level %0d below an empty one",
                           a, s, l));
          if (l > 0 && dut.book[a][s][l-1].quantity != 0) begin
            checks++;
            if (!rb[a][s].better(dut.book[a][s][l-1].price, dut.book[a][s][l].price))
              fail($sformatf("book[%0d][%0d]: level %0d px %0d not better than level %0d px %0d",
                             a, s, l-1, dut.book[a][s][l-1].price,
                             l, dut.book[a][s][l].price));
          end
        end
      end
    end
  endtask

  //--------------------------------------------------------------------------
  // Drive one update and check everything that follows from it.
  //
  // Called on a negedge. Presents the update (unless `presented`: it is already
  // being held from the previous call) and holds it until s_axis_tready is
  // high at a clock edge, then waits for book_busy to fall. On the negedge
  // where it falls the STORE edge has just written the book and the ToB, and
  // tob_updated is high for exactly that cycle, so everything is checked there.
  // If `ovl`, the next update `nxt` is driven while the book is busy and is left
  // held for the next call.
  //--------------------------------------------------------------------------
  task automatic do_txn(input logic [SYMBOL_W-1:0] sym,
                        input logic                side,
                        input logic [PRICE_W-1:0]  price,
                        input logic [QTY_W-1:0]    qty,
                        input msg_type_e           mt,
                        input int                  gap,
                        input bit                  presented,
                        input bit                  ovl,
                        input book_update_t        nxt);
    book_update_t u;
    bit           legal;
    int           a, idx, depth, busy;
    lvl_t         tob_before [2];
    bit           tob_changed;
    book_out_e    bo;
    txn_out_e     out;

    a     = int'(sym);
    legal = (sym < SYMBOL_W'(NUM_ASSETS));
    idx   = -1;
    depth = 0;

    u.symbol_id = sym;
    u.price     = price;
    u.quantity  = qty;
    u.side      = side;
    u.msg_type  = mt;
    u.timestamp = TIMESTAMP_W'(txn_id);

    if (!presented) begin
      s_axis_tdata  = u;
      s_axis_tvalid = 1'b1;
    end
    // Handshake: the update is taken at the first edge with tready high.
    for (int w = 0; w < 100; w++) begin
      @(posedge core_clk);
      if (s_axis_tready) break;
    end
    @(negedge core_clk);
    s_axis_tvalid = 1'b0;
    s_axis_tdata  = '0;
    @(negedge core_clk);                // LOAD has raised book_busy by now

    if (ovl) begin
      // Present the next update against the busy book. For a legal update the
      // book is busy here, so tready must be low and the update just waits.
      s_axis_tdata  = nxt;
      s_axis_tvalid = 1'b1;
      n_overlap++;
      if (legal) begin
        checks++;
        if (s_axis_tready || book_busy == '0)
          fail("tready high (or book idle) while an update is in flight");
      end
    end

    busy = 0;
    while (book_busy != '0 && busy <= 4 * BOOK_MAX_BUSY) begin
      busy++;
      @(negedge core_clk);
    end
    if (busy > max_busy) max_busy = busy;

    checks++;
    if (busy > BOOK_MAX_BUSY)
      fail($sformatf("book_busy high for %0d cycles, limit %0d", busy, BOOK_MAX_BUSY));

    if (!legal) begin
      // An out-of-range symbol must be discarded with no side effects at all.
      out = T_BAD_SYMBOL;
      checks++;
      if (busy != 0) fail($sformatf("out-of-range symbol %0d made the book busy", sym));
      checks++;
      if (tob_updated != '0)
        fail($sformatf("out-of-range symbol %0d produced a tob_updated strobe", sym));
      for (int aa = 0; aa < NUM_ASSETS; aa++) check_book(aa);
      n_out[out]++;
      cov.sample(mt, side, a, 0, -1, out, gap, 1'b0);
      return;
    end

    tob_before[SIDE_BID] = rb[a][SIDE_BID].level(0);
    tob_before[SIDE_ASK] = rb[a][SIDE_ASK].level(0);
    depth = rb[a][side].depth();

    if (mt == MSG_ADD || mt == MSG_REDUCE) begin
      if (mt == MSG_ADD) bo = rb[a][side].add(price, qty, idx);
      else               bo = rb[a][side].reduce(price, qty, idx);
      case (bo)
        ADD_NEW:   out = T_ADD_NEW;
        ADD_AGG:   out = T_ADD_AGG;
        ADD_EVICT: out = T_ADD_EVICT;
        ADD_DROP:  out = T_ADD_DROP;
        MOD_HIT:   out = T_REDUCE;
        DEL_HIT:   out = T_REMOVE;
        default: begin
          out = T_RED_MISS;
          n_miss_exp++;
        end
      endcase
    end else begin
      out = T_IGNORED;                  // DELETE / RSVD: the book ignores them
    end

    tob_changed = (rb[a][SIDE_BID].level(0) != tob_before[SIDE_BID]) ||
                  (rb[a][SIDE_ASK].level(0) != tob_before[SIDE_ASK]);
    if (tob_changed) n_strobe_exp++;

    check_book(a);
    check_tob(a);
    check_ordering(a);

    checks++;
    if (int'(reduce_miss_count) != n_miss_exp)
      fail($sformatf("reduce_miss_count = %0d, expected %0d (%s)",
                     reduce_miss_count, n_miss_exp, out.name()));
    checks++;
    if (tob_updated[a] !== tob_changed)
      fail($sformatf("asset %0d tob_updated = %0b, top of book %s",
                     a, tob_updated[a],
                     tob_changed ? "DID change" : "did NOT change"));
    checks++;
    if ((tob_updated & ~(NUM_ASSETS'(1) << a)) != '0)
      fail($sformatf("tob_updated = %b pulsed for an asset other than %0d",
                     tob_updated, a));

    n_out[out]++;
    mt_depth_hit[int'(mt)][depth_bin(depth)] = 1'b1;
    cov.sample(mt, side, a, depth, idx, out, gap, tob_changed);
  endtask

  //--------------------------------------------------------------------------
  // Top-up. After the random loop, reach every x_mt_depth bin that is still
  // empty (a random run may never send DELETE/RSVD into a full book, for
  // example). For each missing {message type, depth bin}: take the book
  // nearest to the bin, drain or fill it to the bin's depth, then send one
  // message of that type. Every message goes through do_txn, so the reference
  // model, the checks and the coverage sampling all see it.
  //--------------------------------------------------------------------------
  task automatic send_directed(input int a, input bit side, input msg_type_e mt,
                               input logic [PRICE_W-1:0] price);
    book_update_t none;
    none = '0;
    txn_id++;
    do_txn(SYMBOL_W'(a), side, price, QTY_W'(1), mt, 0, 1'b0, 1'b0, none);
  endtask

  // First price tick that is not a live level of book {a, s}.
  function automatic logic [PRICE_W-1:0] free_price(input int a, input bit s);
    logic [PRICE_W-1:0] px;
    for (int t = 0; t < PRICE_TICKS; t++) begin
      px = PRICE_W'(PRICE_BASE + PRICE_STEP * t);
      if (!rb[a][s].has(px)) return px;
    end
    return PRICE_W'(PRICE_BASE);
  endfunction

  task automatic topup();
    int n_missing = 0, n_filled = 0;
    for (int mi = 0; mi < 4; mi++)
      for (int db = 0; db < 4; db++)
        if (!mt_depth_hit[mi][db]) begin
          int lo, hi, ba, bs, bd, d;
          logic [PRICE_W-1:0] px;
          n_missing++;
          lo = (db == 0) ? 0 : (db == 1) ? 1 : (db == 2) ? 8 : NUM_LEVELS;
          hi = (db == 0) ? 0 : (db == 1) ? 7 : (db == 2) ? NUM_LEVELS - 1 : NUM_LEVELS;
          // Deepest book not above the bin; if every book is too deep, the
          // shallowest one (it is drained below).
          ba = 0; bs = 0; bd = -1;
          for (int aa = 0; aa < NUM_ASSETS; aa++)
            for (int ss = 0; ss < 2; ss++) begin
              d = rb[aa][ss].depth();
              if (d <= hi && d > bd) begin ba = aa; bs = ss; bd = d; end
            end
          if (bd < 0) begin
            bd = rb[0][0].depth();
            for (int aa = 0; aa < NUM_ASSETS; aa++)
              for (int ss = 0; ss < 2; ss++)
                if (rb[aa][ss].depth() < bd) begin ba = aa; bs = ss; bd = rb[aa][ss].depth(); end
          end
          // Drain: REDUCE the best level by its full quantity (removes it).
          while (rb[ba][bs].depth() > hi) begin
            lvl_t top;
            top = rb[ba][bs].level(0);
            txn_id++;
            do_txn(SYMBOL_W'(ba), bit'(bs), top.px, top.qty, MSG_REDUCE, 0, 1'b0, 1'b0, '0);
          end
          // Fill: ADD new price levels until the book is at the bin's depth.
          while (rb[ba][bs].depth() < lo && !mt_depth_hit[mi][db]) begin
            px = free_price(ba, bit'(bs));
            send_directed(ba, bit'(bs), MSG_ADD, px);
          end
          // The message itself. REDUCE of a live level when there is one.
          if (!mt_depth_hit[mi][db]) begin
            px = free_price(ba, bit'(bs));
            if (mi == int'(MSG_REDUCE) && rb[ba][bs].depth() > 0) px = rb[ba][bs].level(0).px;
            send_directed(ba, bit'(bs), msg_type_e'(mi), px);
          end
          if (mt_depth_hit[mi][db]) n_filled++;
        end
    $display("\n  top-up: %0d x_mt_depth bins still empty after the random run, %0d filled",
             n_missing, n_filled);
  endtask

  //--------------------------------------------------------------------------
  // Coverage report: one line per coverpoint/cross, each a check.
  //
  // Uses the no-argument get_inst_coverage(). The (covered, total) form
  // crashes the xsim 2025.2 kernel on this covergroup.
  //--------------------------------------------------------------------------
  task automatic cov_line(input string name, input real pct);
    checks++;
    if (pct < 100.0) begin
      errors++;
      $display("  [FAIL] C7 coverage %-11s %5.1f%%", name, pct);
    end else begin
      $display("  [ ok ] C7 coverage %-11s %5.1f%%", name, pct);
    end
  endtask

  task automatic report_coverage();
    cov_line("cp_mt",      cov.cp_mt.get_inst_coverage());
    cov_line("cp_side",    cov.cp_side.get_inst_coverage());
    cov_line("cp_asset",   cov.cp_asset.get_inst_coverage());
    cov_line("cp_depth",   cov.cp_depth.get_inst_coverage());
    cov_line("cp_level",   cov.cp_level.get_inst_coverage());
    cov_line("cp_out",     cov.cp_out.get_inst_coverage());
    cov_line("cp_gap",     cov.cp_gap.get_inst_coverage());
    cov_line("cp_tob",     cov.cp_tob.get_inst_coverage());
    cov_line("x_mt_depth", cov.x_mt_depth.get_inst_coverage());
    cov_line("x_mt_level", cov.x_mt_level.get_inst_coverage());
    cov_line("x_mt_gap",   cov.x_mt_gap.get_inst_coverage());
    $display("  coverage total: %0.1f%%", cov.get_inst_coverage());
  endtask

  //--------------------------------------------------------------------------
  // Stimulus generation: one update from the current model state
  //--------------------------------------------------------------------------
  book_kind k;
  book_body b;

  task automatic gen_txn(output book_update_t u, output int gap, output bit ovl);
    int                 a, n_live, pos, lq;
    bit                 legal;
    logic [PRICE_W-1:0] price;
    logic [QTY_W-1:0]   qty;

    if (!k.randomize()) $fatal(1, "book_kind randomize() failed");
    legal  = (k.sym < SYMBOL_W'(NUM_ASSETS));
    a      = int'(k.sym);
    n_live = legal ? rb[a][k.side].depth() : 0;

    b.gap_kind = k.gap_kind;
    b.n_live   = n_live;
    if (!b.randomize()) $fatal(1, "book_body randomize() failed");

    price = PRICE_W'(PRICE_BASE + PRICE_STEP * b.tick);
    qty   = b.qty;
    // A REDUCE normally targets a live level (red_miss picks a random tick
    // instead, which is often not live).
    if (k.mt == MSG_REDUCE && legal && !k.red_miss && n_live > 0) begin
      pos   = k.pick_last ? (n_live - 1) : int'(b.live_pick);
      price = rb[a][k.side].lv[pos].px;
      lq    = int'(rb[a][k.side].lv[pos].qty);
      case (k.red_mode)
        0:       qty = QTY_W'((lq > 1) ? (1 + (int'(b.qty) % (lq - 1))) : lq);  // partial
        1:       qty = QTY_W'(lq);                                              // exact
        default: qty = QTY_W'(lq + 1 + (int'(b.qty) % 100));                    // over
      endcase
    end

    u.symbol_id = k.sym;
    u.price     = price;
    u.quantity  = qty;
    u.side      = k.side;
    u.msg_type  = k.mt;
    u.timestamp = TIMESTAMP_W'(txn_id);
    gap         = int'(b.gap);
    ovl         = k.overlap;
  endtask

  //--------------------------------------------------------------------------
  // Main
  //--------------------------------------------------------------------------
  initial begin
    book_update_t       cur, pend;
    int                 cur_gap, pend_gap;
    bit                 cur_ovl, pend_ovl, have_pend, presented;

    void'($value$plusargs("SEED=%d", SEED));
    void'($value$plusargs("NTXN=%d", NTXN));
    process::self().srandom(SEED);
    k = new();
    b = new();

    $display("\n==============================================================");
    $display(" Order Book constrained-random bench");
    $display("   seed = %0d, transactions = %0d", SEED, NTXN);
    $display("==============================================================");

    s_axis_tdata  = '0;
    s_axis_tvalid = 1'b0;
    depth_rd_addr = '0;
    depth_rd_en   = 1'b0;
    core_rst_n    = 1'b0;

    for (int aa = 0; aa < NUM_ASSETS; aa++)
      for (int s = 0; s < 2; s++)
        rb[aa][s] = new(s);
    for (int o = T_ADD_NEW; o <= T_BAD_SYMBOL; o++) n_out[txn_out_e'(o)] = 0;

    repeat (8) @(negedge core_clk);
    core_rst_n = 1'b1;
    repeat (4) @(negedge core_clk);

    have_pend = 1'b0;
    for (txn_id = 1; txn_id <= NTXN; txn_id++) begin
      if (have_pend) begin
        cur       = pend;               // already being held against tready
        cur_gap   = 0;
        cur_ovl   = pend_ovl;
        presented = 1'b1;
      end else begin
        gen_txn(cur, cur_gap, cur_ovl);
        presented = 1'b0;
        repeat (cur_gap) @(negedge core_clk);
      end

      // Maybe present the next update while this one is busy. It is generated
      // from the book as it stands now; the model applies the updates in order,
      // so a REDUCE aimed at a level this update removes is simply a miss.
      have_pend = cur_ovl && (txn_id < NTXN);
      if (have_pend) gen_txn(pend, pend_gap, pend_ovl);

      do_txn(cur.symbol_id, cur.side, cur.price, cur.quantity,
             msg_type_e'(cur.msg_type), cur_gap, presented, have_pend, pend);
    end

    topup();

    repeat (4) @(negedge core_clk);
    checks++;
    if (strobe_total != n_strobe_exp) begin
      errors++;
      $display("  [FAIL] C6 %0d tob_updated pulses, expected %0d", strobe_total, n_strobe_exp);
    end else begin
      $display("\n  [ ok ] C6 tob_updated pulses = top-of-book changes = %0d", strobe_total);
    end

    $display("\n  stimulus reached:");
    $display("    ADD (new level)      %0d", n_out[T_ADD_NEW]);
    $display("    ADD (aggregated)     %0d", n_out[T_ADD_AGG]);
    $display("    ADD (tail evicted)   %0d", n_out[T_ADD_EVICT]);
    $display("    ADD (dropped, full)  %0d", n_out[T_ADD_DROP]);
    $display("    REDUCE (level kept)  %0d", n_out[T_REDUCE]);
    $display("    REDUCE (removed)     %0d", n_out[T_REMOVE]);
    $display("    REDUCE miss          %0d", n_out[T_RED_MISS]);
    $display("    ignored (DELETE/RSVD) %0d", n_out[T_IGNORED]);
    $display("    dropped (bad symbol) %0d", n_out[T_BAD_SYMBOL]);
    $display("    held against busy    %0d", n_overlap);
    $display("    ToB changes          %0d", n_strobe_exp);
    $display("    longest book_busy    %0d cycles", max_busy);

    $display("\n  coverage:");
    report_coverage();

    $display("\n==============================================================");
    $display("  order_book_crv_tb : %0d checks, %0d failures", checks, errors);
    if (errors == 0) $display("  RESULT: ALL TESTS PASSED");
    else             $display("  RESULT: %0d FAILURE(S)  (reproduce with +SEED=%0d)",
                              errors, SEED);
    $display("==============================================================\n");
    $finish;
  end

  initial begin
    #50_000_000;
    $display("  [FAIL] watchdog timeout");
    $display("  order_book_crv_tb : %0d checks, %0d failures", checks, errors + 1);
    $display("  RESULT: TIMEOUT");
    $finish;
  end

endmodule
