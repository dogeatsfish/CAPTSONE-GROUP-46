//==============================================================================
// alpha_engine_crv_tb
//
// Constrained-random bench of alpha_engine_core against a reference model of its strategies.
//
// Three engines see the same random top-of-book updates and portfolio states. dut_ema runs the
// EMA mean reversion strategy of the built chip and dut_pairs the pairs spread strategy, with
// the chip's settings except a short RATE_LIMIT. dut_skew runs the EMA strategy with a nonzero
// SKEW_SHIFT, so the shift of the position's lean and its rounding show. Each asset's quotes
// drift around a level that jumps past THRESHOLD now and then, and rarely to an end of the
// price range. A book side can be empty as in the chip, and the quotes can cross. Some
// quantities, positions and signals need the upper bits of the datapath. Strobes keep the
// engine's spacing rule, and some strobe several assets at once. book_busy is high on one asset
// at a time as in the chip. Some strobes come while their own book is busy, which the chip never
// does, to test the engine's mask. Now and then every engine is reset mid-run, and the model
// drops any order in flight. The directed bench alpha_engine_core_tb covers fixed corners.
//
// Checks of every order, and of every cycle the model predicts one for.
//   M1  the order matches the model's direction, price, quantity, ticker and timestamp
//   M2  an order comes in exactly the cycle the model predicts, and never otherwise
//   K1  m_axis_order_tvalid is high for one cycle at a time
//   K2  no X on any order field while m_axis_order_tvalid is high, only on xsim as Verilator
//       has no X
//   K3  the order quantity is above 0
// Checks at the end.
//   M3  each engine had orders compared with the model
//   M4  each engine held its depth read port at 0 in every cycle, as no strategy reads depth
//   K4  each engine had orders checked against the contract
//   C1  every coverage bin was hit (a top-up phase builds the rare ones)
//
// Clock is core_clk. A run of the default +NUPD takes about 34,000 cycles.
// +SEED seeds the run and +NUPD sets the number of updates. The bench prints both.
// Each seed also draws some of the stimulus weights, the knobs, and the bench prints them.
//   python verif/run_tb.py alpha_engine_crv +SEED=12345
// See TODO.md, "Compile API is synthesis-only".
//==============================================================================

