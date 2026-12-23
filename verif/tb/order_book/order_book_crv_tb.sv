//==============================================================================
// order_book_crv_tb
//
// Constrained-random bench of order_book_array against ct_tb_pkg::ref_book.
//
// It sends thousands of random updates, some of them while the previous one is still in
// flight. Stimulus comes from the classes book_kind (weighted choices) and book_body (the
// fields drawn after). The directed bench order_book_array_tb covers the specific cases.
//
// The seed also draws the run's knobs (class book_knobs), such as a price pool that straddles a
// power of two. Every run has at least one reset with an update in the book, and the book must
// be empty after it.
//
// Checks after every transaction.
//   C1  every level of the updated asset matches the reference book, both sides
//   C2  top-of-book outputs match reference level 0
//   C3  each side is price ordered with no gaps (checked on the DUT alone)
//   C4  tob_updated pulses on this asset exactly when its top changed, and on no other
//   C5  book_busy stays high for at most BOOK_MAX_BUSY cycles
//   C8  reduce_miss_count equals the model's count of REDUCE misses
//   C9  s_axis_tready is low while an update is held against a busy book
// Checks at the end.
//   C6  the total of tob_updated pulses equals the top-of-book changes expected, checked
//       before each reset too
//   C7  every coverage bin of cg_book was hit. A top-up and a fixed sweep at the end send
//       directed updates, so no bin depends on the seed.
//
// +SEED seeds the run and +NTXN sets the transaction count. The bench prints its seed.
//   python verif/run_tb.py order_book_crv +SEED=12345
// See TODO.md, "Bigger order book and engine".
//==============================================================================

`timescale 1ns/1ps

module order_book_crv_tb
  import ct_pkg::*;
  import ct_tb_pkg::*;
;

  // Knobs, overridable from the command line
  int unsigned SEED = 32'hC0FFEE01;  // random seed
  int unsigned NTXN = 2000;          // random transactions
  int plusarg_found;  // return of $value$plusargs, which the bench does not need

  localparam int PRICE_TICKS = 24;  // prices per side, more than NUM_LEVELS so books fill
  localparam int MAX_GAP     = 24;  // longest idle gap between updates, in cycles

  // Prices of the run, drawn from the seed
  logic [PRICE_W-1:0] price_base;  // price of tick 0
  logic [PRICE_W-1:0] price_step;  // price distance between ticks, always even

  // Knobs drawn once per run. The weights are percent, the restart weight is per thousand.
  class book_knobs;
    rand int unsigned step;          // price distance between ticks
    rand int unsigned boundary_bit;  // the price pool straddles 2 to this power
    rand int unsigned ticks_below;   // ticks of the pool under that power
    rand int unsigned max_qty;       // largest random quantity
    rand int unsigned w_add;
    rand int unsigned w_reduce;
    rand int unsigned w_b2b;
    rand int unsigned w_long;
    rand int unsigned w_overlap;
    rand int unsigned w_restart;

    // Every knob uses dist, because the solver does not pick evenly from inside
    constraint c_step    { step dist { 2 := 1, 10 := 1, 4370 := 1, 70_000 := 1, 1 << 24 := 1 }; }
    constraint c_bit     { boundary_bit dist { [8:31] :/ 1 }; }
    constraint c_below   { ticks_below dist { [1:PRICE_TICKS-2] :/ 1 }; }
    constraint c_qty     { max_qty dist { 100 := 1, 5000 := 1, 70_000 := 1, 1 << 22 := 1 }; }
    constraint c_add     { w_add dist { [45:65] :/ 1 }; }
    constraint c_reduce  { w_reduce dist { [25:45] :/ 1 }; }
    constraint c_b2b     { w_b2b dist { [15:50] :/ 1 }; }
    constraint c_long    { w_long dist { [15:50] :/ 1 }; }
    constraint c_overlap { w_overlap dist { [5:35] :/ 1 }; }
    constraint c_restart { w_restart dist { [2:10] :/ 1 }; }

    // Tick 0 of the pool, ticks_below ticks under the drawn power of two, or under the first
    // higher power that keeps it above 0. Every price stays far below 2 to the 31.
    function longint base();
      longint below;     // distance of tick 0 from the boundary
      longint boundary;  // power of two inside the pool
      below    = longint'(ticks_below) * longint'(step);
      boundary = longint'(1) << boundary_bit;
      while (boundary <= below) begin
        boundary = boundary << 1;
      end
      return boundary - below;
    endfunction
  endclass

  localparam int BOOK_MAX_BUSY = 8;  // book_busy cycles of an applied update, LOAD to STORE

  // Spacing class before an update
  typedef enum int {
    GAP_B2B,    // back to back, no idle cycle
    GAP_SHORT,  // a few idle cycles
    GAP_LONG    // many idle cycles
  } gap_e;

  // Weighted choices only. Nothing else may constrain these variables. They are apart from
  // book_body because xsim ignores a dist weight when its variable is in any other constraint.
  class book_kind;
    int unsigned w_add     = 0;  // weights of the run, set from book_knobs before randomize()
    int unsigned w_reduce  = 0;
    int unsigned w_b2b     = 0;
    int unsigned w_long    = 0;
    int unsigned w_overlap = 0;
    int unsigned w_restart = 0;

    rand logic [SYMBOL_W-1:0] sym;
    rand msg_type_e           mt;
    rand bit                  side;
    rand gap_e                gap_kind;
    rand bit                  pick_last;  // REDUCE the deepest live level
    rand bit                  red_miss;   // REDUCE a random tick, which may not be live
    rand int unsigned         red_mode;   // 0 partial, 1 exact, 2 over
    rand bit                  overlap;    // present the next update while busy
    rand bit                  restart;    // reset the book in the middle of an update

    constraint c_sym { sym dist { [SYMBOL_W'(0):SYMBOL_W'(NUM_ASSETS-1)] :/ 90,
                                  [SYMBOL_W'(NUM_ASSETS):SYMBOL_W'(7)] :/ 10 }; }
    constraint c_mt  { mt dist { MSG_ADD := w_add, MSG_REDUCE := w_reduce,
                                 MSG_DELETE := 5, MSG_RSVD := 5 }; }
    constraint c_gap { gap_kind dist { GAP_B2B := w_b2b, GAP_SHORT := 35, GAP_LONG := w_long }; }

    // A uniform pick rarely reaches the bottom level of a full book. The bias makes every
    // seed hit the bottom-level REDUCE bins.
    constraint c_last { pick_last dist { 1 := 20, 0 := 80 }; }

    constraint c_miss { red_miss  dist { 1 := 25, 0 := 75 }; }
    constraint c_mode { red_mode  dist { 0 := 50, 1 := 20, 2 := 30 }; }
    constraint c_ovl  { overlap   dist { 1 := w_overlap, 0 := 100 - w_overlap }; }
    constraint c_rst  { restart   dist { 1 := w_restart, 0 := 1000 - w_restart }; }
  endclass

  // Fields drawn after book_kind. gap_kind and n_live are set before randomize().
  class book_body;
    gap_e        gap_kind;  // spacing class taken from book_kind
    int          n_live;    // live levels on the target book
    int unsigned max_qty;   // largest quantity of the run

    rand int unsigned      tick;       // price tick
    rand logic [QTY_W-1:0] qty;
    rand int unsigned      live_pick;  // live level a REDUCE targets
    rand int unsigned      gap;        // idle cycles before the update

    constraint c_tick { tick < PRICE_TICKS; }
    constraint c_qty  { qty inside {[1:max_qty]}; }
    constraint c_pick { (n_live >  0) -> live_pick < n_live;
                        (n_live == 0) -> live_pick == 0; }
    constraint c_gap  { (gap_kind == GAP_B2B)   -> gap == 0;
                        (gap_kind == GAP_SHORT) -> gap inside {[1:4]};
                        (gap_kind == GAP_LONG)  -> gap inside {[5:MAX_GAP]}; }
  endclass

  // What happened to one transaction, for coverage
  typedef enum int {
    T_ADD_NEW,    // ADD, new level
    T_ADD_AGG,    // ADD, aggregated into a level
    T_ADD_EVICT,  // ADD, worst level of a full book evicted
    T_ADD_DROP,   // ADD, dropped by a full book
    T_REDUCE,     // REDUCE, level kept with less quantity
    T_REMOVE,     // REDUCE, level removed
    T_RED_MISS,   // REDUCE of a price not in the book
    T_IGNORED,    // DELETE or RSVD
    T_BAD_SYMBOL  // symbol out of range
  } txn_out_e;

  // Clock and reset
  logic core_clk;
  logic core_rst_n;

  initial core_clk = 1'b0;
  always #(CORE_PERIOD_NS/2.0) core_clk = ~core_clk;

  // DUT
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
    .core_clk          (core_clk),
    .core_rst_n        (core_rst_n),
    .s_axis_tdata      (s_axis_tdata),
    .s_axis_tvalid     (s_axis_tvalid),
    .s_axis_tready     (s_axis_tready),
    .tob_bid_price     (tob_bid_price),
    .tob_bid_qty       (tob_bid_qty),
    .tob_ask_price     (tob_ask_price),
    .tob_ask_qty       (tob_ask_qty),
    .tob_timestamp     (tob_timestamp),
    .tob_updated       (tob_updated),
    .book_busy         (book_busy),
    .reduce_miss_count (reduce_miss_count),
    .depth_rd_addr     (depth_rd_addr),
    .depth_rd_en       (depth_rd_en),
    .depth_rd_data     (depth_rd_data)
  );

  // Scoreboard
  int unsigned txn_id = 0;  // number of the transaction in flight

  int unsigned n_out [txn_out_e];  // per-outcome tallies for the summary
  int unsigned n_strobe_exp = 0;   // top-of-book changes the model predicts
  int unsigned max_busy     = 0;   // longest book_busy seen, in cycles
  int unsigned n_miss_exp   = 0;   // REDUCE misses the model predicts
  int unsigned n_overlap    = 0;   // updates presented against a busy book
  int unsigned n_reset      = 0;   // resets in the middle of an update
  bit          restart_due  = 1'b0;  // a reset was drawn and has not run yet

  // Count and print one failed check
  task automatic fail(input string msg);
    errors++;
    $display("  [FAIL] txn %0d: %s", txn_id, msg);
  endtask

  // Every tob_updated pulse after reset, counted by a monitor that only writes
  int unsigned strobe_total = 0;

  always @(posedge core_clk) begin
    if (core_rst_n) begin
      for (int a = 0; a < NUM_ASSETS; a++) begin
        if (tob_updated[a]) begin
          strobe_total++;
        end
      end
    end
  end

  // Reference book per asset and side
  ref_book rb [NUM_ASSETS][2];

  // Coverage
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

    // Depth of the target book before the update
    cp_depth : coverpoint depth iff (sym < NUM_ASSETS)
                               { bins empty   = {0};
                                 bins shallow = {[1:7]};
                                 bins deep    = {[8:NUM_LEVELS-1]};
                                 bins full    = {NUM_LEVELS}; }

    // Level the update landed on or hit
    cp_level : coverpoint idx iff (idx >= 0)
                               { bins top    = {0};
                                 bins upper  = {[1:7]};
                                 bins lower  = {[8:NUM_LEVELS-2]};
                                 bins bottom = {NUM_LEVELS-1}; }

    cp_out   : coverpoint out;  // every outcome of txn_out_e

    // Idle cycles between the book returning to IDLE and this update
    cp_gap   : coverpoint gap  { bins back_to_back = {0};
                                 bins short_gap    = {[1:4]};
                                 bins long_gap     = {[5:MAX_GAP]}; }

    // Whether the top of book changed, legal assets only
    cp_tob   : coverpoint tob_chg iff (sym < NUM_ASSETS)
                               { bins changed = {1}; bins unchanged = {0}; }

    x_mt_depth : cross cp_mt, cp_depth;
    x_mt_level : cross cp_mt, cp_level {
      // DELETE, RSVD and REDUCE misses land on no level (idx is -1)
      ignore_bins no_level = binsof(cp_mt.delete) || binsof(cp_mt.rsvd);
    }
    x_mt_gap   : cross cp_mt, cp_gap;
  endgroup

  cg_book cov = new();

  // The x_mt_depth bins hit so far, so the top-up can find the gaps. Legal assets only.
  bit mt_depth_hit [4][4];  // [message type][depth bin]

  // Depth bin of a book depth, in the order of cp_depth
  function automatic int depth_bin(input int book_depth);
    return (book_depth == 0) ? 0 : (book_depth <= 7) ? 1 : (book_depth < NUM_LEVELS) ? 2 : 3;
  endfunction

  // C1. Every level of both sides of an asset matches the reference book
  task automatic check_book(input int a);
    lvl_t expected;
    for (int s = 0; s < 2; s++) begin
      for (int level_idx = 0; level_idx < NUM_LEVELS; level_idx++) begin
        expected = rb[a][s].level(level_idx);
        checks++;
        if (dut.book[a][s][level_idx].price    !== expected.level_price ||
            dut.book[a][s][level_idx].quantity !== expected.qty) begin
          fail($sformatf(
            "book[%0d][%0d][%0d] = {px %0d, qty %0d}, expected {px %0d, qty %0d}",
            a, s, level_idx,
            dut.book[a][s][level_idx].price,
            dut.book[a][s][level_idx].quantity,
            expected.level_price, expected.qty));
        end
      end
    end
  endtask

  // C2. Top-of-book outputs match level 0 of the reference book
  task automatic check_tob(input int a);
    lvl_t b, k;  // reference level 0 of the bid side and of the ask side
    b = rb[a][SIDE_BID].level(0);
    k = rb[a][SIDE_ASK].level(0);
    checks++;
    if (tob_bid_price[a] !== b.level_price || tob_bid_qty[a] !== b.qty) begin
      fail($sformatf("ToB bid asset %0d = {%0d, %0d}, expected {%0d, %0d}", a,
                     tob_bid_price[a], tob_bid_qty[a], b.level_price, b.qty));
    end
    checks++;
    if (tob_ask_price[a] !== k.level_price || tob_ask_qty[a] !== k.qty) begin
      fail($sformatf("ToB ask asset %0d = {%0d, %0d}, expected {%0d, %0d}", a,
                     tob_ask_price[a], tob_ask_qty[a], k.level_price, k.qty));
    end
  endtask

  // C3. Each side is strictly price ordered with every empty level below every occupied one.
  // It compares DUT levels with each other, so a wrong reference book cannot hide a DUT bug.
  task automatic check_ordering(input int a);
    for (int s = 0; s < 2; s++) begin
      bit seen_empty;
      seen_empty = 1'b0;
      for (int level_idx = 0; level_idx < NUM_LEVELS; level_idx++) begin
        if (dut.book[a][s][level_idx].quantity == 0) begin
          seen_empty = 1'b1;
        end else begin
          checks++;
          if (seen_empty) begin
            fail($sformatf("book[%0d][%0d]: occupied level %0d below an empty one",
                           a, s, level_idx));
          end
          if (level_idx > 0 && dut.book[a][s][level_idx-1].quantity != 0) begin
            checks++;
            if (!rb[a][s].better(dut.book[a][s][level_idx-1].price,
                                 dut.book[a][s][level_idx].price)) begin
              fail($sformatf("book[%0d][%0d]: level %0d px %0d not better than level %0d px %0d",
                             a, s, level_idx-1,
                             dut.book[a][s][level_idx-1].price,
                             level_idx, dut.book[a][s][level_idx].price));
            end
          end
        end
      end
    end
  endtask

  // Drive one update from a negedge and check what follows. Checks run on the negedge where
  // book_busy falls. The book is written by then, and tob_updated is high only in that cycle.
  task automatic do_txn(input logic [SYMBOL_W-1:0] sym,
                        input logic                side,
                        input logic [PRICE_W-1:0]  price,
                        input logic [QTY_W-1:0]    qty,
                        input msg_type_e           mt,
                        input int                  gap,
                        input bit                  presented,     // held since the previous call
                        input bit                  ovl,           // drive next_update while busy
                        input book_update_t        next_update);  // left held for the next call
    book_update_t u;
    bit           legal;
    int           a, idx, depth, busy;
    lvl_t         tob_before [2];
    bit           tob_changed;
    book_out_e    book_result;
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

    // The update is taken at the first edge with tready high
    for (int w = 0; w < 100; w++) begin
      @(posedge core_clk);
      if (s_axis_tready) begin
        break;
      end
    end
    @(negedge core_clk);
    s_axis_tvalid = 1'b0;
    s_axis_tdata  = '0;
    @(negedge core_clk);  // LOAD has raised book_busy by now

    if (ovl) begin
      // C9. For a legal update the book is busy here, so tready must be low and the update waits
      s_axis_tdata  = next_update;
      s_axis_tvalid = 1'b1;
      n_overlap++;
      if (legal) begin
        checks++;
        if (s_axis_tready || book_busy == '0) begin
          fail("tready high (or book idle) while an update is in flight");
        end
      end
    end

    // C5. book_busy falls within the limit
    busy = 0;
    while (book_busy != '0 && busy <= 4 * BOOK_MAX_BUSY) begin
      busy++;
      @(negedge core_clk);
    end
    if (busy > max_busy) begin
      max_busy = busy;
    end

    checks++;
    if (busy > BOOK_MAX_BUSY) begin
      fail($sformatf("book_busy high for %0d cycles, limit %0d", busy, BOOK_MAX_BUSY));
    end

    if (!legal) begin
      // An out-of-range symbol must be discarded with no side effects at all
      out = T_BAD_SYMBOL;
      checks++;
      if (busy != 0) begin
        fail($sformatf("out-of-range symbol %0d made the book busy", sym));
      end
      checks++;
      if (tob_updated != '0) begin
        fail($sformatf("out-of-range symbol %0d produced a tob_updated strobe", sym));
      end
      for (int scan_asset = 0; scan_asset < NUM_ASSETS; scan_asset++) begin
        check_book(scan_asset);
      end
      n_out[out]++;
      cov.sample(mt, side, a, 0, -1, out, gap, 1'b0);
      return;
    end

    // Apply the update to the reference book
    tob_before[SIDE_BID] = rb[a][SIDE_BID].level(0);
    tob_before[SIDE_ASK] = rb[a][SIDE_ASK].level(0);
    depth = rb[a][side].depth();

    if (mt == MSG_ADD || mt == MSG_REDUCE) begin
      if (mt == MSG_ADD) begin
        book_result = rb[a][side].add(price, qty, idx);
      end else begin
        book_result = rb[a][side].reduce(price, qty, idx);
      end
      case (book_result)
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
      out = T_IGNORED;  // the book ignores DELETE and RSVD
    end

    tob_changed = (rb[a][SIDE_BID].level(0) != tob_before[SIDE_BID]) ||
                  (rb[a][SIDE_ASK].level(0) != tob_before[SIDE_ASK]);
    if (tob_changed) begin
      n_strobe_exp++;
    end

    check_book(a);
    check_tob(a);
    check_ordering(a);

    // C8. The miss counter equals the model's count
    checks++;
    if (int'(reduce_miss_count) != n_miss_exp) begin
      fail($sformatf("reduce_miss_count = %0d, expected %0d (%s)",
                     reduce_miss_count, n_miss_exp, out.name()));
    end

    // C4. tob_updated pulses on this asset exactly when its top changed, and on no other asset
    checks++;
    if (tob_updated[a] !== tob_changed) begin
      fail($sformatf("asset %0d tob_updated = %0b, top of book %s",
                     a, tob_updated[a],
                     tob_changed ? "DID change" : "did NOT change"));
    end
    checks++;
    if ((tob_updated & ~(NUM_ASSETS'(1) << a)) != '0) begin
      fail($sformatf("tob_updated = %b pulsed for an asset other than %0d",
                     tob_updated, a));
    end

    n_out[out]++;
    mt_depth_hit[int'(mt)][depth_bin(depth)] = 1'b1;
    cov.sample(mt, side, a, depth, idx, out, gap, tob_changed);
  endtask

  // Send one directed update through do_txn, so the model, the checks and the coverage see it
  task automatic send_directed(input int a, input bit side, input msg_type_e mt,
                               input logic [PRICE_W-1:0] price);
    book_update_t none;
    none = '0;
    txn_id++;
    do_txn(SYMBOL_W'(a), side, price, QTY_W'(1), mt, 0, 1'b0, 1'b0, none);
  endtask

  // Price of a tick
  function automatic logic [PRICE_W-1:0] tick_price(input int unsigned tick);
    return price_base + price_step * PRICE_W'(tick);
  endfunction

  // First price tick that is not a live level of book {a, s}
  function automatic logic [PRICE_W-1:0] free_price(input int a, input bit s);
    logic [PRICE_W-1:0] candidate;
    for (int tick_idx = 0; tick_idx < PRICE_TICKS; tick_idx++) begin
      candidate = tick_price(tick_idx);
      if (!rb[a][s].has(candidate)) begin
        return candidate;
      end
    end
    return price_base;
  endfunction

  // Coverage top-up. For each x_mt_depth bin the random run missed, such as DELETE into a
  // full book, it brings the nearest book to the bin's depth and sends that message type.
  task automatic topup();
    int n_missing = 0, n_filled = 0;
    for (int msg_idx = 0; msg_idx < 4; msg_idx++) begin
      for (int depth_bin_idx = 0; depth_bin_idx < 4; depth_bin_idx++) begin
        if (!mt_depth_hit[msg_idx][depth_bin_idx]) begin
          int                 low_depth, high_depth, best_asset, best_side, best_depth, book_depth;
          logic [PRICE_W-1:0] price;
          n_missing++;
          low_depth  = (depth_bin_idx == 0) ? 0 : (depth_bin_idx == 1) ? 1 :
                       (depth_bin_idx == 2) ? 8 : NUM_LEVELS;
          high_depth = (depth_bin_idx == 0) ? 0 : (depth_bin_idx == 1) ? 7 :
                       (depth_bin_idx == 2) ? NUM_LEVELS - 1 : NUM_LEVELS;

          // Pick the deepest book not above the bin. If every book is too deep, pick the
          // shallowest one, which is drained below.
          best_asset = 0;
          best_side  = 0;
          best_depth = -1;
          for (int scan_asset = 0; scan_asset < NUM_ASSETS; scan_asset++) begin
            for (int ss = 0; ss < 2; ss++) begin
              book_depth = rb[scan_asset][ss].depth();
              if (book_depth <= high_depth && book_depth > best_depth) begin
                best_asset = scan_asset;
                best_side  = ss;
                best_depth = book_depth;
              end
            end
          end
          if (best_depth < 0) begin
            best_depth = rb[0][0].depth();
            for (int scan_asset = 0; scan_asset < NUM_ASSETS; scan_asset++) begin
              for (int ss = 0; ss < 2; ss++) begin
                if (rb[scan_asset][ss].depth() < best_depth) begin
                  best_asset = scan_asset;
                  best_side  = ss;
                  best_depth = rb[scan_asset][ss].depth();
                end
              end
            end
          end

          // Drain by reducing the best level by its whole quantity, which removes it
          while (rb[best_asset][best_side].depth() > high_depth) begin
            lvl_t top;
            top = rb[best_asset][best_side].level(0);
            txn_id++;
            do_txn(SYMBOL_W'(best_asset), bit'(best_side), top.level_price, top.qty,
                   MSG_REDUCE, 0, 1'b0, 1'b0, '0);
          end

          // Fill with new price levels until the book reaches the bin's depth
          while (rb[best_asset][best_side].depth() < low_depth &&
                 !mt_depth_hit[msg_idx][depth_bin_idx]) begin
            // xsim hangs if free_price() is passed straight to send_directed
            price = free_price(best_asset, bit'(best_side));
            send_directed(best_asset, bit'(best_side), MSG_ADD, price);
          end

          // Send the message itself, a REDUCE of a live level when there is one
          if (!mt_depth_hit[msg_idx][depth_bin_idx]) begin
            price = free_price(best_asset, bit'(best_side));
            if (msg_idx == int'(MSG_REDUCE) && rb[best_asset][best_side].depth() > 0) begin
              price = rb[best_asset][best_side].level(0).level_price;
            end
            send_directed(best_asset, bit'(best_side), msg_type_e'(msg_idx), price);
          end
          if (mt_depth_hit[msg_idx][depth_bin_idx]) begin
            n_filled++;
          end
        end
      end
    end
    $display("\n  top-up: %0d x_mt_depth bins still empty after the random run, %0d filled",
             n_missing, n_filled);
  endtask

  // Coverage sweep. A fixed run of updates that reaches every bin of cg_book on any seed,
  // except the x_mt_depth bins that topup() fills. It empties the bid book of SWEEP_ASSET,
  // then builds it again a level at a time, so each update lands where a bin needs it.
  localparam int SWEEP_ASSET = 0;                      // asset whose bid book the sweep rebuilds
  localparam int SWEEP_QTY   = 2;                      // shares of a level, a REDUCE of 1 keeps it
  localparam int SHORT_GAP   = 2;                      // a gap in the short bin of cp_gap
  localparam int LONG_GAP    = 5;                      // a gap in the long bin
  localparam int UPPER_LEVEL = 1;                      // a level in the upper bin of cp_level
  localparam int LOWER_LEVEL = 8;                      // a level in the lower bin
  localparam int TOP_TICK    = PRICE_TICKS - 1;        // tick of the best level the sweep builds
  localparam int DROP_TICK   = TOP_TICK - NUM_LEVELS;  // below every level of the full book

  // Updates of the sweep and the idle cycles before each, in the order sweep() sends them
  book_update_t sweep_updates [$];
  int unsigned  sweep_gaps    [$];

  // Queue one update of the sweep
  function automatic void sweep_step(input int unsigned asset, input logic side,
                                     input msg_type_e mt, input logic [PRICE_W-1:0] price,
                                     input int unsigned qty, input int unsigned gap);
    book_update_t u;
    u           = '0;
    u.symbol_id = SYMBOL_W'(asset);
    u.side      = side;
    u.msg_type  = mt;
    u.price     = price;
    u.quantity  = QTY_W'(qty);
    sweep_updates.push_back(u);
    sweep_gaps.push_back(gap);
  endfunction

  // Every step is queued from the book as it is now, then sent through one call of do_txn
  task automatic sweep();
    lvl_t               level_now;     // a level of the book before the sweep
    int unsigned        depth_now;     // levels of the book before the sweep
    logic [PRICE_W-1:0] top_price;     // price of the best level the sweep builds
    logic [PRICE_W-1:0] evict_price;   // between the last two levels of the full book
    book_update_t       u;

    // Every asset and side once, and an out-of-range symbol. RSVD changes no book.
    for (int unsigned asset = 0; asset <= NUM_ASSETS; asset++) begin
      sweep_step(asset, SIDE_BID, MSG_RSVD, '0, 1, 0);
      sweep_step(asset, SIDE_ASK, MSG_RSVD, '0, 1, 0);
    end

    // Empty the bid book. A REDUCE of a level's whole quantity removes it.
    depth_now = rb[SWEEP_ASSET][SIDE_BID].depth();
    for (int unsigned level = 0; level < depth_now; level++) begin
      level_now = rb[SWEEP_ASSET][SIDE_BID].level(level);
      sweep_step(SWEEP_ASSET, SIDE_BID, MSG_REDUCE, level_now.level_price, level_now.qty, 0);
    end

    // On one level. Every message type after every gap class, a level kept, an aggregate,
    // a level removed and a miss. A DELETE leaves the top as it was.
    top_price = tick_price(TOP_TICK);
    sweep_step(SWEEP_ASSET, SIDE_BID, MSG_ADD,    top_price, SWEEP_QTY, 0);          // new level
    sweep_step(SWEEP_ASSET, SIDE_BID, MSG_REDUCE, top_price, 1,         SHORT_GAP);  // level kept
    sweep_step(SWEEP_ASSET, SIDE_BID, MSG_DELETE, top_price, 1,         LONG_GAP);   // top unchanged
    sweep_step(SWEEP_ASSET, SIDE_BID, MSG_RSVD,   top_price, 1,         0);
    sweep_step(SWEEP_ASSET, SIDE_BID, MSG_DELETE, top_price, 1,         0);
    sweep_step(SWEEP_ASSET, SIDE_BID, MSG_RSVD,   top_price, 1,         SHORT_GAP);
    sweep_step(SWEEP_ASSET, SIDE_BID, MSG_DELETE, top_price, 1,         SHORT_GAP);
    sweep_step(SWEEP_ASSET, SIDE_BID, MSG_RSVD,   top_price, 1,         LONG_GAP);
    sweep_step(SWEEP_ASSET, SIDE_BID, MSG_ADD,    top_price, 1,         LONG_GAP);   // aggregated
    sweep_step(SWEEP_ASSET, SIDE_BID, MSG_REDUCE, top_price, 1,         0);          // level kept
    sweep_step(SWEEP_ASSET, SIDE_BID, MSG_REDUCE, top_price, SWEEP_QTY, LONG_GAP);   // level removed
    sweep_step(SWEEP_ASSET, SIDE_BID, MSG_REDUCE, top_price, 1,         0);          // a miss

    // Build the book from the best price down, so the ADDs land on the top, upper, lower and
    // bottom levels. The first one comes after a short gap.
    for (int unsigned level = 0; level < NUM_LEVELS; level++) begin
      sweep_step(SWEEP_ASSET, SIDE_BID, MSG_ADD, tick_price(TOP_TICK - level), SWEEP_QTY,
                 (level == 0) ? SHORT_GAP : 0);
    end

    // On the full book. A price below every level is dropped, and one between the last two
    // levels evicts the last. Then a REDUCE on an upper, a lower and the bottom level.
    evict_price = tick_price(DROP_TICK + 1) + (price_step >> 1);
    sweep_step(SWEEP_ASSET, SIDE_BID, MSG_ADD,    tick_price(DROP_TICK), SWEEP_QTY, 0);
    sweep_step(SWEEP_ASSET, SIDE_BID, MSG_ADD,    evict_price,           SWEEP_QTY, 0);
    sweep_step(SWEEP_ASSET, SIDE_BID, MSG_REDUCE, tick_price(TOP_TICK - UPPER_LEVEL), 1, 0);
    sweep_step(SWEEP_ASSET, SIDE_BID, MSG_REDUCE, tick_price(TOP_TICK - LOWER_LEVEL), 1, 0);
    sweep_step(SWEEP_ASSET, SIDE_BID, MSG_REDUCE, evict_price,           SWEEP_QTY, 0);

    for (int unsigned step = 0; step < sweep_updates.size(); step++) begin
      u = sweep_updates[step];
      repeat (sweep_gaps[step]) @(negedge core_clk);
      txn_id++;
      do_txn(u.symbol_id, u.side, u.price, u.quantity, u.msg_type, int'(sweep_gaps[step]),
             1'b0, 1'b0, '0);
    end
    $display("  sweep: %0d directed updates", sweep_updates.size());
  endtask

  // C7. One check per coverpoint and cross, passing at 100%
  task automatic cov_line(input string name, input real pct);
    checks++;
    if (pct < 100.0) begin
      errors++;
      $display("  [FAIL] C7 coverage %-11s %5.1f%%", name, pct);
    end else begin
      $display("  [ ok ] C7 coverage %-11s %5.1f%%", name, pct);
    end
  endtask

  // The (covered, total) form of get_inst_coverage() crashes the xsim 2025.2 kernel here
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

  // The random objects
  book_knobs knobs;
  book_kind  k;
  book_body  b;

  // Generate one update from the current state of the reference book
  task automatic gen_txn(output book_update_t u, output int gap, output bit ovl);
    int                 a, n_live, pos, level_qty;
    bit                 legal;
    logic [PRICE_W-1:0] price;
    logic [QTY_W-1:0]   qty;

    if (k.randomize() == 0) begin
      $fatal(1, "book_kind randomize() failed");
    end
    legal  = (k.sym < SYMBOL_W'(NUM_ASSETS));
    a      = int'(k.sym);
    n_live = legal ? rb[a][k.side].depth() : 0;

    b.gap_kind = k.gap_kind;
    b.n_live   = n_live;
    b.max_qty  = knobs.max_qty;
    if (b.randomize() == 0) begin
      $fatal(1, "book_body randomize() failed");
    end

    price = tick_price(b.tick);
    qty   = b.qty;

    // A REDUCE normally targets a live level, red_miss picks a random tick that is often not live
    if (k.mt == MSG_REDUCE && legal && !k.red_miss && n_live > 0) begin
      pos       = k.pick_last ? (n_live - 1) : int'(b.live_pick);
      price     = rb[a][k.side].levels[pos].level_price;
      level_qty = int'(rb[a][k.side].levels[pos].qty);
      case (k.red_mode)
        0:       qty = QTY_W'((level_qty > 1) ? (1 + (int'(b.qty) % (level_qty - 1))) : level_qty);  // partial
        1:       qty = QTY_W'(level_qty);                                                             // exact
        default: qty = QTY_W'(level_qty + 1 + (int'(b.qty) % 100));                                   // over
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
    if (k.restart) begin
      restart_due = 1'b1;
    end
  endtask

  // Empty reference books, one per asset and side
  task automatic new_books();
    for (int unsigned scan_asset = 0; scan_asset < NUM_ASSETS; scan_asset++) begin
      for (int unsigned scan_side = 0; scan_side < 2; scan_side++) begin
        rb[scan_asset][scan_side] = new(bit'(scan_side));
      end
    end
  endtask

  // Reset the book while an update is in it, then check that nothing is left
  task automatic reset_midway();
    book_update_t u;
    int           unused_gap;
    bit           unused_ovl;
    int unsigned  wait_cycles;  // from the accept to the reset
    int unsigned  low_cycles;   // length of the reset

    // C6 for the stretch up to here
    repeat (2) @(negedge core_clk);
    checks++;
    if (strobe_total != n_strobe_exp) begin
      fail($sformatf("C6 before a reset, %0d tob_updated pulses, expected %0d",
                     strobe_total, n_strobe_exp));
    end

    // Present an update, then cut it after a drawn number of cycles
    gen_txn(u, unused_gap, unused_ovl);
    s_axis_tdata  = u;
    s_axis_tvalid = 1'b1;
    for (int unsigned waited = 0; waited <= 100; waited++) begin
      @(posedge core_clk);
      if (s_axis_tready) begin
        break;
      end
      if (waited == 100) begin
        fail("tready never rose before a reset");
      end
    end
    @(negedge core_clk);
    s_axis_tvalid = 1'b0;
    s_axis_tdata  = '0;
    wait_cycles   = $urandom_range(12, 0);
    low_cycles    = $urandom_range(3, 1);
    repeat (wait_cycles) @(negedge core_clk);
    core_rst_n = 1'b0;
    repeat (low_cycles) @(negedge core_clk);
    core_rst_n = 1'b1;

    new_books();
    n_miss_exp = 0;
    repeat (4) @(negedge core_clk);
    for (int unsigned scan_asset = 0; scan_asset < NUM_ASSETS; scan_asset++) begin
      check_book(scan_asset);
      check_tob(scan_asset);
    end
    checks++;
    if (reduce_miss_count !== '0 || book_busy !== '0 || s_axis_tready !== 1'b1) begin
      fail($sformatf("after a reset miss count %0d, book_busy %b, tready %b",
                     reduce_miss_count, book_busy, s_axis_tready));
    end

    // The cut update may or may not have strobed
    n_strobe_exp = strobe_total;
    n_reset++;
    restart_due = 1'b0;  // a restart drawn by gen_txn above is served by this one
  endtask

  // Main
  initial begin
    book_update_t cur, pend;
    int           cur_gap, pend_gap;
    bit           cur_ovl, pend_ovl, have_pend, presented;

    plusarg_found = $value$plusargs("SEED=%d", SEED);
    plusarg_found = $value$plusargs("NTXN=%d", NTXN);
    process::self().srandom(SEED);  // seeds the random objects, created after it
    knobs = new();
    k     = new();
    b     = new();

    if (knobs.randomize() == 0) begin
      $fatal(1, "book_knobs randomize() failed");
    end
    price_base  = PRICE_W'(knobs.base());
    price_step  = PRICE_W'(knobs.step);
    k.w_add     = knobs.w_add;
    k.w_reduce  = knobs.w_reduce;
    k.w_b2b     = knobs.w_b2b;
    k.w_long    = knobs.w_long;
    k.w_overlap = knobs.w_overlap;
    k.w_restart = knobs.w_restart;

    $display("\n==============================================================");
    $display(" Order Book constrained-random bench");
    $display("   seed = %0d, transactions = %0d", SEED, NTXN);
    $display("   price_base = %0d, price_step = %0d, max_qty = %0d",
             price_base, price_step, knobs.max_qty);
    $display("   weights add %0d, reduce %0d, back to back %0d, long %0d, overlap %0d, restart %0d",
             knobs.w_add, knobs.w_reduce, knobs.w_b2b, knobs.w_long,
             knobs.w_overlap, knobs.w_restart);
    $display("==============================================================");

    s_axis_tdata  = '0;
    s_axis_tvalid = 1'b0;
    depth_rd_addr = '0;
    depth_rd_en   = 1'b0;
    core_rst_n    = 1'b0;

    new_books();
    for (int outcome_idx = T_ADD_NEW; outcome_idx <= T_BAD_SYMBOL; outcome_idx++) begin
      n_out[txn_out_e'(outcome_idx)] = 0;
    end

    repeat (8) @(negedge core_clk);
    core_rst_n = 1'b1;
    repeat (4) @(negedge core_clk);

    // Random transactions
    have_pend = 1'b0;
    for (txn_id = 1; txn_id <= NTXN; txn_id++) begin
      // Reset when one was drawn, or at the middle of the run if none has been yet. Never while
      // an update is held over, and never inside topup() or sweep().
      if (!have_pend && (restart_due || (n_reset == 0 && txn_id > NTXN / 2))) begin
        reset_midway();
      end

      if (have_pend) begin
        cur       = pend;  // already held against tready
        cur_gap   = 0;
        cur_ovl   = pend_ovl;
        presented = 1'b1;
      end else begin
        gen_txn(cur, cur_gap, cur_ovl);
        presented = 1'b0;
        repeat (cur_gap) @(negedge core_clk);
      end

      // Maybe present the next update while this one is busy. It is drawn from the book as it
      // is now, and the model sees the updates in order, so a stale REDUCE is simply a miss.
      have_pend = cur_ovl && (txn_id < NTXN);
      if (have_pend) begin
        gen_txn(pend, pend_gap, pend_ovl);
      end

      do_txn(cur.symbol_id, cur.side, cur.price, cur.quantity,
             msg_type_e'(cur.msg_type), cur_gap, presented, have_pend, pend);
    end

    topup();
    sweep();

    // C6. The total of tob_updated pulses equals the top-of-book changes the model expects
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
    $display("    mid-run resets       %0d", n_reset);
    check_min("resets in the middle of an update", n_reset, 1);

    $display("\n  coverage:");
    report_coverage();

    $display("\n==============================================================");
    $display("  order_book_crv_tb : %0d checks, %0d failures", checks, errors);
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
    #50_000_000;
    $display("  [FAIL] watchdog timeout");
    $display("  order_book_crv_tb : %0d checks, %0d failures", checks, errors + 1);
    $display("  RESULT: TIMEOUT");
    $finish;
  end

endmodule