`timescale 1ns/1ps

module alpha_engine_crv_tb
  import ct_pkg::*;
  import ct_tb_pkg::*;
;

  // Knobs, overridable from the command line
  int unsigned SEED = 32'hA1FA0001;  // random seed
  int unsigned NUPD = 3000;          // random top-of-book updates
  int plusarg_found;  // return of $value$plusargs, which the bench does not need

  // book_busy in a strobe cycle
  typedef enum int {
    BUSY_NONE,     // no book busy
    BUSY_ENDED,    // a strobed asset's book went idle as the strobe came, as in the chip
    BUSY_BLOCKED,  // a strobed asset's book is busy, so the engine skips that asset
    BUSY_OTHER     // only an asset without a strobe is busy
  } busy_e;

  // Cycles from the previous strobe
  typedef enum int {
    GAP_MIN,    // the engine's minimum
    GAP_SHORT,  // up to the book's fastest cadence
    GAP_LONG    // longer
  } gap_e;

  // Available cash
  typedef enum int {
    CASH_NEGATIVE,  // below 0
    CASH_ZERO,      // none
    CASH_ONE,       // the least that allows a buy
    CASH_POSITIVE,  // a normal amount
    CASH_WIDE       // a normal amount moved above the low half, which is 0
  } cash_e;

  // A strategy's decision on a pick
  typedef enum int {
    DECISION_BUY,   // signal below -THRESHOLD
    DECISION_SELL,  // signal above THRESHOLD
    DECISION_NONE   // signal within THRESHOLD of 0
  } decision_e;

  // What became of a decision. A drop names the one condition that stopped the order.
  typedef enum int {
    OUTCOME_NONE,      // no signal
    OUTCOME_ISSUED,    // an order
    OUTCOME_COOLDOWN,  // dropped by the cooldown
    OUTCOME_NO_QTY,    // dropped because the side has no quantity
    OUTCOME_NO_CASH,   // a buy dropped because there is no cash
    OUTCOME_SEVERAL    // dropped for more than one reason
  } outcome_e;

  // A signal against THRESHOLD, counted only while an order on its side could go out
  typedef enum int {
    AT_BUY_THRESHOLD,     // -THRESHOLD, no buy
    PAST_BUY_THRESHOLD,   // one below -THRESHOLD, a buy
    AT_SELL_THRESHOLD,    // THRESHOLD, no sell
    PAST_SELL_THRESHOLD,  // one above THRESHOLD, a sell
    AWAY_FROM_THRESHOLD   // any other signal
  } threshold_e;

  // The top of book of an asset
  typedef enum int {
    SHAPE_TWO_SIDED,  // a bid and an ask, the ask not below the bid
    SHAPE_BID_EMPTY,  // no bid, price and quantity 0 as the book shows it
    SHAPE_ASK_EMPTY,  // no ask, price and quantity 0 as the book shows it
    SHAPE_CROSSED     // the ask below the bid
  } shape_e;

  // Size of a signal against the price range
  typedef enum int {
    SIGNAL_NARROW,     // within half the price range of 0
    SIGNAL_HALF_BUY,   // half the price range or more below 0
    SIGNAL_FULL_BUY,   // the price range or more below 0
    SIGNAL_HALF_SELL,  // half the price range or more above 0
    SIGNAL_FULL_SELL   // the price range or more above 0
  } signal_size_e;

  // Cycles from an engine's last order of an asset to a decision only the cooldown can stop
  typedef enum int {
    COOLDOWN_MIN_GAP,       // MIN_GAP_CYCLES, the cooldown that order has just started
    COOLDOWN_LAST_BLOCKED,  // one less than COOLDOWN_CYCLES, the last strobe the cooldown stops
    COOLDOWN_FIRST_OPEN,    // COOLDOWN_CYCLES, the first strobe the cooldown lets through
    COOLDOWN_OTHER          // any other distance
  } cooldown_e;

  // Engine settings of the built chip (commontrader_top), except RATE_LIMIT
  localparam int EMA_SHIFT  = 4;    // the engine default
  localparam int THRESHOLD  = 100;  // ENGINE_THRESHOLD
  localparam int SKEW_SHIFT = 0;    // ENGINE_SKEW_SHIFT
  localparam int PAIR_A     = 0;    // the engine default
  localparam int PAIR_B     = 1;    // the engine default
  localparam int RATE_LIMIT = 48;   // see the engine instances

  localparam int SKEW_ENGINE_SHIFT    = 3;  // SKEW_SHIFT of dut_skew, nonzero so the lean rounds
  localparam longint SIGNAL_THRESHOLD = longint'(THRESHOLD);  // THRESHOLD in the 64-bit signal math
  localparam int ORDER_LATENCY_CYCLES = 4;  // cycles from a picked strobe to its order

  // Cycles from a strobe whose order goes out to the first strobe whose order of the same asset
  // the cooldown lets through
  localparam int COOLDOWN_CYCLES = RATE_LIMIT + ORDER_LATENCY_CYCLES;

  // Engine index. dut_skew runs the EMA strategy, each other engine's index is its STRATEGY_SEL.
  localparam int ENGINE_EMA   = 0;  // EMA mean reversion, the built chip
  localparam int ENGINE_PAIRS = 1;  // pairs spread
  localparam int ENGINE_SKEW  = 2;  // EMA mean reversion with SKEW_ENGINE_SHIFT
  localparam int NUM_ENGINES  = 3;

  // Stimulus
  localparam int MIN_GAP_CYCLES   = 4;                  // least strobe spacing the engine allows
  localparam int BOOK_GAP_CYCLES  = 10;                 // the book's fastest strobe spacing
  localparam int MAX_GAP_CYCLES   = 40;                 // longest random strobe spacing
  localparam int BOOK_BUSY_CYCLES = 8;                  // book_busy cycles of an update in the book
  localparam int MAX_DRIFT        = 3 * THRESHOLD / 2;  // largest distance of quotes from the level
  localparam int MAX_JUMP         = 6 * THRESHOLD;      // largest normal jump of a level
  localparam int MAX_HALF_SPREAD  = 20;                 // largest distance of a quote from its center
  localparam int MAX_QTY          = 5 * LOT_SIZE;       // largest normal top quantity
  localparam int MAX_POSITION     = 3 * THRESHOLD;      // largest normal net position
  localparam int MIN_CASH         = 2;                  // least cash size, above CASH_ONE
  localparam int MAX_CASH         = 100_000_000;        // largest cash, in 1/10000 of a dollar
  localparam int WIDE_CASH_SHIFT  = 32;                 // CASH_WIDE moves the cash above the low half
  localparam int RESET_CYCLES     = 8;                  // cycles of each reset

  // Sizes that need the upper bits of the datapath
  localparam int unsigned      WIDE_SIGNED    = 32'h0000_8000;  // least size past 16 bits signed
  localparam int unsigned      WIDE_UNSIGNED  = 32'h0001_0000;  // least size past 16 bits
  localparam int unsigned      POSITION_LIMIT = 32'h8000_0000;  // size of the most negative position
  localparam logic [QTY_W-1:0] MAX_WIDE_QTY   = '1;             // largest top quantity

  // Signal sizes against the price range. Every price is below PRICE_SPAN.
  localparam longint PRICE_SPAN      = longint'(1) << PRICE_W;
  localparam longint HALF_PRICE_SPAN = longint'(1) << (PRICE_W - 1);

  // Price levels
  localparam int unsigned LEVEL_MIN      = 10_000;         // lowest
  localparam int unsigned LEVEL_MAX      = 32'hFFF0_0000;  // highest, with room for a top-up signal
  localparam int unsigned LOW_START_MAX  = 2_000_000;      // highest start of a low-priced asset
  localparam int unsigned HIGH_START_MIN = 32'hC000_0000;  // lowest start of a high-priced asset

  // Top-up
  localparam int     TOPUP_ASSET       = 2;                     // not a leg, only the EMA engines trade it
  localparam longint STRONG_SIGNAL     = 3 * THRESHOLD;         // a top-up signal well past THRESHOLD
  localparam int     TOPUP_QTY         = 2 * LOT_SIZE;          // top quantity of a top-up strobe
  localparam int     TOPUP_SMALL_QTY   = LOT_SIZE / 2;          // a top quantity below LOT_SIZE
  localparam int     TOPUP_POSITION    = LOT_SIZE / 4;          // size of a top-up position that is not flat
  localparam longint TOPUP_CASH        = INITIAL_CASH;          // cash of a top-up buy that needs some
  localparam int     TOPUP_BUSY_CYCLES = BOOK_BUSY_CYCLES / 2;  // book_busy cycles before a top-up strobe
  localparam int     MAX_TOPUP_TRIES   = 200;                   // strobes that may pull the pairs average in
  localparam longint TOPUP_LEVEL       = 1_000_000;             // a leg level inside the price range

  // Scoreboard, coverage and run length
  localparam int NUM_SIGNS             = 3;         // -1, 0 and 1, an index is the sign plus 1
  localparam int RING                  = 8;         // slots of a prediction ring
  localparam int DRAIN_CYCLES          = 2 * RING;  // idle cycles at the end, a late order shows
  localparam int MAX_PRINTED_FAILS     = 30;        // failure lines printed, the rest counted
  localparam int WATCHDOG_SPARE_CYCLES = 200_000;   // watchdog cycles beyond the random updates
  localparam int NUM_COVERGROUPS       = 4;         // covergroups in the coverage total

  // The stimulus weights of one seed. The classes below take them as plain members, as xsim
  // ignores a dist weight when its variable is in another constraint.
  class knob_draw;
    rand int unsigned min_gap_weight;     // strobes at the minimum gap, against 50 for short gaps
    rand int unsigned long_gap_weight;    // strobes after a long gap
    rand int unsigned several_percent;    // updates that strobe more assets
    rand int unsigned new_state_percent;  // updates with a new portfolio state
    rand int unsigned mid_reset_weight;   // updates with a reset, out of 300
    rand int unsigned jump_weight;        // quotes whose level jumps past THRESHOLD
    rand int unsigned bid_empty_weight;   // books with an empty bid side
    rand int unsigned ask_empty_weight;   // books with an empty ask side
    rand int unsigned crossed_weight;     // crossed books

    // inside is not picked evenly by the Verilator solver, so dist gives each value one weight.
    // Each knob has its own constraint, as xsim drops a dist weight otherwise.
    constraint c_min_gap_weight    { min_gap_weight    dist { [10:40] :/ 1 }; }
    constraint c_long_gap_weight   { long_gap_weight   dist { [10:40] :/ 1 }; }
    constraint c_several_percent   { several_percent   dist { [5:30] :/ 1 }; }
    constraint c_new_state_percent { new_state_percent dist { [10:50] :/ 1 }; }
    constraint c_mid_reset_weight  { mid_reset_weight  dist { [1:4] :/ 1 }; }
    constraint c_jump_weight       { jump_weight       dist { [2:15] :/ 1 }; }
    constraint c_bid_empty_weight  { bid_empty_weight  dist { [1:6] :/ 1 }; }
    constraint c_ask_empty_weight  { ask_empty_weight  dist { [1:6] :/ 1 }; }
    constraint c_crossed_weight    { crossed_weight    dist { [1:8] :/ 1 }; }
  endclass

  // The random values of one update. xsim ignores a dist weight when its variable is in any other
  // constraint, so each value has its own. Plain random bits come from $urandom instead, which
  // costs no call to Verilator's external solver.
  class update_draw;
    rand int unsigned asset;        // a strobed asset
    rand bit          several;      // more assets strobed in the same cycle
    rand int unsigned gap;          // cycles from the previous strobe
    rand busy_e       busy;
    rand int unsigned busy_before;  // busy cycles before the strobe
    rand int unsigned busy_after;   // busy cycles after a strobe the window covers
    rand bit          new_state;    // a new portfolio state during the gap
    rand bit          mid_reset;    // a reset of every engine after the strobe
    rand int unsigned reset_delay;  // cycles from the strobe to the reset

    // Weights of this seed, from knob_draw
    int unsigned min_gap_weight;
    int unsigned long_gap_weight;
    int unsigned several_percent;
    int unsigned new_state_percent;
    int unsigned mid_reset_weight;

    constraint c_asset     { asset     dist { [0:NUM_ASSETS-1] :/ 100 }; }
    constraint c_several   { several   dist { 1 := several_percent,
                                              0 := 100 - several_percent }; }
    constraint c_gap       { gap       dist { MIN_GAP_CYCLES := min_gap_weight,
                                              [MIN_GAP_CYCLES+1:BOOK_GAP_CYCLES] :/ 50,
                                              [BOOK_GAP_CYCLES+1:MAX_GAP_CYCLES]
                                                :/ long_gap_weight }; }
    constraint c_busy      { busy      dist { BUSY_NONE := 55, BUSY_ENDED := 20,
                                              BUSY_BLOCKED := 13, BUSY_OTHER := 12 }; }
    constraint c_new_state { new_state dist { 1 := new_state_percent,
                                              0 := 100 - new_state_percent }; }
    constraint c_mid_reset { mid_reset dist { 1 := mid_reset_weight,
                                              0 := 300 - mid_reset_weight }; }

    // Busy windows. One that covers a strobe ends before the next strobe.
    constraint c_busy_before { busy_before inside {[1:BOOK_BUSY_CYCLES]}; }
    constraint c_busy_after  { busy_after  inside {[0:MIN_GAP_CYCLES-2]}; }

    // A reset comes while the strobe's order may be in flight, or just after it is out
    constraint c_reset_delay { reset_delay inside {[1:ORDER_LATENCY_CYCLES+1]}; }
  endclass

  // The next top of book of one strobed asset
  class quote_draw;
    rand int unsigned      jump;       // move of the asset's level, 0 for none
    rand int unsigned      drift;      // distance of the quotes' center from the level
    rand int unsigned      bid_below;  // distance of the bid below the center
    rand int unsigned      ask_above;  // distance of the ask above the center
    rand logic [QTY_W-1:0] bid_qty;
    rand logic [QTY_W-1:0] ask_qty;
    rand shape_e           shape;

    // Weights of this seed, from knob_draw
    int unsigned jump_weight;
    int unsigned bid_empty_weight;
    int unsigned ask_empty_weight;
    int unsigned crossed_weight;

    // The level jumps past THRESHOLD now and then. A rare wide jump most often sends it to an
    // end of the price range.
    constraint c_jump { jump dist { 0 := 94, [THRESHOLD+1:MAX_JUMP] :/ jump_weight,
                                    [WIDE_SIGNED:LEVEL_MAX] :/ 1 }; }

    // The quotes' distances from the level and from their center, and the book's shape
    constraint c_drift     { drift     inside {[0:MAX_DRIFT]}; }
    constraint c_bid_below { bid_below inside {[0:MAX_HALF_SPREAD]}; }
    constraint c_ask_above { ask_above inside {[0:MAX_HALF_SPREAD]}; }
    constraint c_shape     { shape     dist { SHAPE_TWO_SIDED := 90,
                                              SHAPE_BID_EMPTY := bid_empty_weight,
                                              SHAPE_ASK_EMPTY := ask_empty_weight,
                                              SHAPE_CROSSED := crossed_weight }; }

    // No quantity, less than LOT_SIZE, LOT_SIZE, or more. A rare one is past 16 bits, with a low
    // half below LOT_SIZE or not.
    constraint c_bid_qty { bid_qty dist { 0 := 8, [1:LOT_SIZE-1] :/ 40, LOT_SIZE := 4,
                                          [LOT_SIZE+1:MAX_QTY] :/ 48,
                                          [WIDE_UNSIGNED:WIDE_UNSIGNED+LOT_SIZE-1] :/ 2,
                                          [WIDE_UNSIGNED+LOT_SIZE:MAX_WIDE_QTY] :/ 2 }; }
    constraint c_ask_qty { ask_qty dist { 0 := 8, [1:LOT_SIZE-1] :/ 40, LOT_SIZE := 4,
                                          [LOT_SIZE+1:MAX_QTY] :/ 48,
                                          [WIDE_UNSIGNED:WIDE_UNSIGNED+LOT_SIZE-1] :/ 2,
                                          [WIDE_UNSIGNED+LOT_SIZE:MAX_WIDE_QTY] :/ 2 }; }
  endclass

  // A new portfolio state, as after a fill. A net position is flat, small enough only to lean
  // the EMA signal, or big enough to decide it alone. A rare one is past 16 bits signed, up to
  // the most negative position.
  class state_draw;
    rand int unsigned asset;          // the asset whose net position changes
    rand int unsigned position_size;  // size of its net position
    rand cash_e       cash;
    rand int unsigned cash_size;

    constraint c_asset     { asset         dist { [0:NUM_ASSETS-1] :/ 100 }; }
    constraint c_position  { position_size dist { 0 := 40, [1:THRESHOLD-1] :/ 45,
                                                  [THRESHOLD:MAX_POSITION] :/ 15,
                                                  [WIDE_SIGNED:POSITION_LIMIT-1] :/ 4,
                                                  POSITION_LIMIT := 1 }; }
    constraint c_cash      { cash          dist { CASH_NEGATIVE := 12, CASH_ZERO := 10,
                                                  CASH_ONE := 5, CASH_POSITIVE := 63,
                                                  CASH_WIDE := 10 }; }
    constraint c_cash_size { cash_size     inside {[MIN_CASH:MAX_CASH]}; }
  endclass

  // The starting level of an asset. A high one makes the bid and ask sum carry past PRICE_W bits.
  class level_draw;
    rand int unsigned level;

    constraint c_level { level dist { [LEVEL_MIN:LOW_START_MAX] :/ 80,
                                      [HIGH_START_MIN:LEVEL_MAX] :/ 20 }; }
  endclass

  // Clock and reset
  logic core_clk;
  logic core_rst_n;

  initial core_clk = 1'b0;
  always #(CORE_PERIOD_NS/2.0) core_clk = ~core_clk;

  // Inputs of every engine
  logic [PRICE_W-1:0]     tob_bid_price [NUM_ASSETS];
  logic [QTY_W-1:0]       tob_bid_qty   [NUM_ASSETS];
  logic [PRICE_W-1:0]     tob_ask_price [NUM_ASSETS];
  logic [QTY_W-1:0]       tob_ask_qty   [NUM_ASSETS];
  logic [TIMESTAMP_W-1:0] tob_timestamp [NUM_ASSETS];
  logic [NUM_ASSETS-1:0]  tob_updated;
  logic [NUM_ASSETS-1:0]  book_busy;
  portfolio_state_t       portfolio;

  // Outputs of dut_ema
  logic [TRADE_W-1:0]      ema_tdata;
  logic                    ema_tuser;
  logic                    ema_tvalid;
  logic [DEPTH_ADDR_W-1:0] ema_rd_addr;  // tied off by the engine
  logic                    ema_rd_en;

  // Outputs of dut_pairs
  logic [TRADE_W-1:0]      pairs_tdata;
  logic                    pairs_tuser;
  logic                    pairs_tvalid;
  logic [DEPTH_ADDR_W-1:0] pairs_rd_addr;  // tied off by the engine
  logic                    pairs_rd_en;

  // Outputs of dut_skew
  logic [TRADE_W-1:0]      skew_tdata;
  logic                    skew_tuser;
  logic                    skew_tvalid;
  logic [DEPTH_ADDR_W-1:0] skew_rd_addr;  // tied off by the engine
  logic                    skew_rd_en;

  // EMA mean reversion, the strategy of the built chip
  alpha_engine_core #(
    .EMA_SHIFT    (EMA_SHIFT),
    .THRESHOLD    (THRESHOLD),
    .STRATEGY_SEL (ENGINE_EMA),
    .PAIR_A       (PAIR_A),
    .PAIR_B       (PAIR_B),
    .LOT_SIZE     (LOT_SIZE),
    .SKEW_SHIFT   (SKEW_SHIFT),
    .RATE_LIMIT   (RATE_LIMIT)  // short, as the chip's would leave a run almost without orders
  ) dut_ema (
    .core_clk            (core_clk),
    .core_rst_n          (core_rst_n),
    .tob_bid_price       (tob_bid_price),
    .tob_bid_qty         (tob_bid_qty),
    .tob_ask_price       (tob_ask_price),
    .tob_ask_qty         (tob_ask_qty),
    .tob_timestamp       (tob_timestamp),
    .tob_updated         (tob_updated),
    .book_busy           (book_busy),
    .depth_rd_addr       (ema_rd_addr),
    .depth_rd_en         (ema_rd_en),
    .depth_rd_data       ('0),
    .portfolio_state     (portfolio),
    .m_axis_order_tdata  (ema_tdata),
    .m_axis_order_tuser  (ema_tuser),
    .m_axis_order_tvalid (ema_tvalid)
  );

  // Pairs spread, on the same inputs
  alpha_engine_core #(
    .EMA_SHIFT    (EMA_SHIFT),
    .THRESHOLD    (THRESHOLD),
    .STRATEGY_SEL (ENGINE_PAIRS),
    .PAIR_A       (PAIR_A),
    .PAIR_B       (PAIR_B),
    .LOT_SIZE     (LOT_SIZE),
    .SKEW_SHIFT   (SKEW_SHIFT),
    .RATE_LIMIT   (RATE_LIMIT)  // short, as the chip's would leave a run almost without orders
  ) dut_pairs (
    .core_clk            (core_clk),
    .core_rst_n          (core_rst_n),
    .tob_bid_price       (tob_bid_price),
    .tob_bid_qty         (tob_bid_qty),
    .tob_ask_price       (tob_ask_price),
    .tob_ask_qty         (tob_ask_qty),
    .tob_timestamp       (tob_timestamp),
    .tob_updated         (tob_updated),
    .book_busy           (book_busy),
    .depth_rd_addr       (pairs_rd_addr),
    .depth_rd_en         (pairs_rd_en),
    .depth_rd_data       ('0),
    .portfolio_state     (portfolio),
    .m_axis_order_tdata  (pairs_tdata),
    .m_axis_order_tuser  (pairs_tuser),
    .m_axis_order_tvalid (pairs_tvalid)
  );

  // EMA mean reversion with a nonzero SKEW_SHIFT, on the same inputs
  alpha_engine_core #(
    .EMA_SHIFT    (EMA_SHIFT),
    .THRESHOLD    (THRESHOLD),
    .STRATEGY_SEL (ENGINE_EMA),
    .PAIR_A       (PAIR_A),
    .PAIR_B       (PAIR_B),
    .LOT_SIZE     (LOT_SIZE),
    .SKEW_SHIFT   (SKEW_ENGINE_SHIFT),
    .RATE_LIMIT   (RATE_LIMIT)  // short, as the chip's would leave a run almost without orders
  ) dut_skew (
    .core_clk            (core_clk),
    .core_rst_n          (core_rst_n),
    .tob_bid_price       (tob_bid_price),
    .tob_bid_qty         (tob_bid_qty),
    .tob_ask_price       (tob_ask_price),
    .tob_ask_qty         (tob_ask_qty),
    .tob_timestamp       (tob_timestamp),
    .tob_updated         (tob_updated),
    .book_busy           (book_busy),
    .depth_rd_addr       (skew_rd_addr),
    .depth_rd_en         (skew_rd_en),
    .depth_rd_data       ('0),
    .portfolio_state     (portfolio),
    .m_axis_order_tdata  (skew_tdata),
    .m_axis_order_tuser  (skew_tuser),
    .m_axis_order_tvalid (skew_tvalid)
  );

  // Scoreboard
  int cycle             = 0;   // core cycles since reset, counted at each negedge
  int last_strobe_cycle = 0;   // cycle of the latest strobe, 0 before the first
  int last_picked       = -1;  // asset picked at the latest strobe, -1 for none

  // Predicted orders, a ring per engine indexed by the cycle the order is due
  bit     prediction_valid [NUM_ENGINES][RING] = '{default: 1'b0};
  logic   prediction_dir   [NUM_ENGINES][RING] = '{default: 1'b0};
  trade_t prediction_order [NUM_ENGINES][RING] = '{default: '0};

  logic last_tvalid [NUM_ENGINES] = '{default: 1'b0};  // tvalid of the previous cycle

  int unsigned fails_printed = 0;  // failure lines printed
  int unsigned fails_hidden  = 0;  // failures counted but not printed

  // Reference model. Every engine updates both strategies' state on every pick, so one copy
  // serves them all. Each engine has its own cooldowns.
  longint model_ema_avg       [NUM_ASSETS] = '{default: 0};     // EMA average per asset
  bit     model_ema_primed    [NUM_ASSETS] = '{default: 1'b0};  // the asset had its first pick
  longint model_mid           [NUM_ASSETS] = '{default: 0};     // last mid per asset
  longint model_spread_avg                 = 0;                 // pairs average
  bit     model_spread_primed              = 1'b0;              // a leg had its first pick

  // Strobe cycle of each engine's last order per asset, -1 for none
  int model_order_cycle [NUM_ENGINES][NUM_ASSETS] = '{default: -1};

  // Stimulus state
  longint level [NUM_ASSETS];  // price level each asset's quotes drift around

  // Top of book and portfolio state that run_cycle sends out
  logic [PRICE_W-1:0]     next_bid_price [NUM_ASSETS];
  logic [QTY_W-1:0]       next_bid_qty   [NUM_ASSETS];
  logic [PRICE_W-1:0]     next_ask_price [NUM_ASSETS];
  logic [QTY_W-1:0]       next_ask_qty   [NUM_ASSETS];
  logic [TIMESTAMP_W-1:0] next_timestamp [NUM_ASSETS];
  portfolio_state_t       next_portfolio;

  // book_busy windows, one asset at a time as in the chip. A window starts after the one before
  // it ends, so the latest two cover every busy cycle.
  int busy_asset      = 0;   // asset of the latest window
  int busy_first      = 0;   // its first cycle
  int busy_last       = -1;  // its last cycle
  int busy_asset_prev = 0;   // asset of the window before it
  int busy_first_prev = 0;
  int busy_last_prev  = -1;

  logic [NUM_ASSETS-1:0] busy_prev_cycle = '0;  // book_busy of the previous cycle

  // Bins hit so far, so the top-up can find the empty ones
  bit hit_strobe_busy       [2][BUSY_OTHER+1]                    = '{default: 1'b0};
  bit hit_gap               [GAP_LONG+1]                         = '{default: 1'b0};
  bit hit_priming           [NUM_ASSETS]                         = '{default: 1'b0};
  bit hit_shape_priming     [SHAPE_CROSSED+1]                    = '{default: 1'b0};
  bit hit_shape_leg         [SHAPE_CROSSED+1]                    = '{default: 1'b0};
  bit hit_carry                                                  = 1'b0;
  bit hit_wide_move                                              = 1'b0;
  bit hit_reprime                                                = 1'b0;
  bit hit_decision_position [DECISION_NONE+1][NUM_SIGNS]         = '{default: 1'b0};
  bit hit_outcome           [DECISION_NONE+1][OUTCOME_SEVERAL+1] = '{default: 1'b0};
  bit hit_cap               [2]                                  = '{default: 1'b0};
  bit hit_cash              [NUM_SIGNS]                          = '{default: 1'b0};
  bit hit_threshold         [AWAY_FROM_THRESHOLD+1]              = '{default: 1'b0};
  bit hit_engine_order      [NUM_ENGINES]                        = '{default: 1'b0};
  bit hit_signal_size       [NUM_ENGINES][SIGNAL_FULL_SELL+1]    = '{default: 1'b0};
  bit hit_wide_position     [NUM_SIGNS]                          = '{default: 1'b0};
  bit hit_wide_qty                                               = 1'b0;
  bit hit_reset             [2]                                  = '{default: 1'b0};
  bit hit_min_same_asset                                         = 1'b0;
  bit hit_min_legs                                               = 1'b0;
  bit hit_cooldown          [COOLDOWN_OTHER+1]                   = '{default: 1'b0};
  bit hit_trigger           [2][OUTCOME_SEVERAL+1]               = '{default: 1'b0};
  bit hit_skew_round        [AWAY_FROM_THRESHOLD+1]              = '{default: 1'b0};

  // Tallies for the summary
  int unsigned n_strobe_cycles    = 0;
  int unsigned n_several          = 0;  // cycles with more than one strobe
  int unsigned n_no_pick          = 0;  // strobe cycles in which the engine picks nothing
  int unsigned n_resets           = 0;  // mid-run resets
  int unsigned n_in_flight_resets = 0;  // mid-run resets that dropped an order in flight

  // Tallies per busy pattern and per engine
  int unsigned n_busy      [BUSY_OTHER+1]                   = '{default: 0};
  int unsigned n_decision  [NUM_ENGINES][DECISION_NONE+1]   = '{default: 0};
  int unsigned n_outcome   [NUM_ENGINES][OUTCOME_SEVERAL+1] = '{default: 0};
  int unsigned n_seen      [NUM_ENGINES]                    = '{default: 0};  // orders sent
  int unsigned n_predicted [NUM_ENGINES]                    = '{default: 0};  // orders predicted
  int unsigned n_compared  [NUM_ENGINES]                    = '{default: 0};  // orders compared
  int unsigned n_depth_bad [NUM_ENGINES]                    = '{default: 0};  // cycles reading depth

  // The random objects, created after the seed is set
  knob_draw   knobs;
  update_draw update_values;
  quote_draw  quote_values;
  state_draw  state_values;
  level_draw  level_values;

  // Coverage of every strobe cycle
  covergroup cg_strobe with function sample(int strobed, busy_e busy, bit has_gap,
                                            gap_e gap_kind, bit priming, int picked,
                                            bit min_same_asset, bit min_legs);
    option.per_instance = 1;

    // Assets strobed in the cycle
    cp_strobed : coverpoint strobed { bins one     = {1};
                                      bins several = {[2:NUM_ASSETS]}; }

    // book_busy in the cycle
    cp_busy    : coverpoint busy    { bins idle    = {BUSY_NONE};
                                      bins ended   = {BUSY_ENDED};
                                      bins blocked = {BUSY_BLOCKED};
                                      bins other   = {BUSY_OTHER}; }

    x_strobed_busy : cross cp_strobed, cp_busy;

    // Cycles since the previous strobe
    cp_gap     : coverpoint gap_kind iff (has_gap)
                                    { bins minimum   = {GAP_MIN};
                                      bins short_gap = {GAP_SHORT};
                                      bins long_gap  = {GAP_LONG}; }

    // The first pick of each asset, which primes its EMA average
    cp_priming : coverpoint picked iff (priming)
                                    { bins asset[] = {[0:NUM_ASSETS-1]}; }

    // A pick MIN_GAP_CYCLES after a pick of the same asset, or of a leg after a leg. It reads
    // state the pick before has only just written back.
    cp_min_same_asset : coverpoint min_same_asset { bins same_asset = {1'b1}; }
    cp_min_legs       : coverpoint min_legs       { bins legs       = {1'b1}; }
  endgroup

  // Coverage of every pick
  covergroup cg_pick with function sample(shape_e shape, bit priming, bit is_leg, bit carry,
                                          bit wide_move, bit reprime_open);
    option.per_instance = 1;

    // The top of book of the picked asset
    cp_shape        : coverpoint shape        { bins two_sided = {SHAPE_TWO_SIDED};
                                                bins bid_empty = {SHAPE_BID_EMPTY};
                                                bins ask_empty = {SHAPE_ASK_EMPTY};
                                                bins crossed   = {SHAPE_CROSSED}; }

    // The first pick of an asset, whose mid primes its EMA average
    cp_priming_pick : coverpoint priming      { bins priming = {1'b1}; }

    // A pick of PAIR_A or PAIR_B, whose mid moves the spread
    cp_leg          : coverpoint is_leg       { bins leg = {1'b1}; }

    x_shape_priming : cross cp_shape, cp_priming_pick;
    x_shape_leg     : cross cp_shape, cp_leg;

    // The bid and ask sum carries out of PRICE_W bits
    cp_carry        : coverpoint carry        { bins carry = {1'b1}; }

    // A primed pick whose mid is past 16 bits signed from the EMA average
    cp_wide_move    : coverpoint wide_move    { bins wide = {1'b1}; }

    // The first leg pick after a mid-run reset, with the order side of PAIR_A open
    cp_reprime      : coverpoint reprime_open { bins open = {1'b1}; }
  endgroup

  // Coverage of every decision the model predicts, every engine
  covergroup cg_decision with function sample(int engine, decision_e decision,
                                              int position_sign, outcome_e outcome,
                                              bit capped_by_book, bit cash_decides,
                                              int cash_sign, threshold_e threshold,
                                              signal_size_e signal_size, int wide_position_sign,
                                              bit wide_qty, cooldown_e cooldown,
                                              bit trigger_leg_b, bit lean_rounds_down);
    option.per_instance = 1;

    cp_decision  : coverpoint decision       { bins buy  = {DECISION_BUY};
                                               bins sell = {DECISION_SELL};
                                               bins none = {DECISION_NONE}; }

    // Sign of the net position of the order's asset
    cp_position  : coverpoint position_sign  { bins short_position = {-1};
                                               bins flat           = {0};
                                               bins long_position  = {1}; }

    x_decision_position : cross cp_decision, cp_position;

    // What became of a signal. A drop bin means that condition alone stopped the order.
    cp_outcome   : coverpoint outcome iff (decision != DECISION_NONE)
                                             { bins issued   = {OUTCOME_ISSUED};
                                               bins cooldown = {OUTCOME_COOLDOWN};
                                               bins no_qty   = {OUTCOME_NO_QTY};
                                               bins no_cash  = {OUTCOME_NO_CASH}; }

    x_decision_outcome : cross cp_decision, cp_outcome {
      ignore_bins no_signal = binsof(cp_decision.none);

      // A sell needs no cash
      ignore_bins sell_cash = binsof(cp_decision.sell) && binsof(cp_outcome.no_cash);
    }

    // An order's quantity, capped by the side's quantity or by LOT_SIZE
    cp_cap       : coverpoint capped_by_book iff (outcome == OUTCOME_ISSUED)
                                             { bins by_book = {1'b1};
                                               bins by_lot  = {1'b0}; }

    // The cash of a buy that only the cash decides
    cp_cash      : coverpoint cash_sign iff (cash_decides)
                                             { bins negative = {-1};
                                               bins zero     = {0};
                                               bins positive = {1}; }

    // A signal at THRESHOLD or one past it, while an order on its side could go out
    cp_threshold : coverpoint threshold      { bins at_buy    = {AT_BUY_THRESHOLD};
                                               bins past_buy  = {PAST_BUY_THRESHOLD};
                                               bins at_sell   = {AT_SELL_THRESHOLD};
                                               bins past_sell = {PAST_SELL_THRESHOLD}; }

    // Orders of each engine
    cp_engine    : coverpoint engine iff (outcome == OUTCOME_ISSUED)
                                             { bins ema   = {ENGINE_EMA};
                                               bins pairs = {ENGINE_PAIRS};
                                               bins skew  = {ENGINE_SKEW}; }

    // Orders whose signal is half the price range or more from 0, each engine on its own
    cp_ema_signal    : coverpoint signal_size
                         iff (engine == ENGINE_EMA && outcome == OUTCOME_ISSUED)
                         { bins half_buy  = {SIGNAL_HALF_BUY};
                           bins full_buy  = {SIGNAL_FULL_BUY};
                           bins half_sell = {SIGNAL_HALF_SELL};
                           bins full_sell = {SIGNAL_FULL_SELL}; }
    cp_pairs_signal  : coverpoint signal_size
                         iff (engine == ENGINE_PAIRS && outcome == OUTCOME_ISSUED)
                         { bins half_buy  = {SIGNAL_HALF_BUY};
                           bins full_buy  = {SIGNAL_FULL_BUY};
                           bins half_sell = {SIGNAL_HALF_SELL};
                           bins full_sell = {SIGNAL_FULL_SELL}; }

    // dut_ema orders from a net position past 16 bits signed
    cp_wide_position : coverpoint wide_position_sign
                         iff (engine == ENGINE_EMA && outcome == OUTCOME_ISSUED)
                         { bins short_position = {-1};
                           bins long_position  = {1}; }

    // Orders from a side quantity past 16 bits whose low half is below LOT_SIZE
    cp_wide_qty      : coverpoint wide_qty iff (outcome == OUTCOME_ISSUED)
                         { bins wide = {1'b1}; }

    // A decision only the cooldown can stop, at each distance from the engine's last order of
    // the asset where an off-by-one cycle shows
    cp_cooldown      : coverpoint cooldown
                         { bins min_gap      = {COOLDOWN_MIN_GAP};
                           bins last_blocked = {COOLDOWN_LAST_BLOCKED};
                           bins first_open   = {COOLDOWN_FIRST_OPEN}; }

    // The leg whose pick made a dut_pairs signal. A PAIR_B pick trades the other leg.
    cp_trigger       : coverpoint trigger_leg_b
                         iff (engine == ENGINE_PAIRS && decision != DECISION_NONE)
                         { bins leg_a = {1'b0};
                           bins leg_b = {1'b1}; }

    // An order from each leg's pick, and one that the cooldown of PAIR_A alone stops
    x_trigger_outcome : cross cp_trigger, cp_outcome {
      ignore_bins no_qty  = binsof(cp_outcome.no_qty);
      ignore_bins no_cash = binsof(cp_outcome.no_cash);
    }

    // A dut_skew signal at THRESHOLD or one past it, from a short position whose lean rounds down
    cp_skew_round    : coverpoint threshold iff (engine == ENGINE_SKEW && lean_rounds_down)
                         { bins at_buy    = {AT_BUY_THRESHOLD};
                           bins past_buy  = {PAST_BUY_THRESHOLD};
                           bins at_sell   = {AT_SELL_THRESHOLD};
                           bins past_sell = {PAST_SELL_THRESHOLD}; }
  endgroup

  // Coverage of every mid-run reset
  covergroup cg_reset with function sample(bit dropped);
    option.per_instance = 1;

    // A predicted order was in flight, so the reset drops it
    cp_dropped : coverpoint dropped { bins in_flight = {1'b1};
                                      bins idle      = {1'b0}; }
  endgroup

  cg_strobe   cov_strobe   = new();
  cg_pick     cov_pick     = new();
  cg_decision cov_decision = new();
  cg_reset    cov_reset    = new();

  // x divided by 2 to the power shift, rounded down also when x is negative
  function automatic longint floor_shift(input longint x, input int shift);
    longint divisor;
    divisor = longint'(1) << shift;
    if (x >= 0) begin
      return x / divisor;
    end
    return -((-x + divisor - 1) / divisor);
  endfunction

  // -1, 0 or 1
  function automatic int sign_of(input longint x);
    return (x > 0) ? 1 : (x < 0) ? -1 : 0;
  endfunction

  // Distance of x from 0
  function automatic longint magnitude(input longint x);
    return (x < 0) ? -x : x;
  endfunction

  function automatic string engine_name(input int engine);
    case (engine)
      ENGINE_EMA:   return "dut_ema";
      ENGINE_PAIRS: return "dut_pairs";
      ENGINE_SKEW:  return "dut_skew";
      default:      return "?";
    endcase
  endfunction

  // PAIR_A or PAIR_B
  function automatic bit is_pair_leg(input int asset);
    return (asset == PAIR_A) || (asset == PAIR_B);
  endfunction

  // An order as text
  function automatic string describe(input trade_t order, input logic dir);
    return $sformatf("{%s %0d at %0d, ticker \"%s\", timestamp %0d}",
                     (dir === DIR_BUY) ? "buy" : (dir === DIR_SELL) ? "sell" : "?",
                     order.quantity, order.price, order.ticker, order.timestamp);
  endfunction

  // Where a signal sits against THRESHOLD. It counts only while an order on its side could go out.
  function automatic threshold_e threshold_bin(input longint signal, input bit buy_open,
                                               input bit sell_open);
    if (signal == -SIGNAL_THRESHOLD && buy_open) begin
      return AT_BUY_THRESHOLD;
    end
    if (signal == -SIGNAL_THRESHOLD - 1 && buy_open) begin
      return PAST_BUY_THRESHOLD;
    end
    if (signal == SIGNAL_THRESHOLD && sell_open) begin
      return AT_SELL_THRESHOLD;
    end
    if (signal == SIGNAL_THRESHOLD + 1 && sell_open) begin
      return PAST_SELL_THRESHOLD;
    end
    return AWAY_FROM_THRESHOLD;
  endfunction

  // The size class of a signal
  function automatic signal_size_e signal_size_of(input longint signal);
    longint size;
    size = magnitude(signal);
    if (size >= PRICE_SPAN) begin
      return (signal < 0) ? SIGNAL_FULL_BUY : SIGNAL_FULL_SELL;
    end
    if (size >= HALF_PRICE_SPAN) begin
      return (signal < 0) ? SIGNAL_HALF_BUY : SIGNAL_HALF_SELL;
    end
    return SIGNAL_NARROW;
  endfunction

  // The shape of an asset's top of book. An empty side shows price and quantity 0.
  function automatic shape_e shape_of(input int asset);
    bit bid_empty;
    bit ask_empty;
    bid_empty = (tob_bid_price[asset] == '0) && (tob_bid_qty[asset] == '0);
    ask_empty = (tob_ask_price[asset] == '0) && (tob_ask_qty[asset] == '0);
    if (bid_empty) begin
      return SHAPE_BID_EMPTY;
    end
    if (ask_empty) begin
      return SHAPE_ASK_EMPTY;
    end
    if (tob_ask_price[asset] < tob_bid_price[asset]) begin
      return SHAPE_CROSSED;
    end
    return SHAPE_TWO_SIDED;
  endfunction

  // First strobe cycle at which an engine's cooldown of an asset is over
  function automatic int cooldown_end(input int engine, input int asset);
    if (model_order_cycle[engine][asset] < 0) begin
      return 0;
    end
    return model_order_cycle[engine][asset] + COOLDOWN_CYCLES;
  endfunction

  // gap, or the cycles until the end of every engine's cooldown of the asset if that is longer
  function automatic int past_cooldown(input int asset, input int gap);
    int wait_cycles;
    int engine_wait;
    wait_cycles = gap;
    for (int unsigned engine = 0; engine < NUM_ENGINES; engine++) begin
      engine_wait = cooldown_end(int'(engine), asset) - cycle;
      if (engine_wait > wait_cycles) begin
        wait_cycles = engine_wait;
      end
    end
    return wait_cycles;
  endfunction

  // The cooldown class of a decision since_order cycles after the engine's last order of its asset
  function automatic cooldown_e cooldown_bin(input int since_order);
    case (since_order)
      MIN_GAP_CYCLES:      return COOLDOWN_MIN_GAP;
      COOLDOWN_CYCLES - 1: return COOLDOWN_LAST_BLOCKED;
      COOLDOWN_CYCLES:     return COOLDOWN_FIRST_OPEN;
      default:             return COOLDOWN_OTHER;
    endcase
  endfunction

  // Cycles from an order to a decision of a cooldown class
  function automatic int cooldown_gap(input cooldown_e cooldown);
    case (cooldown)
      COOLDOWN_MIN_GAP:      return MIN_GAP_CYCLES;
      COOLDOWN_LAST_BLOCKED: return COOLDOWN_CYCLES - 1;
      COOLDOWN_FIRST_OPEN:   return COOLDOWN_CYCLES;
      default:               return COOLDOWN_CYCLES;
    endcase
  endfunction

  // Count one failed check. The first MAX_PRINTED_FAILS are printed. A function, since xsim can
  // hang when a function call is passed straight to a task inside a loop.
  function automatic void fail(input string msg);
    errors++;
    if (fails_printed < MAX_PRINTED_FAILS) begin
      fails_printed++;
      $display("  [FAIL] cycle %0d: %s", cycle, msg);
    end else begin
      fails_hidden++;
    end
  endfunction

  // One engine's decision on a pick. Queues the order it issues and samples the coverage.
  // signal is the strategy's signal and order_asset the asset it trades.
  task automatic predict(input int engine, input int picked, input int order_asset,
                         input longint signal);
    decision_e        decision;
    outcome_e         outcome;
    threshold_e       threshold;
    signal_size_e     signal_size;
    bit               is_buy;
    logic [QTY_W-1:0] side_qty;
    logic [QTY_W-1:0] low_half_qty;
    longint           position;
    longint           cash;
    bit               cooldown_ok;
    bit               no_qty;
    bit               no_cash;
    bit               buy_open;
    bit               sell_open;
    bit               cash_decides;
    bit               cooldown_decides;
    bit               capped_by_book;
    bit               wide_qty;
    bit               wide_position;
    bit               has_order;
    bit               trigger_leg_b;
    bit               lean_rounds_down;
    int               position_sign;
    int               wide_position_sign;
    int               cash_sign;
    int               since_order;
    int               reasons;
    cooldown_e        cooldown;
    trade_t           order;
    int               slot;

    // The decision's inputs, and the engine's last order of the asset before this pick
    position    = longint'(portfolio.assets[order_asset].net_position);
    cash        = portfolio.available_cash;
    has_order   = (model_order_cycle[engine][order_asset] >= 0);
    since_order = cycle - model_order_cycle[engine][order_asset];
    cooldown_ok = (cycle >= cooldown_end(engine, order_asset));

    if (signal < -SIGNAL_THRESHOLD) begin
      decision = DECISION_BUY;
    end else if (signal > SIGNAL_THRESHOLD) begin
      decision = DECISION_SELL;
    end else begin
      decision = DECISION_NONE;
    end

    // A buy takes the ask side and needs cash, a sell takes the bid side. Both need the
    // cooldown over and some quantity on their side.
    is_buy    = (decision == DECISION_BUY);
    side_qty  = is_buy ? tob_ask_qty[order_asset] : tob_bid_qty[order_asset];
    no_qty    = (side_qty == '0);
    no_cash   = is_buy && (cash <= 0);
    buy_open  = (tob_ask_qty[order_asset] != '0) && (cash > 0) && cooldown_ok;
    sell_open = (tob_bid_qty[order_asset] != '0) && cooldown_ok;
    reasons   = int'(!cooldown_ok) + int'(no_qty) + int'(no_cash);

    if (decision == DECISION_NONE) begin
      outcome = OUTCOME_NONE;
    end else if (reasons == 0) begin
      outcome = OUTCOME_ISSUED;
    end else if (reasons > 1) begin
      outcome = OUTCOME_SEVERAL;
    end else if (!cooldown_ok) begin
      outcome = OUTCOME_COOLDOWN;
    end else if (no_qty) begin
      outcome = OUTCOME_NO_QTY;
    end else begin
      outcome = OUTCOME_NO_CASH;
    end

    // The order is LOT_SIZE shares, or what the side shows if that is less. It is due
    // ORDER_LATENCY_CYCLES after the strobe and carries the picked asset's timestamp.
    capped_by_book = (side_qty < QTY_W'(LOT_SIZE));
    if (outcome == OUTCOME_ISSUED) begin
      order.price     = is_buy ? tob_ask_price[order_asset] : tob_bid_price[order_asset];
      order.quantity  = capped_by_book ? side_qty : QTY_W'(LOT_SIZE);
      order.ticker    = ticker_of(order_asset);
      order.timestamp = tob_timestamp[picked];
      slot            = (cycle + ORDER_LATENCY_CYCLES) % RING;

      // Queue the order, start the cooldown of its asset, and count it
      prediction_valid[engine][slot]         = 1'b1;
      prediction_dir[engine][slot]           = is_buy ? DIR_BUY : DIR_SELL;
      prediction_order[engine][slot]         = order;
      model_order_cycle[engine][order_asset] = cycle;
      n_predicted[engine]++;
    end

    // Coverage values. A wide quantity has a low half below LOT_SIZE, so a cut to 16 bits shows.
    // A lean rounds down from a short position that the shift does not divide exactly.
    threshold          = threshold_bin(signal, buy_open, sell_open);
    signal_size        = signal_size_of(signal);
    cash_decides       = is_buy && !no_qty && cooldown_ok;
    cooldown_decides   = has_order && (decision != DECISION_NONE) && !no_qty && !no_cash;
    cooldown           = cooldown_decides ? cooldown_bin(since_order) : COOLDOWN_OTHER;
    low_half_qty       = side_qty % QTY_W'(WIDE_UNSIGNED);
    wide_qty           = (side_qty >= QTY_W'(WIDE_UNSIGNED)) && (low_half_qty < QTY_W'(LOT_SIZE));
    wide_position      = (magnitude(position) >= longint'(WIDE_SIGNED));
    position_sign      = sign_of(position);
    wide_position_sign = wide_position ? position_sign : 0;
    cash_sign          = sign_of(cash);
    trigger_leg_b      = (picked == PAIR_B);
    lean_rounds_down   = (position < 0) && (position % (longint'(1) << SKEW_ENGINE_SHIFT) != 0);

    // Coverage, the bins the top-up reads, and the tallies
    cov_decision.sample(engine, decision, position_sign, outcome, capped_by_book, cash_decides,
                        cash_sign, threshold, signal_size, wide_position_sign, wide_qty,
                        cooldown, trigger_leg_b, lean_rounds_down);
    hit_decision_position[decision][position_sign + 1] = 1'b1;
    if (decision != DECISION_NONE) begin
      hit_outcome[decision][outcome] = 1'b1;
    end
    if (outcome == OUTCOME_ISSUED) begin
      hit_cap[capped_by_book]              = 1'b1;
      hit_engine_order[engine]             = 1'b1;
      hit_signal_size[engine][signal_size] = 1'b1;
      hit_wide_qty                         = hit_wide_qty || wide_qty;
    end
    if (outcome == OUTCOME_ISSUED && engine == ENGINE_EMA) begin
      hit_wide_position[wide_position_sign + 1] = 1'b1;
    end
    if (cash_decides) begin
      hit_cash[cash_sign + 1] = 1'b1;
    end
    if (engine == ENGINE_PAIRS && decision != DECISION_NONE) begin
      hit_trigger[trigger_leg_b][outcome] = 1'b1;
    end
    if (engine == ENGINE_SKEW && lean_rounds_down) begin
      hit_skew_round[threshold] = 1'b1;
    end
    hit_threshold[threshold] = 1'b1;
    hit_cooldown[cooldown]   = 1'b1;
    n_decision[engine][decision]++;
    n_outcome[engine][outcome]++;
  endtask

  // Coverage of one pick, and the bins the top-up reads
  function automatic void cover_pick(input int picked, input bit ema_was_primed,
                                     input longint ema_delta, input bit is_leg,
                                     input bit spread_was_primed);
    shape_e shape;
    longint price_sum;
    bit     carry;
    bit     wide_move;
    bit     sell_open;
    bit     buy_open;
    bit     reprime_open;

    // The pick's top of book, and how wide its values are
    shape     = shape_of(picked);
    price_sum = longint'(tob_bid_price[picked]) + longint'(tob_ask_price[picked]);
    carry     = (price_sum >= PRICE_SPAN);
    wide_move = ema_was_primed && (magnitude(ema_delta) >= longint'(WIDE_SIGNED));

    // A spread still primed after a reset would make this pick order PAIR_A
    sell_open    = (tob_bid_qty[PAIR_A] != '0);
    buy_open     = (tob_ask_qty[PAIR_A] != '0) && (portfolio.available_cash > 0);
    reprime_open = is_leg && !spread_was_primed && (n_resets > 0);
    reprime_open = reprime_open && ((picked == PAIR_A) ? sell_open : buy_open);

    cov_pick.sample(shape, !ema_was_primed, is_leg, carry, wide_move, reprime_open);
    if (!ema_was_primed) begin
      hit_shape_priming[shape] = 1'b1;
    end
    if (is_leg) begin
      hit_shape_leg[shape] = 1'b1;
    end
    hit_carry     = hit_carry || carry;
    hit_wide_move = hit_wide_move || wide_move;
    hit_reprime   = hit_reprime || reprime_open;
  endfunction

  // One picked strobe. Updates the strategies' state as the engine header describes, then
  // predicts each engine's decision.
  task automatic model_pick(input int picked);
    longint mid;
    longint ema_delta;
    bit     ema_was_primed;
    longint position;
    longint ema_signal;
    longint skew_signal;
    bit     is_leg;
    longint leg_a_mid;
    longint leg_b_mid;
    longint spread_delta;
    bit     spread_was_primed;
    longint pairs_signal;

    mid = (longint'(tob_bid_price[picked]) + longint'(tob_ask_price[picked])) / 2;

    // EMA mean reversion. The first pick of an asset primes its average with the mid. After that
    // the average moves toward the mid by the distance divided by 2 to the power EMA_SHIFT.
    ema_was_primed = model_ema_primed[picked];
    ema_delta      = mid - model_ema_avg[picked];
    if (ema_was_primed) begin
      model_ema_avg[picked] = model_ema_avg[picked] + floor_shift(ema_delta, EMA_SHIFT);
    end else begin
      model_ema_avg[picked]    = mid;
      model_ema_primed[picked] = 1'b1;
    end

    // The traded asset's position leans the signal, a long one toward a sell. Each EMA engine
    // shifts the position by its own SKEW_SHIFT, rounding down.
    position    = longint'(portfolio.assets[picked].net_position);
    ema_signal  = 0;
    skew_signal = 0;
    if (ema_was_primed) begin
      ema_signal  = ema_delta + floor_shift(position, SKEW_SHIFT);
      skew_signal = ema_delta + floor_shift(position, SKEW_ENGINE_SHIFT);
    end

    // Pairs spread, the picked leg's new mid against the other leg's last mid. A leg not yet
    // picked counts as mid 0. The first leg pick primes the average, which then moves as above.
    is_leg            = is_pair_leg(picked);
    leg_a_mid         = (picked == PAIR_A) ? mid : model_mid[PAIR_A];
    leg_b_mid         = (picked == PAIR_B) ? mid : model_mid[PAIR_B];
    spread_was_primed = model_spread_primed;
    spread_delta      = leg_a_mid - leg_b_mid - model_spread_avg;
    pairs_signal      = 0;
    if (is_leg && spread_was_primed) begin
      pairs_signal     = spread_delta;
      model_spread_avg = model_spread_avg + floor_shift(spread_delta, EMA_SHIFT);
    end else if (is_leg) begin
      model_spread_avg    = leg_a_mid - leg_b_mid;
      model_spread_primed = 1'b1;
    end
    model_mid[picked] = mid;

    // Coverage of the pick, with the state from before it
    cover_pick(picked, ema_was_primed, ema_delta, is_leg, spread_was_primed);

    // The EMA engines trade the picked asset, the pairs engine always PAIR_A
    predict(ENGINE_EMA,   picked, picked, ema_signal);
    predict(ENGINE_PAIRS, picked, PAIR_A, pairs_signal);
    predict(ENGINE_SKEW,  picked, picked, skew_signal);
  endtask

  // The model's view of a strobe cycle. The engine picks the lowest strobed asset whose book
  // is idle and drops the other strobes of the cycle.
  task automatic model_strobe();
    int    picked;
    int    strobed;
    busy_e busy;
    bit    has_gap;
    gap_e  gap_kind;
    bit    priming;
    int    distance;
    bit    min_gap;
    bit    min_same_asset;
    bit    min_legs;

    picked = -1;
    for (int unsigned asset = 0; asset < NUM_ASSETS; asset++) begin
      if (picked < 0 && tob_updated[asset] && !book_busy[asset]) begin
        picked = int'(asset);
      end
    end

    // book_busy in this cycle and the one before
    if ((book_busy & tob_updated) != '0) begin
      busy = BUSY_BLOCKED;
    end else if (book_busy != '0) begin
      busy = BUSY_OTHER;
    end else if ((busy_prev_cycle & tob_updated) != '0) begin
      busy = BUSY_ENDED;
    end else begin
      busy = BUSY_NONE;
    end

    // The stimulus must keep the engine's spacing rule
    has_gap  = (last_strobe_cycle > 0);
    distance = cycle - last_strobe_cycle;
    if (has_gap && distance < MIN_GAP_CYCLES) begin
      $fatal(1, "strobes %0d cycles apart, the engine needs %0d", distance, MIN_GAP_CYCLES);
    end

    // Gap class of the strobe
    if (distance == MIN_GAP_CYCLES) begin
      gap_kind = GAP_MIN;
    end else if (distance <= BOOK_GAP_CYCLES) begin
      gap_kind = GAP_SHORT;
    end else begin
      gap_kind = GAP_LONG;
    end
    last_strobe_cycle = cycle;

    strobed = $countones(tob_updated);
    priming = 1'b0;
    if (picked >= 0) begin
      priming = !model_ema_primed[picked];
    end

    // A pick MIN_GAP_CYCLES after the last pick reads state that pick has only just written back
    min_gap        = has_gap && (gap_kind == GAP_MIN) && (picked >= 0) && (last_picked >= 0);
    min_same_asset = min_gap && (picked == last_picked);
    min_legs       = min_gap && is_pair_leg(picked) && is_pair_leg(last_picked);
    last_picked    = picked;

    // Coverage, the bins the top-up reads, and the tallies
    cov_strobe.sample(strobed, busy, has_gap, gap_kind, priming, picked, min_same_asset, min_legs);
    hit_strobe_busy[strobed > 1][busy] = 1'b1;
    hit_min_same_asset                 = hit_min_same_asset || min_same_asset;
    hit_min_legs                       = hit_min_legs || min_legs;
    if (has_gap) begin
      hit_gap[gap_kind] = 1'b1;
    end
    if (priming) begin
      hit_priming[picked] = 1'b1;
    end
    n_strobe_cycles++;
    n_busy[busy]++;
    if (strobed > 1) begin
      n_several++;
    end

    if (picked >= 0) begin
      model_pick(picked);
    end else begin
      n_no_pick++;
    end
  endtask

  // M and K checks of one engine's ports in the current cycle. The K checks hold for any
  // strategy, the M checks compare with the model. M4 counts cycles here and checks at the end.
  task automatic check_engine(input int engine, input logic tvalid,
                              input logic [TRADE_W-1:0] tdata, input logic tuser,
                              input logic depth_rd_en,
                              input logic [DEPTH_ADDR_W-1:0] depth_rd_addr);
    int     slot;
    bit     predicted;
    logic   predicted_dir;
    trade_t predicted_order;
    trade_t order;

    slot                           = cycle % RING;
    predicted                      = prediction_valid[engine][slot];
    predicted_dir                  = prediction_dir[engine][slot];
    predicted_order                = prediction_order[engine][slot];
    order                          = trade_t'(tdata);
    prediction_valid[engine][slot] = 1'b0;

    // M4. Neither strategy reads depth, so the read port stays at 0
    if (depth_rd_en !== 1'b0 || depth_rd_addr !== '0) begin
      n_depth_bad[engine]++;
    end

    // An X on tvalid counts as an order, so K2 sees it
    if (tvalid !== 1'b0) begin
      n_seen[engine]++;

      // K1. No order in the cycle before
      checks++;
      if (last_tvalid[engine] !== 1'b0) begin
        fail($sformatf("K1 %s tvalid high two cycles in a row", engine_name(engine)));
      end

      // K2. Only a four-state simulator can see an X, so Verilator leaves it out
`ifndef VERILATOR
      checks++;
      if ($isunknown(tvalid) || $isunknown(tuser) || $isunknown(tdata)) begin
        fail($sformatf("K2 %s order with an X, tvalid %b, tuser %b, tdata %h",
                       engine_name(engine), tvalid, tuser, tdata));
      end
`endif

      // K3. Never an order of no shares
      checks++;
      if ($isunknown(order.quantity) || order.quantity == '0) begin
        fail($sformatf("K3 %s order of quantity %0d", engine_name(engine), order.quantity));
      end

      // M2, then M1 for a predicted order
      checks++;
      if (!predicted) begin
        fail($sformatf("M2 %s order the model did not predict, %s", engine_name(engine),
                       describe(order, tuser)));
      end else begin
        n_compared[engine]++;
        checks++;
        if (tuser !== predicted_dir || order !== predicted_order) begin
          fail($sformatf("M1 %s order %s, predicted %s", engine_name(engine),
                         describe(order, tuser), describe(predicted_order, predicted_dir)));
        end
      end
    end else if (predicted) begin
      checks++;
      fail($sformatf("M2 %s predicted order missing, %s", engine_name(engine),
                     describe(predicted_order, predicted_dir)));
    end
    last_tvalid[engine] = tvalid;
  endtask

  // book_busy of a cycle, from the latest two windows
  function automatic logic [NUM_ASSETS-1:0] busy_at(input int at_cycle);
    logic [NUM_ASSETS-1:0] busy;
    busy = '0;
    if (at_cycle >= busy_first && at_cycle <= busy_last) begin
      busy[busy_asset] = 1'b1;
    end
    if (at_cycle >= busy_first_prev && at_cycle <= busy_last_prev) begin
      busy[busy_asset_prev] = 1'b1;
    end
    return busy;
  endfunction

  // A cycle asked of the cycle process by run_cycle
  logic [NUM_ASSETS-1:0] cycle_strobe    = '0;    // assets whose next_* values go out
  bit                    cycle_new_state = 1'b0;  // next_portfolio goes out
  bit                    cycle_asked     = 1'b0;  // run_cycle waits for this cycle
  event                  cycle_done;              // the cycle process has run the cycle

  // One core cycle, run by the cycle process below. strobe names the assets whose next_* values
  // go out, and new_state sends next_portfolio. The work is in one process, not here, as the
  // simulator copies a task into each of its callers and this way keeps one copy of the work.
  task automatic run_cycle(input logic [NUM_ASSETS-1:0] strobe, input bit new_state);
    cycle_strobe    = strobe;
    cycle_new_state = new_state;
    cycle_asked     = 1'b1;
    @(cycle_done);
  endtask

  // The cycle process. At each negedge run_cycle asked for, it checks the orders the engines
  // show, then drives the inputs the next posedge takes and lets the model see them.
  always @(negedge core_clk) begin
    if (cycle_asked) begin
      cycle_asked = 1'b0;
      cycle++;
      check_engine(ENGINE_EMA,   ema_tvalid,   ema_tdata,   ema_tuser,   ema_rd_en,   ema_rd_addr);
      check_engine(ENGINE_PAIRS, pairs_tvalid, pairs_tdata, pairs_tuser, pairs_rd_en, pairs_rd_addr);
      check_engine(ENGINE_SKEW,  skew_tvalid,  skew_tdata,  skew_tuser,  skew_rd_en,  skew_rd_addr);

      busy_prev_cycle = book_busy;
      book_busy       = busy_at(cycle);
      tob_updated     = cycle_strobe;
      for (int unsigned asset = 0; asset < NUM_ASSETS; asset++) begin
        if (cycle_strobe[asset]) begin
          tob_bid_price[asset] = next_bid_price[asset];
          tob_bid_qty[asset]   = next_bid_qty[asset];
          tob_ask_price[asset] = next_ask_price[asset];
          tob_ask_qty[asset]   = next_ask_qty[asset];
          tob_timestamp[asset] = next_timestamp[asset];
        end
      end
      if (cycle_new_state) begin
        portfolio = next_portfolio;
      end
      if (cycle_strobe != '0) begin
        model_strobe();
      end
      -> cycle_done;
    end
  end

  // The model forgets what a reset clears in the engines and drops every predicted order. The
  // top of book and the portfolio state stay.
  function automatic void model_reset();
    model_ema_avg       = '{default: 0};
    model_ema_primed    = '{default: 1'b0};
    model_mid           = '{default: 0};
    model_spread_avg    = 0;
    model_spread_primed = 1'b0;
    model_order_cycle   = '{default: -1};
    prediction_valid    = '{default: 1'b0};
  endfunction

  // A mid-run reset of every engine, delay cycles after the latest strobe. The checks keep
  // running, so an order while core_rst_n is low, or one from a strobe before it, fails M2.
  task automatic reset_engines(input int delay);
    bit dropped;

    for (int unsigned idle = 0; idle < delay; idle++) begin
      run_cycle('0, 1'b0);
    end

    // An order is in flight if the model predicted one for a later cycle
    dropped = 1'b0;
    for (int unsigned engine = 0; engine < NUM_ENGINES; engine++) begin
      for (int unsigned slot = 0; slot < RING; slot++) begin
        dropped = dropped || prediction_valid[engine][slot];
      end
    end

    // Reset every engine and the model in the same cycle, and count it
    core_rst_n = 1'b0;
    model_reset();
    cov_reset.sample(dropped);
    hit_reset[dropped] = 1'b1;
    n_resets++;
    n_in_flight_resets += int'(dropped);
    for (int unsigned held = 0; held < RESET_CYCLES; held++) begin
      run_cycle('0, 1'b0);
    end
    core_rst_n = 1'b1;
  endtask

  // The first asset from start on, wrapping round, that has no strobe. -1 if every asset has one.
  function automatic int idle_asset(input logic [NUM_ASSETS-1:0] strobe, input int start);
    int asset;
    for (int unsigned offset = 0; offset < NUM_ASSETS; offset++) begin
      asset = (start + int'(offset)) % NUM_ASSETS;
      if (!strobe[asset]) begin
        return asset;
      end
    end
    return -1;
  endfunction

  // One update. Runs gap cycles, the last of which strobes the assets in strobe. busy asks for
  // a book_busy window around the strobe. new_state sends next_portfolio in cycle state_at.
  task automatic send_update(input logic [NUM_ASSETS-1:0] strobe, input int gap,
                             input busy_e busy, input int other_asset, input int busy_before,
                             input int busy_after, input bit new_state, input int state_at);
    int strobe_cycle;
    int lowest;
    int window_asset;
    int window_first;
    int window_last;

    strobe_cycle = cycle + gap;
    lowest       = -1;
    for (int unsigned asset = 0; asset < NUM_ASSETS; asset++) begin
      if (lowest < 0 && strobe[asset]) begin
        lowest = int'(asset);
      end
    end

    // The window of BUSY_ENDED ends just before the strobe, the others cover it
    window_first = strobe_cycle - busy_before;
    window_last  = (busy == BUSY_ENDED) ? strobe_cycle - 1 : strobe_cycle + busy_after;
    case (busy)
      BUSY_ENDED, BUSY_BLOCKED: window_asset = lowest;
      BUSY_OTHER:               window_asset = idle_asset(strobe, other_asset);
      BUSY_NONE:                window_asset = -1;
      default:                  window_asset = -1;
    endcase

    // A window starts after the one before it ends, and after this cycle
    if (window_first <= busy_last) begin
      window_first = busy_last + 1;
    end
    if (window_first <= cycle) begin
      window_first = cycle + 1;
    end
    if (window_asset >= 0 && window_first <= window_last) begin
      busy_asset_prev = busy_asset;
      busy_first_prev = busy_first;
      busy_last_prev  = busy_last;
      busy_asset      = window_asset;
      busy_first      = window_first;
      busy_last       = window_last;
    end

    for (int unsigned idle = 1; idle < gap; idle++) begin
      run_cycle('0, new_state && (idle == state_at));
    end
    run_cycle(strobe, new_state && (state_at == gap));
  endtask

  // Draw the starting price level of an asset
  task automatic draw_level(input int asset);
    if (level_values.randomize() == 0) begin
      $fatal(1, "level_draw randomize() failed");
    end
    level[asset] = longint'(level_values.level);
  endtask

  // Give an asset's next top of book a shape. An empty side is price and quantity 0, as the book
  // shows it. Crossed quotes swap the bid and ask prices.
  task automatic apply_shape(input int asset, input shape_e shape);
    logic [PRICE_W-1:0] bid_price;

    bid_price = next_bid_price[asset];
    case (shape)
      SHAPE_BID_EMPTY: begin
        next_bid_price[asset] = '0;
        next_bid_qty[asset]   = '0;
      end
      SHAPE_ASK_EMPTY: begin
        next_ask_price[asset] = '0;
        next_ask_qty[asset]   = '0;
      end
      SHAPE_CROSSED: begin
        next_bid_price[asset] = next_ask_price[asset];
        next_ask_price[asset] = bid_price;
      end
      default: begin
      end
    endcase
  endtask

  // Draw the next top of book of one strobed asset. Its level jumps now and then, and its quotes
  // sit a random drift away from the level.
  task automatic draw_quote(input int asset);
    longint center;
    shape_e shape;

    if (quote_values.randomize() == 0) begin
      $fatal(1, "quote_draw randomize() failed");
    end

    // A jump goes up or down with equal odds, and the level stays in the price range
    if ($urandom_range(1) == 1) begin
      level[asset] = level[asset] + longint'(quote_values.jump);
    end else begin
      level[asset] = level[asset] - longint'(quote_values.jump);
    end
    if (level[asset] < longint'(LEVEL_MIN)) begin
      level[asset] = longint'(LEVEL_MIN);
    end
    if (level[asset] > longint'(LEVEL_MAX)) begin
      level[asset] = longint'(LEVEL_MAX);
    end

    // The quotes' center sits above or below the level with equal odds
    center = level[asset] - longint'(quote_values.drift);
    if ($urandom_range(1) == 1) begin
      center = level[asset] + longint'(quote_values.drift);
    end
    next_bid_price[asset] = PRICE_W'(center - longint'(quote_values.bid_below));
    next_ask_price[asset] = PRICE_W'(center + longint'(quote_values.ask_above));
    next_bid_qty[asset]   = quote_values.bid_qty;
    next_ask_qty[asset]   = quote_values.ask_qty;
    next_timestamp[asset] = TIMESTAMP_W'($urandom);

    // The first pick of an asset is often one-sided, as after the book's first ADD of it
    shape = quote_values.shape;
    if (!model_ema_primed[asset] && $urandom_range(1) == 1) begin
      shape = ($urandom_range(1) == 1) ? SHAPE_BID_EMPTY : SHAPE_ASK_EMPTY;
    end
    apply_shape(asset, shape);
  endtask

  // Draw the new portfolio state of an update. One asset's net position and the cash change, as
  // after a fill. Fields the engine never reads change too, so a wrong field select shows.
  task automatic draw_state();
    int     asset;
    longint position;
    longint cash;

    if (state_values.randomize() == 0) begin
      $fatal(1, "state_draw randomize() failed");
    end

    // A position is long or short with equal odds. POSITION_LIMIT gives the most negative.
    asset    = int'(state_values.asset);
    position = longint'(state_values.position_size);
    if ($urandom_range(1) == 1) begin
      position = -position;
    end

    // Cash of the drawn kind
    case (state_values.cash)
      CASH_NEGATIVE: cash = -longint'(state_values.cash_size);
      CASH_ZERO:     cash = 0;
      CASH_ONE:      cash = 1;
      CASH_POSITIVE: cash = longint'(state_values.cash_size);
      CASH_WIDE:     cash = longint'(state_values.cash_size) << WIDE_CASH_SHIFT;
      default:       cash = 0;
    endcase

    next_portfolio                                    = portfolio;
    next_portfolio.available_cash                     = cash;
    next_portfolio.assets[asset].net_position         = 32'(position);
    next_portfolio.assets[asset].total_position_value = {$urandom, $urandom};
    next_portfolio.assets[asset].realized_pnl         = {$urandom, $urandom};
    next_portfolio.assets[asset].avg_entry_price      = $urandom;
  endtask

  // Draw and send one random update, and now and then a reset after it
  task automatic random_update();
    logic [NUM_ASSETS-1:0] strobe;
    int                    gap;
    int                    state_at;
    int                    other_asset;

    if (update_values.randomize() == 0) begin
      $fatal(1, "update_draw randomize() failed");
    end
    gap = int'(update_values.gap);

    // Several strobes add random further assets, at least one
    strobe = NUM_ASSETS'(1) << update_values.asset;
    if (update_values.several) begin
      strobe = strobe | NUM_ASSETS'($urandom);
      if ($countones(strobe) < 2) begin
        strobe[(update_values.asset + 1) % NUM_ASSETS] = 1'b1;
      end
    end

    // The quotes of each strobed asset, and the new portfolio state if the draw has one
    for (int unsigned asset = 0; asset < NUM_ASSETS; asset++) begin
      if (strobe[asset]) begin
        draw_quote(int'(asset));
      end
    end
    if (update_values.new_state) begin
      draw_state();
    end

    // The new portfolio state comes in a random cycle of the gap, and the search for the busy
    // book of BUSY_OTHER starts at a random asset
    state_at    = 1 + int'($urandom_range(gap - 1));
    other_asset = int'($urandom_range(NUM_ASSETS - 1));
    send_update(strobe, gap, update_values.busy, other_asset, int'(update_values.busy_before),
                int'(update_values.busy_after), update_values.new_state, state_at);
    if (update_values.mid_reset) begin
      reset_engines(int'(update_values.reset_delay));
    end
  endtask

  // An asset quotes its level, with TOPUP_QTY on both sides
  task automatic quote_level(input int asset);
    next_bid_price[asset] = PRICE_W'(level[asset]);
    next_ask_price[asset] = PRICE_W'(level[asset] + 1);
    next_bid_qty[asset]   = QTY_W'(TOPUP_QTY);
    next_ask_qty[asset]   = QTY_W'(TOPUP_QTY);
    next_timestamp[asset] = TIMESTAMP_W'(cycle);
  endtask

  // A strobe of one asset quoting its level in a shape, gap cycles from now
  task automatic send_shape_quote(input int asset, input shape_e shape, input int gap);
    quote_level(asset);
    apply_shape(asset, shape);
    send_update(NUM_ASSETS'(1) << asset, gap, BUSY_NONE, 0, 0, 0, 1'b0, 0);
  endtask

  // A strobe of one asset quoting its level, gap cycles from now
  task automatic send_level_quote(input int asset, input int gap);
    send_shape_quote(asset, SHAPE_TWO_SIDED, gap);
  endtask

  // A strobe of TOPUP_ASSET, and with several of the asset after it too, with the book_busy
  // pattern busy. Asset 0 holds the busy book of BUSY_OTHER.
  task automatic send_busy_strobe(input bit several, input busy_e busy);
    logic [NUM_ASSETS-1:0] strobe;

    strobe = NUM_ASSETS'(1) << TOPUP_ASSET;
    if (several) begin
      strobe[TOPUP_ASSET + 1] = 1'b1;
    end
    for (int unsigned asset = 0; asset < NUM_ASSETS; asset++) begin
      if (strobe[asset]) begin
        quote_level(int'(asset));
      end
    end
    send_update(strobe, BOOK_GAP_CYCLES, busy, 0, TOPUP_BUSY_CYCLES, 1, 1'b0, 0);
  endtask

  // TOPUP_ASSET quotes its level if its EMA average is not primed yet
  task automatic prime_topup_asset();
    if (!model_ema_primed[TOPUP_ASSET]) begin
      send_level_quote(TOPUP_ASSET, BOOK_GAP_CYCLES);
    end
  endtask

  // A strobe of TOPUP_ASSET whose mid gives dut_ema exactly the signal asked for. position and
  // cash go out with it. With open_cooldown it waits until every engine's cooldown of the asset
  // is over.
  task automatic send_signal(input longint signal, input logic [QTY_W-1:0] bid_qty,
                             input logic [QTY_W-1:0] ask_qty, input longint position,
                             input longint cash, input int gap, input bit open_cooldown);
    longint mid;
    int     strobe_gap;

    prime_topup_asset();

    // The signal is the mid less the average, plus the position's lean
    mid = model_ema_avg[TOPUP_ASSET] + signal - floor_shift(position, SKEW_SHIFT);

    // TOPUP_ASSET quotes mid, with the given quantities
    next_bid_price[TOPUP_ASSET] = PRICE_W'(mid);
    next_ask_price[TOPUP_ASSET] = PRICE_W'(mid + 1);
    next_bid_qty[TOPUP_ASSET]   = bid_qty;
    next_ask_qty[TOPUP_ASSET]   = ask_qty;
    next_timestamp[TOPUP_ASSET] = TIMESTAMP_W'(cycle);

    next_portfolio                                  = portfolio;
    next_portfolio.assets[TOPUP_ASSET].net_position = 32'(position);
    next_portfolio.available_cash                   = cash;

    strobe_gap = open_cooldown ? past_cooldown(TOPUP_ASSET, gap) : gap;
    send_update(NUM_ASSETS'(1) << TOPUP_ASSET, strobe_gap, BUSY_NONE, 0, 0, 0, 1'b1, strobe_gap);
  endtask

  // The mid of leg that puts the spread the given signal away from its average
  function automatic longint pairs_mid(input longint signal, input int leg);
    if (leg == PAIR_B) begin
      return model_mid[PAIR_A] - model_spread_avg - signal;
    end
    return signal + model_mid[PAIR_B] + model_spread_avg;
  endfunction

  // A dut_pairs order of PAIR_A with the given signal, made by a pick of leg, with cash for a buy.
  // For a PAIR_B pick, PAIR_A first quotes its level with quantity on both sides. Level quotes
  // of leg then prime the spread average and pull it in until the mid the order needs fits the
  // price range. With open_cooldown it waits until the cooldowns of PAIR_A are over.
  task automatic send_pairs_order(input longint signal, input int leg, input bit open_cooldown);
    longint           mid;
    bit               in_range;
    int               tries;
    int               gap;
    logic [QTY_W-1:0] leg_qty;

    // Both legs quote a level well inside the price range, so the pull-in ends soon
    level[PAIR_A] = TOPUP_LEVEL;
    level[PAIR_B] = TOPUP_LEVEL;
    if (leg == PAIR_B) begin
      send_level_quote(PAIR_A, BOOK_GAP_CYCLES);
    end
    mid      = pairs_mid(signal, leg);
    in_range = (mid >= longint'(LEVEL_MIN)) && (mid <= longint'(LEVEL_MAX));
    tries    = 0;
    while ((!model_spread_primed || !in_range) && tries < MAX_TOPUP_TRIES) begin
      send_level_quote(leg, BOOK_GAP_CYCLES);
      mid      = pairs_mid(signal, leg);
      in_range = (mid >= longint'(LEVEL_MIN)) && (mid <= longint'(LEVEL_MAX));
      tries++;
    end

    // PAIR_B shows less than PAIR_A, so a quantity read from the wrong leg shows
    leg_qty = (leg == PAIR_B) ? QTY_W'(TOPUP_SMALL_QTY) : QTY_W'(TOPUP_QTY);
    gap     = BOOK_GAP_CYCLES;
    if (open_cooldown) begin
      gap = past_cooldown(PAIR_A, BOOK_GAP_CYCLES);
    end

    next_bid_price[leg]           = PRICE_W'(mid);
    next_ask_price[leg]           = PRICE_W'(mid + 1);
    next_bid_qty[leg]             = leg_qty;
    next_ask_qty[leg]             = leg_qty;
    next_timestamp[leg]           = TIMESTAMP_W'(cycle);
    next_portfolio                = portfolio;
    next_portfolio.available_cash = TOPUP_CASH;
    send_update(NUM_ASSETS'(1) << leg, gap, BUSY_NONE, 0, 0, 0, 1'b1, gap);
  endtask

  // The top-up signal of a decision
  function automatic longint decision_signal(input decision_e decision);
    case (decision)
      DECISION_BUY:  return -STRONG_SIGNAL;
      DECISION_SELL: return STRONG_SIGNAL;
      DECISION_NONE: return 0;
      default:       return 0;
    endcase
  endfunction

  // The signal of a threshold bin
  function automatic longint threshold_signal(input threshold_e threshold);
    case (threshold)
      AT_BUY_THRESHOLD:    return -SIGNAL_THRESHOLD;
      PAST_BUY_THRESHOLD:  return -SIGNAL_THRESHOLD - 1;
      AT_SELL_THRESHOLD:   return SIGNAL_THRESHOLD;
      PAST_SELL_THRESHOLD: return SIGNAL_THRESHOLD + 1;
      default:             return 0;
    endcase
  endfunction

  // The top-up signal of a size class, STRONG_SIGNAL past the class's bound
  function automatic longint wide_signal(input signal_size_e size);
    case (size)
      SIGNAL_HALF_BUY:  return -(HALF_PRICE_SPAN + STRONG_SIGNAL);
      SIGNAL_FULL_BUY:  return -(PRICE_SPAN + STRONG_SIGNAL);
      SIGNAL_HALF_SELL: return HALF_PRICE_SPAN + STRONG_SIGNAL;
      SIGNAL_FULL_SELL: return PRICE_SPAN + STRONG_SIGNAL;
      default:          return 0;
    endcase
  endfunction

  // A gap of each class
  function automatic int gap_of(input gap_e gap_kind);
    case (gap_kind)
      GAP_MIN:   return MIN_GAP_CYCLES;
      GAP_SHORT: return BOOK_GAP_CYCLES;
      GAP_LONG:  return MAX_GAP_CYCLES;
      default:   return MAX_GAP_CYCLES;
    endcase
  endfunction

  // The lowest asset whose EMA average is not primed, -1 if every one is
  function automatic int unprimed_asset();
    for (int unsigned asset = 0; asset < NUM_ASSETS; asset++) begin
      if (!model_ema_primed[asset]) begin
        return int'(asset);
      end
    end
    return -1;
  endfunction

  // A signal of dut_ema that ends in outcome, with every other condition of the order met
  task automatic send_outcome(input decision_e decision, input outcome_e outcome);
    longint           signal;
    logic [QTY_W-1:0] bid_qty;
    logic [QTY_W-1:0] ask_qty;
    longint           cash;
    int               gap;
    bit               cooldown_drop;

    signal  = decision_signal(decision);
    bid_qty = QTY_W'(TOPUP_QTY);
    ask_qty = QTY_W'(TOPUP_QTY);
    cash    = TOPUP_CASH;
    if (outcome == OUTCOME_NO_QTY && decision == DECISION_BUY) begin
      ask_qty = '0;
    end else if (outcome == OUTCOME_NO_QTY) begin
      bid_qty = '0;
    end else if (outcome == OUTCOME_NO_CASH) begin
      cash = 0;
    end

    // A cooldown drop needs an order just before it
    cooldown_drop = (outcome == OUTCOME_COOLDOWN);
    if (cooldown_drop) begin
      send_signal(signal, bid_qty, ask_qty, 0, cash, BOOK_GAP_CYCLES, 1'b1);
    end
    gap = cooldown_drop ? MIN_GAP_CYCLES : BOOK_GAP_CYCLES;
    send_signal(signal, bid_qty, ask_qty, 0, cash, gap, !cooldown_drop);
  endtask

  // A dut_ema order of a size class. After a reset TOPUP_ASSET primes at the end of the price
  // range away from the signal. For the widest class a position near its limit adds the rest.
  task automatic send_wide_ema(input signal_size_e size);
    longint signal;
    bit     is_full;
    longint position;

    signal   = wide_signal(size);
    is_full  = (size == SIGNAL_FULL_BUY) || (size == SIGNAL_FULL_SELL);
    position = is_full ? sign_of(signal) * (longint'(POSITION_LIMIT) - 1) : 0;
    reset_engines(ORDER_LATENCY_CYCLES + 1);
    level[TOPUP_ASSET] = (signal < 0) ? longint'(LEVEL_MAX) : longint'(LEVEL_MIN);
    send_signal(signal, TOPUP_QTY, TOPUP_QTY, position, TOPUP_CASH, BOOK_GAP_CYCLES, 1'b1);
  endtask

  // A dut_pairs order of a size class. After a reset, two leg strobes set the pairs average and
  // PAIR_B's mid so that the PAIR_A mid the signal needs fits the price range.
  task automatic send_wide_pairs(input signal_size_e size);
    longint signal;
    int     first_asset;
    longint first_level;
    longint leg_b_level;

    signal      = wide_signal(size);
    first_asset = (signal < 0) ? PAIR_A : PAIR_B;
    first_level = (size == SIGNAL_HALF_SELL) ? longint'(LEVEL_MIN) : longint'(LEVEL_MAX);
    leg_b_level = (size == SIGNAL_FULL_BUY) ? longint'(LEVEL_MAX) : longint'(LEVEL_MIN);
    reset_engines(ORDER_LATENCY_CYCLES + 1);

    // The first leg primes the average, then PAIR_B moves
    level[first_asset] = first_level;
    send_level_quote(first_asset, BOOK_GAP_CYCLES);
    level[PAIR_B] = leg_b_level;
    send_level_quote(PAIR_B, BOOK_GAP_CYCLES);
    send_pairs_order(signal, PAIR_A, 1'b1);
  endtask

  // Coverage top-up. Each bin the random run missed gets a short directed sequence that hits
  // it, sent through send_update so the model and the checks see it like any other strobe.
  task automatic topup();
    int               missing;
    int               filled;
    longint           signal;
    longint           position;
    longint           cash;
    longint           average;
    int               gap;
    int               delay;
    int               unprimed;
    int               leg;
    logic [QTY_W-1:0] ask_qty;
    bit               sell_no_cash;

    missing = 0;
    filled  = 0;

    // The first pick of each asset
    for (int unsigned asset = 0; asset < NUM_ASSETS; asset++) begin
      if (!hit_priming[asset]) begin
        missing++;
        send_level_quote(int'(asset), BOOK_GAP_CYCLES);
        filled += int'(hit_priming[asset]);
      end
    end

    // One or several strobes with each book_busy pattern
    for (int unsigned several = 0; several < 2; several++) begin
      for (int unsigned busy = BUSY_NONE; busy <= BUSY_OTHER; busy++) begin
        if (!hit_strobe_busy[several][busy]) begin
          missing++;
          send_busy_strobe(several == 1, busy_e'(busy));
          filled += int'(hit_strobe_busy[several][busy]);
        end
      end
    end

    // Each gap class, measured from a strobe just before it
    for (int unsigned gap_kind = GAP_MIN; gap_kind <= GAP_LONG; gap_kind++) begin
      if (!hit_gap[gap_kind]) begin
        missing++;
        gap = gap_of(gap_e'(gap_kind));
        send_level_quote(TOPUP_ASSET, BOOK_GAP_CYCLES);
        send_level_quote(TOPUP_ASSET, gap);
        filled += int'(hit_gap[gap_kind]);
      end
    end

    // Each decision with each position sign
    for (int unsigned decision = DECISION_BUY; decision <= DECISION_NONE; decision++) begin
      for (int unsigned sign = 0; sign < NUM_SIGNS; sign++) begin
        if (!hit_decision_position[decision][sign]) begin
          missing++;
          signal   = decision_signal(decision_e'(decision));
          position = (longint'(sign) - 1) * TOPUP_POSITION;
          send_signal(signal, TOPUP_QTY, TOPUP_QTY, position, TOPUP_CASH, BOOK_GAP_CYCLES, 1'b0);
          filled += int'(hit_decision_position[decision][sign]);
        end
      end
    end

    // Each way a buy or a sell ends. A sell needs no cash.
    for (int unsigned decision = DECISION_BUY; decision <= DECISION_SELL; decision++) begin
      for (int unsigned outcome = OUTCOME_ISSUED; outcome <= OUTCOME_NO_CASH; outcome++) begin
        sell_no_cash = (decision == DECISION_SELL) && (outcome == OUTCOME_NO_CASH);
        if (!hit_outcome[decision][outcome] && !sell_no_cash) begin
          missing++;
          send_outcome(decision_e'(decision), outcome_e'(outcome));
          filled += int'(hit_outcome[decision][outcome]);
        end
      end
    end

    // An order capped by LOT_SIZE, and one capped by the side's quantity
    for (int unsigned by_book = 0; by_book < 2; by_book++) begin
      if (!hit_cap[by_book]) begin
        missing++;
        ask_qty = (by_book == 1) ? QTY_W'(TOPUP_SMALL_QTY) : QTY_W'(TOPUP_QTY);
        send_signal(-STRONG_SIGNAL, TOPUP_QTY, ask_qty, 0, TOPUP_CASH, BOOK_GAP_CYCLES, 1'b1);
        filled += int'(hit_cap[by_book]);
      end
    end

    // A buy that only the cash decides, with negative, zero and positive cash
    for (int unsigned sign = 0; sign < NUM_SIGNS; sign++) begin
      if (!hit_cash[sign]) begin
        missing++;
        cash = (longint'(sign) - 1) * TOPUP_CASH;
        send_signal(-STRONG_SIGNAL, TOPUP_QTY, TOPUP_QTY, 0, cash, BOOK_GAP_CYCLES, 1'b1);
        filled += int'(hit_cash[sign]);
      end
    end

    // A signal at THRESHOLD and one past it, on both sides
    for (int unsigned bin = AT_BUY_THRESHOLD; bin <= PAST_SELL_THRESHOLD; bin++) begin
      if (!hit_threshold[bin]) begin
        missing++;
        signal = threshold_signal(threshold_e'(bin));
        send_signal(signal, TOPUP_QTY, TOPUP_QTY, 0, TOPUP_CASH, BOOK_GAP_CYCLES, 1'b1);
        filled += int'(hit_threshold[bin]);
      end
    end

    // An order of each engine. With no position a buy is an order of both EMA engines.
    for (int unsigned engine = 0; engine < NUM_ENGINES; engine++) begin
      if (!hit_engine_order[engine]) begin
        missing++;
        if (engine == ENGINE_PAIRS) begin
          send_pairs_order(STRONG_SIGNAL, PAIR_A, 1'b1);
        end else begin
          send_signal(-STRONG_SIGNAL, TOPUP_QTY, TOPUP_QTY, 0, TOPUP_CASH, BOOK_GAP_CYCLES, 1'b1);
        end
        filled += int'(hit_engine_order[engine]);
      end
    end

    // Two picks MIN_GAP_CYCLES apart of the same asset, and of a leg after a leg
    if (!hit_min_same_asset) begin
      missing++;
      send_level_quote(TOPUP_ASSET, BOOK_GAP_CYCLES);
      send_level_quote(TOPUP_ASSET, MIN_GAP_CYCLES);
      filled += int'(hit_min_same_asset);
    end
    if (!hit_min_legs) begin
      missing++;
      send_level_quote(PAIR_A, BOOK_GAP_CYCLES);
      send_level_quote(PAIR_B, MIN_GAP_CYCLES);
      filled += int'(hit_min_legs);
    end

    // A buy after an order of the same asset, MIN_GAP_CYCLES later and at each edge of the
    // cooldown, with every other condition of the order met
    for (int unsigned bin = COOLDOWN_MIN_GAP; bin <= COOLDOWN_FIRST_OPEN; bin++) begin
      if (!hit_cooldown[bin]) begin
        missing++;
        gap = cooldown_gap(cooldown_e'(bin));
        send_signal(-STRONG_SIGNAL, TOPUP_QTY, TOPUP_QTY, 0, TOPUP_CASH, BOOK_GAP_CYCLES, 1'b1);
        send_signal(-STRONG_SIGNAL, TOPUP_QTY, TOPUP_QTY, 0, TOPUP_CASH, gap, 1'b0);
        filled += int'(hit_cooldown[bin]);
      end
    end

    // A dut_pairs buy made by each leg's pick, and one that the cooldown of PAIR_A stops
    for (int unsigned leg_b = 0; leg_b < 2; leg_b++) begin
      leg = (leg_b == 1) ? PAIR_B : PAIR_A;
      if (!hit_trigger[leg_b][OUTCOME_ISSUED]) begin
        missing++;
        send_pairs_order(-STRONG_SIGNAL, leg, 1'b1);
        filled += int'(hit_trigger[leg_b][OUTCOME_ISSUED]);
      end
      if (!hit_trigger[leg_b][OUTCOME_COOLDOWN]) begin
        missing++;
        send_pairs_order(-STRONG_SIGNAL, leg, 1'b1);
        send_pairs_order(-STRONG_SIGNAL, leg, 1'b0);
        filled += int'(hit_trigger[leg_b][OUTCOME_COOLDOWN]);
      end
    end

    // A dut_skew signal at THRESHOLD or one past it, from a short position whose lean rounds
    // down. dut_ema leans by the whole position, so its signal differs by the rest.
    position = -longint'(TOPUP_POSITION);
    for (int unsigned bin = AT_BUY_THRESHOLD; bin <= PAST_SELL_THRESHOLD; bin++) begin
      if (!hit_skew_round[bin]) begin
        missing++;
        signal = threshold_signal(threshold_e'(bin));
        signal = signal + position - floor_shift(position, SKEW_ENGINE_SHIFT);
        send_signal(signal, TOPUP_QTY, TOPUP_QTY, position, TOPUP_CASH, BOOK_GAP_CYCLES, 1'b1);
        filled += int'(hit_skew_round[bin]);
      end
    end

    // An order from a side quantity past 16 bits whose low half is below LOT_SIZE
    if (!hit_wide_qty) begin
      missing++;
      send_signal(-STRONG_SIGNAL, TOPUP_QTY, WIDE_UNSIGNED, 0, TOPUP_CASH, BOOK_GAP_CYCLES, 1'b1);
      filled += int'(hit_wide_qty);
    end

    // A dut_ema order from a short and from a long position past 16 bits. The position alone
    // makes the signal, so the quotes stay at the average.
    for (int unsigned sign = 0; sign < NUM_SIGNS; sign++) begin
      if (sign != 1 && !hit_wide_position[sign]) begin  // index 1 is flat, which has no bin
        missing++;
        position = (longint'(sign) - 1) * longint'(WIDE_UNSIGNED);
        send_signal(position, TOPUP_QTY, TOPUP_QTY, position, TOPUP_CASH, BOOK_GAP_CYCLES, 1'b1);
        filled += int'(hit_wide_position[sign]);
      end
    end

    // A mid far from the EMA average, then two buys back at the old average. Their signals
    // match the model only if the average moved by the whole distance.
    if (!hit_wide_move) begin
      missing++;
      prime_topup_asset();
      average = model_ema_avg[TOPUP_ASSET];
      send_signal(longint'(WIDE_UNSIGNED), TOPUP_QTY, TOPUP_QTY, 0, TOPUP_CASH, BOOK_GAP_CYCLES, 1'b1);
      for (int unsigned back = 0; back < 2; back++) begin
        signal = average - model_ema_avg[TOPUP_ASSET];
        send_signal(signal, TOPUP_QTY, TOPUP_QTY, 0, TOPUP_CASH, BOOK_GAP_CYCLES, 1'b1);
      end
      filled += int'(hit_wide_move);
    end

    // A pick whose bid and ask sum carries out of PRICE_W bits
    if (!hit_carry) begin
      missing++;
      level[TOPUP_ASSET] = longint'(LEVEL_MAX);
      send_level_quote(TOPUP_ASSET, BOOK_GAP_CYCLES);
      filled += int'(hit_carry);
    end

    // Each top-of-book shape at a leg pick
    for (int unsigned shape = SHAPE_TWO_SIDED; shape <= SHAPE_CROSSED; shape++) begin
      if (!hit_shape_leg[shape]) begin
        missing++;
        send_shape_quote(PAIR_A, shape_e'(shape), BOOK_GAP_CYCLES);
        filled += int'(hit_shape_leg[shape]);
      end
    end

    // A reset with a dut_ema order in flight, and one without
    for (int unsigned in_flight = 0; in_flight < 2; in_flight++) begin
      if (!hit_reset[in_flight]) begin
        missing++;
        delay = (in_flight == 1) ? 1 : ORDER_LATENCY_CYCLES + 1;
        send_signal(-STRONG_SIGNAL, TOPUP_QTY, TOPUP_QTY, 0, TOPUP_CASH, BOOK_GAP_CYCLES, 1'b1);
        reset_engines(delay);
        filled += int'(hit_reset[in_flight]);
      end
    end

    // The first leg pick after a reset, with PAIR_A quoted on both sides
    if (!hit_reprime) begin
      missing++;
      reset_engines(ORDER_LATENCY_CYCLES + 1);
      send_level_quote(PAIR_A, BOOK_GAP_CYCLES);
      filled += int'(hit_reprime);
    end

    // Each top-of-book shape at the first pick of an asset, after a reset if none is left
    for (int unsigned shape = SHAPE_TWO_SIDED; shape <= SHAPE_CROSSED; shape++) begin
      if (!hit_shape_priming[shape]) begin
        missing++;
        unprimed = unprimed_asset();
        if (unprimed < 0) begin
          reset_engines(ORDER_LATENCY_CYCLES + 1);
          unprimed = unprimed_asset();
        end
        send_shape_quote(unprimed, shape_e'(shape), BOOK_GAP_CYCLES);
        filled += int'(hit_shape_priming[shape]);
      end
    end

    // An order of each signal size class from dut_ema and dut_pairs
    for (int unsigned size = SIGNAL_HALF_BUY; size <= SIGNAL_FULL_SELL; size++) begin
      if (!hit_signal_size[ENGINE_EMA][size]) begin
        missing++;
        send_wide_ema(signal_size_e'(size));
        filled += int'(hit_signal_size[ENGINE_EMA][size]);
      end
      if (!hit_signal_size[ENGINE_PAIRS][size]) begin
        missing++;
        send_wide_pairs(signal_size_e'(size));
        filled += int'(hit_signal_size[ENGINE_PAIRS][size]);
      end
    end

    $display("\n  top-up: %0d bins empty after the random run, %0d of them filled",
             missing, filled);
  endtask

  // A leg pick MIN_GAP_CYCLES after a leg pick, on every seed. A PAIR_A pick at THRESHOLD orders
  // nothing and moves the pairs average. A PAIR_B pick then buys PAIR_A one past THRESHOLD, which
  // the average from before the PAIR_A pick would leave short of it, so M2 sees a stale average.
  task automatic send_spread_min_gap();
    longint      mid;
    bit          in_range;
    int          tries;
    int          gap;
    int unsigned predicted_before;  // dut_pairs orders the model predicted before the two picks

    // PAIR_B quotes its level, which primes the average if it is not yet
    level[PAIR_A] = TOPUP_LEVEL;
    level[PAIR_B] = TOPUP_LEVEL;
    send_level_quote(PAIR_B, BOOK_GAP_CYCLES);

    // Level quotes of PAIR_A pull the average in until the PAIR_A mid fits the price range
    mid      = pairs_mid(SIGNAL_THRESHOLD, PAIR_A);
    in_range = (mid >= longint'(LEVEL_MIN)) && (mid <= longint'(LEVEL_MAX));
    tries    = 0;
    while (!in_range && tries < MAX_TOPUP_TRIES) begin
      send_level_quote(PAIR_A, BOOK_GAP_CYCLES);
      mid      = pairs_mid(SIGNAL_THRESHOLD, PAIR_A);
      in_range = (mid >= longint'(LEVEL_MIN)) && (mid <= longint'(LEVEL_MAX));
      tries++;
    end
    if (!in_range) begin
      $fatal(1, "send_spread_min_gap: the pairs average did not come into range");
    end

    // The PAIR_A pick, after every cooldown of PAIR_A, with quantity on both sides
    predicted_before       = n_predicted[ENGINE_PAIRS];
    gap                    = past_cooldown(PAIR_A, BOOK_GAP_CYCLES);
    next_bid_price[PAIR_A] = PRICE_W'(mid);
    next_ask_price[PAIR_A] = PRICE_W'(mid + 1);
    next_bid_qty[PAIR_A]   = QTY_W'(TOPUP_QTY);
    next_ask_qty[PAIR_A]   = QTY_W'(TOPUP_QTY);
    next_timestamp[PAIR_A] = TIMESTAMP_W'(cycle);
    send_update(NUM_ASSETS'(1) << PAIR_A, gap, BUSY_NONE, 0, 0, 0, 1'b0, 0);

    // The PAIR_B pick MIN_GAP_CYCLES later, with cash for the buy
    mid                           = pairs_mid(-SIGNAL_THRESHOLD - 1, PAIR_B);
    next_bid_price[PAIR_B]        = PRICE_W'(mid);
    next_ask_price[PAIR_B]        = PRICE_W'(mid + 1);
    next_bid_qty[PAIR_B]          = QTY_W'(TOPUP_QTY);
    next_ask_qty[PAIR_B]          = QTY_W'(TOPUP_QTY);
    next_timestamp[PAIR_B]        = TIMESTAMP_W'(cycle);
    next_portfolio                = portfolio;
    next_portfolio.available_cash = TOPUP_CASH;
    send_update(NUM_ASSETS'(1) << PAIR_B, MIN_GAP_CYCLES, BUSY_NONE, 0, 0, 0, 1'b1,
                MIN_GAP_CYCLES);

    // The model must predict the one buy, or the sequence tests nothing
    if (n_predicted[ENGINE_PAIRS] != predicted_before + 1) begin
      $fatal(1, "send_spread_min_gap: the model predicted %0d dut_pairs orders, not 1",
             n_predicted[ENGINE_PAIRS] - predicted_before);
    end
  endtask

  // C1. One check per coverpoint and cross, passing at 100%
  task automatic cov_line(input string name, input real pct);
    check($sformatf("C1 coverage %-20s", name), pct >= 100.0, $sformatf("%5.1f%%", pct));
  endtask

  // The (covered, total) form of get_inst_coverage() crashes the xsim 2025.2 kernel
  task automatic report_coverage();
    real total;

    cov_line("cp_strobed",          cov_strobe.cp_strobed.get_inst_coverage());
    cov_line("cp_busy",             cov_strobe.cp_busy.get_inst_coverage());
    cov_line("x_strobed_busy",      cov_strobe.x_strobed_busy.get_inst_coverage());
    cov_line("cp_gap",              cov_strobe.cp_gap.get_inst_coverage());
    cov_line("cp_priming",          cov_strobe.cp_priming.get_inst_coverage());
    cov_line("cp_min_same_asset",   cov_strobe.cp_min_same_asset.get_inst_coverage());
    cov_line("cp_min_legs",         cov_strobe.cp_min_legs.get_inst_coverage());
    cov_line("cp_shape",            cov_pick.cp_shape.get_inst_coverage());
    cov_line("cp_priming_pick",     cov_pick.cp_priming_pick.get_inst_coverage());
    cov_line("cp_leg",              cov_pick.cp_leg.get_inst_coverage());
    cov_line("x_shape_priming",     cov_pick.x_shape_priming.get_inst_coverage());
    cov_line("x_shape_leg",         cov_pick.x_shape_leg.get_inst_coverage());
    cov_line("cp_carry",            cov_pick.cp_carry.get_inst_coverage());
    cov_line("cp_wide_move",        cov_pick.cp_wide_move.get_inst_coverage());
    cov_line("cp_reprime",          cov_pick.cp_reprime.get_inst_coverage());
    cov_line("cp_decision",         cov_decision.cp_decision.get_inst_coverage());
    cov_line("cp_position",         cov_decision.cp_position.get_inst_coverage());
    cov_line("x_decision_position", cov_decision.x_decision_position.get_inst_coverage());
    cov_line("cp_outcome",          cov_decision.cp_outcome.get_inst_coverage());
    cov_line("x_decision_outcome",  cov_decision.x_decision_outcome.get_inst_coverage());
    cov_line("cp_cap",              cov_decision.cp_cap.get_inst_coverage());
    cov_line("cp_cash",             cov_decision.cp_cash.get_inst_coverage());
    cov_line("cp_threshold",        cov_decision.cp_threshold.get_inst_coverage());
    cov_line("cp_engine",           cov_decision.cp_engine.get_inst_coverage());
    cov_line("cp_ema_signal",       cov_decision.cp_ema_signal.get_inst_coverage());
    cov_line("cp_pairs_signal",     cov_decision.cp_pairs_signal.get_inst_coverage());
    cov_line("cp_wide_position",    cov_decision.cp_wide_position.get_inst_coverage());
    cov_line("cp_wide_qty",         cov_decision.cp_wide_qty.get_inst_coverage());
    cov_line("cp_cooldown",         cov_decision.cp_cooldown.get_inst_coverage());
    cov_line("cp_trigger",          cov_decision.cp_trigger.get_inst_coverage());
    cov_line("x_trigger_outcome",   cov_decision.x_trigger_outcome.get_inst_coverage());
    cov_line("cp_skew_round",       cov_decision.cp_skew_round.get_inst_coverage());
    cov_line("cp_dropped",          cov_reset.cp_dropped.get_inst_coverage());
    total = cov_strobe.get_inst_coverage() + cov_pick.get_inst_coverage();
    total = total + cov_decision.get_inst_coverage() + cov_reset.get_inst_coverage();
    $display("  coverage total: %0.1f%%", total / NUM_COVERGROUPS);
  endtask

  // M3, M4 and K4 of each engine
  task automatic check_end();
    string name;
    string label;

    for (int unsigned engine = 0; engine < NUM_ENGINES; engine++) begin
      name  = engine_name(engine);
      label = $sformatf("M3 %s orders compared with the model", name);
      check_min(label, int'(n_compared[engine]), 1);
      label = $sformatf("M4 %s cycles with the depth port not at 0", name);
      check_int(label, int'(n_depth_bad[engine]), 0);
      label = $sformatf("K4 %s orders checked against the contract", name);
      check_min(label, int'(n_seen[engine]), 1);
    end
  endtask

  // What the run reached
  task automatic report_stimulus();
    string name;

    $display("\n  stimulus reached:");
    $display("    strobe cycles                  %0d", n_strobe_cycles);
    $display("    several assets strobed         %0d", n_several);
    $display("    book went idle as the strobe   %0d", n_busy[BUSY_ENDED]);
    $display("    strobed book busy              %0d, %0d with no pick",
             n_busy[BUSY_BLOCKED], n_no_pick);
    $display("    other book busy                %0d", n_busy[BUSY_OTHER]);
    $display("    mid-run resets                 %0d, %0d with an order in flight",
             n_resets, n_in_flight_resets);
    for (int unsigned engine = 0; engine < NUM_ENGINES; engine++) begin
      name = engine_name(engine);
      $display("    %-9s decisions %0d buy, %0d sell, %0d none", name,
               n_decision[engine][DECISION_BUY], n_decision[engine][DECISION_SELL],
               n_decision[engine][DECISION_NONE]);
      $display("    %-9s orders %0d, dropped for cooldown %0d, quantity %0d, cash %0d, several %0d",
               name, n_outcome[engine][OUTCOME_ISSUED],
               n_outcome[engine][OUTCOME_COOLDOWN], n_outcome[engine][OUTCOME_NO_QTY],
               n_outcome[engine][OUTCOME_NO_CASH], n_outcome[engine][OUTCOME_SEVERAL]);
      $display("    %-9s orders seen %0d, predicted %0d, compared %0d", name,
               n_seen[engine], n_predicted[engine], n_compared[engine]);
    end
  endtask

  // Draws the weights of this seed, prints them and hands them to the draw classes
  task automatic draw_knobs();
    if (knobs.randomize() == 0) begin
      $fatal(1, "knob_draw randomize() failed");
    end
    update_values.min_gap_weight    = knobs.min_gap_weight;
    update_values.long_gap_weight   = knobs.long_gap_weight;
    update_values.several_percent   = knobs.several_percent;
    update_values.new_state_percent = knobs.new_state_percent;
    update_values.mid_reset_weight  = knobs.mid_reset_weight;
    quote_values.jump_weight        = knobs.jump_weight;
    quote_values.bid_empty_weight   = knobs.bid_empty_weight;
    quote_values.ask_empty_weight   = knobs.ask_empty_weight;
    quote_values.crossed_weight     = knobs.crossed_weight;
    $display("   gap weights min %0d long %0d, several %0d%%, new state %0d%%, reset %0d/300",
             knobs.min_gap_weight, knobs.long_gap_weight, knobs.several_percent,
             knobs.new_state_percent, knobs.mid_reset_weight);
    $display("   jump weight %0d, empty bid %0d, empty ask %0d, crossed %0d",
             knobs.jump_weight, knobs.bid_empty_weight, knobs.ask_empty_weight,
             knobs.crossed_weight);
  endtask

  // Main
  initial begin
    plusarg_found = $value$plusargs("SEED=%d", SEED);
    plusarg_found = $value$plusargs("NUPD=%d", NUPD);
    process::self().srandom(SEED);  // seeds the random objects, which must be created after it
    knobs         = new();
    update_values = new();
    quote_values  = new();
    state_values  = new();
    level_values  = new();

    $display("\n==============================================================");
    $display(" Alpha engine constrained-random bench");
    $display("   seed = %0d, updates = %0d", SEED, NUPD);
    draw_knobs();
    $display("==============================================================");

    // Every book empty, a random price level per asset, no position, the chip's starting cash
    for (int unsigned asset = 0; asset < NUM_ASSETS; asset++) begin
      tob_bid_price[asset] = '0;
      tob_bid_qty[asset]   = '0;
      tob_ask_price[asset] = '0;
      tob_ask_qty[asset]   = '0;
      tob_timestamp[asset] = '0;
      draw_level(int'(asset));
    end
    tob_updated              = '0;
    book_busy                = '0;
    portfolio                = '0;
    portfolio.available_cash = INITIAL_CASH;

    // Reset the engines
    core_rst_n = 1'b0;
    repeat (RESET_CYCLES) @(negedge core_clk);
    core_rst_n = 1'b1;

    // Random updates, the top-up, the stale average sequence, then idle cycles so the last
    // orders are checked
    for (int unsigned update_count = 0; update_count < NUPD; update_count++) begin
      random_update();
    end
    topup();
    send_spread_min_gap();
    for (int unsigned idle = 0; idle < DRAIN_CYCLES; idle++) begin
      run_cycle('0, 1'b0);
    end

    report_stimulus();

    $display("\n  end of run:");
    check_end();
    if (fails_hidden > 0) begin
      $display("  %0d more failures were counted but not printed", fails_hidden);
    end

    $display("\n  coverage:");
    report_coverage();

    $display("\n==============================================================");
    $display("  alpha_engine_crv_tb : %0d checks, %0d failures", checks, errors);
    if (errors == 0) begin
      $display("  RESULT: ALL TESTS PASSED");
    end else begin
      $display("  RESULT: %0d FAILURE(S)  (reproduce with +SEED=%0d)", errors, SEED);
    end
    $display("==============================================================\n");
    $finish;
  end

  // Watchdog, scaled by the update count
  initial begin
    #1;  // the main block has read +NUPD by now
    repeat (NUPD * MAX_GAP_CYCLES + WATCHDOG_SPARE_CYCLES) @(negedge core_clk);
    $display("  [FAIL] watchdog timeout");
    $display("  alpha_engine_crv_tb : %0d checks, %0d failures", checks, errors + 1);
    $display("  RESULT: TIMEOUT");
    $finish;
  end

endmodule
