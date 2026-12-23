//==============================================================================
// risk_gateway_crv_tb
//
// Constrained-random bench of pre_trade_risk_gateway against a cycle model written from its
// header.
//
// Orders come back to back or after long idle stretches. Their quantity and value sit below,
// at and above the caps, and their tickers on and off a short blacklist. Between orders the
// bus keeps the last one, as alpha_engine_core drives it. Frames open and end good or bad as
// cut_through_parser drives them, tready drops for random stretches, and the kill switch is
// pressed, then cleared by a reset. A directed phase at the end builds the rare cases, so
// coverage never depends on the seed. The directed bench risk_gateway_tb covers the built
// refill period and the other blacklist sizes.
//
// The model steps once a cycle, because the token bucket depends on the cycle of every refill
// and refund. The bench compares at each falling edge and counts the mismatches of each kind.
//   C1  m_axis_tx_* equals the model's output register in every cycle either one is valid
//   C2  each order the TX generator takes is the model's next one, none extra or missing
//   C3  queue_drop equals the model's in every cycle, and the totals match
//   C4  no X on the outputs while valid, which only xsim can show
//   C5  every coverage bin was hit
//   C6  the bench compared orders, and a long random phase reached the common cases alone
//   C7  corrupt_drop_count equals the model's count of bad-frame and late drops
//
// Clock is core_clk. A run of the default +NORD takes about 210,000 cycles, most of them idle.
// +SEED seeds the run and +NORD sets the number of random orders. The bench prints both.
// Each seed also draws some of the stimulus weights, the knobs, and the bench prints them.
//   python verif/run_tb.py --sim verilator risk_gateway_crv +SEED=12345
// See TODO.md, "PCIe register file and OUCH ingress".
//==============================================================================

`timescale 1ns/1ps

module risk_gateway_crv_tb
  import ct_pkg::*;
  import ct_tb_pkg::*;
;

  // Knobs, overridable from the command line
  int unsigned SEED = 32'hC0FFEE05;  // random seed
  int unsigned NORD = 3000;          // random orders
  int plusarg_found;  // return of $value$plusargs, which the bench does not need

  // Parameters of the DUT, as built except RATE_PERIOD and the blacklist
  localparam int MAX_QTY       = 10_000;     // max shares per order
  localparam int MAX_ORDER_VAL = 1_000_000;  // max price times quantity
  localparam int RATE_TOKENS   = 16;         // token bucket depth
  localparam int RATE_PERIOD   = 50;         // short, so the bucket empties and refills often
  localparam int BLACKLIST_N   = 3;          // entries in use

  // The entries past BLACKLIST_N are filled too, so a compare that used them would show
  localparam int                  BLACKLIST_SIZE             = 8;  // entries of BLACKLIST
  localparam logic [TICKER_W-1:0] BLACKLIST [BLACKLIST_SIZE] = '{"TSLA    ", "GME     ",
                                                                 "AMC     ", "IBM     ",
                                                                 "INTC    ", '0, '0, '0};

  // Tickers that are never on the list
  localparam int                  CLEAN_COUNT                 = 4;  // entries of CLEAN_TICKERS
  localparam logic [TICKER_W-1:0] CLEAN_TICKERS [CLEAN_COUNT] = '{"AAPL    ", "MSFT    ",
                                                                  "AMZN    ", "NVDA    "};

  // Sizes of the gateway. An order sent in cycle c is pushed in cycle c + PIPE_STAGES.
  localparam int PIPE_STAGES = 4;  // stages [0] to [3]
  localparam int QUEUE_DEPTH = 8;  // entries of the order queue

  // Widths of the value of an order
  localparam int VALUE_W     = PRICE_W + QTY_W;            // price times quantity, full width
  localparam int VALUE_CAP_W = $clog2(MAX_ORDER_VAL + 1);  // bits MAX_ORDER_VAL needs

  // Resets and the directed phase
  localparam int          RESET_CYCLES = 3;              // cycles rst_n is low
  localparam int          HELD_ORDERS  = 3;              // orders held or queued at once
  localparam int          PASS_QTY     = 100;            // quantity of an order that passes
  localparam int          PASS_PRICE   = 100;            // price of an order that passes
  localparam int unsigned WIDE_QTY     = 32'h0001_0000;  // over the cap, its low half 0
  localparam int unsigned TOP_BIT_QTY  = 32'h8000_0000;  // over the cap, only the top bit set

  // Idle cycles before a random order, by spacing class
  localparam int SHORT_GAP_MAX = 4;                          // longest short gap
  localparam int LONG_GAP_MAX  = 8 * RATE_PERIOD;            // longest long gap
  localparam int IDLE_GAP_MIN  = RATE_TOKENS * RATE_PERIOD;  // refills an empty bucket
  localparam int IDLE_GAP_MAX  = 2 * IDLE_GAP_MIN;           // longest idle gap

  // Orders of a burst
  localparam int BURST_MIN = 8;   // fewest orders of a burst
  localparam int BURST_MAX = 40;  // most, more than a full bucket

  // Random sizes
  localparam int unsigned PRICE_SPAN        = 2_000_000_000;  // spread of a price no cap holds back
  localparam int          HIGH_WORD_QTY_MIN = 2;              // one share has no high-word price

  // Kill and reset events of the random phase
  localparam int          EVENT_DELAY_MAX  = 8;              // most cycles to the kill or the reset
  localparam int          EVENT_LEN_MAX    = 6;              // most cycles the kill or reset lasts
  localparam int          EVENT_ORDERS_MAX = 20;             // most orders from a kill to its reset
  localparam int unsigned NEVER            = 32'hFFFF_FFFF;  // a cycle number that never comes
  localparam int          NOT_PLANNED      = -1;             // orders_to_reset when no reset waits

  // Stretches of the parser model and the TX generator model, in cycles
  localparam int FRAME_GAP_SHORT  = 3;    // longest short gap between frames, 0 opens at once
  localparam int FRAME_GAP_MEDIUM = 60;   // longest medium gap
  localparam int FRAME_GAP_LONG   = 600;  // longest long gap
  localparam int FRAME_LEN_SHORT  = 8;    // longest short frame
  localparam int FRAME_LEN_MEDIUM = 60;   // longest medium frame
  localparam int FRAME_LEN_LONG   = 300;  // longest long frame
  localparam int READY_LEN_MAX    = 50;   // longest stretch with tready high
  localparam int BUSY_LEN_SHORT   = 3;    // longest short stretch with tready low
  localparam int BUSY_LEN_MEDIUM  = 20;   // longest medium stretch
  localparam int BUSY_LEN_LONG    = 150;  // longest long stretch

  // Shares of those stretches, in percent
  localparam int PERCENT             = 100;  // the whole
  localparam int FRAME_SHORT_PERCENT = 30;   // frames and gaps that are short
  localparam int FRAME_LONG_PERCENT  = 20;   // frames and gaps that are long

  // Sizes and limits of the bench
  localparam int  COVERGROUPS            = 4;        // covergroups in the coverage total
  localparam int  MAX_PRINTED_MISMATCHES = 20;       // mismatches printed, the rest only counted
  localparam int  DRAIN_LIMIT            = 5000;     // cycles the end of the random phase may take
  localparam int  RANDOM_CHECK_MIN       = 3000;     // fewest random orders for the C6 random checks
  localparam int  RANDOM_PASS_PERCENT    = 10;       // random orders that must pass, in percent
  localparam int  WATCHDOG_PER_ORDER     = 2000;     // watchdog cycles per random order
  localparam int  WATCHDOG_BASE          = 200_000;  // watchdog cycles for the directed phase

  // Spacing class before an order
  typedef enum int {
    GAP_BACK_TO_BACK,  // no idle cycle
    GAP_SHORT,         // a few idle cycles
    GAP_MEDIUM,        // up to one refill period
    GAP_LONG,          // a few refill periods
    GAP_IDLE           // long enough to refill an empty bucket
  } gap_e;

  // Quantity and price of an order, against MAX_QTY and MAX_ORDER_VAL
  typedef enum int {
    SIZE_SMALL,           // under both caps
    SIZE_QTY_AT,          // quantity exactly MAX_QTY
    SIZE_QTY_OVER,        // quantity above MAX_QTY at any length, value under the cap
    SIZE_VALUE_AT,        // price times quantity exactly MAX_ORDER_VAL
    SIZE_VALUE_ONE_OVER,  // price times quantity one above MAX_ORDER_VAL
    SIZE_VALUE_OVER,      // price times quantity above MAX_ORDER_VAL at any length
    SIZE_VALUE_HIGH_WORD  // price times quantity just over 2 to the PRICE_W
  } size_e;

  // Ticker of an order, against the blacklist
  typedef enum int {
    TICKER_CLEAN,   // never on the list
    TICKER_LISTED,  // an entry in use
    TICKER_NEAR,    // one bit away from an entry in use
    TICKER_UNUSED   // an entry past BLACKLIST_N, so not on the list
  } ticker_e;

  // What follows an order in the random phase
  typedef enum int {
    AFTER_NONE,   // nothing
    AFTER_BURST,  // the next orders come back to back
    AFTER_KILL,   // the kill switch is pressed, and a reset follows a few orders later
    AFTER_RESET   // a reset
  } after_e;

  // What became of an order
  typedef enum int {
    FATE_PASSED,      // taken by the TX generator
    FATE_MAX_QTY,     // quantity above MAX_QTY
    FATE_MAX_VALUE,   // price times quantity above MAX_ORDER_VAL
    FATE_BLACKLIST,   // ticker on the blacklist
    FATE_RATE_LIMIT,  // no token in the bucket
    FATE_KILL,        // stopped or cleared by the kill switch
    FATE_QUEUE_FULL,  // approved, but the queue was full
    FATE_BAD_FRAME,   // held for a frame that ended bad, or pushed in its verdict cycle
    FATE_LATE         // pushed after a bad verdict, before the next frame opened
  } fate_e;

  // Frame state an approved order meets at stage [3]
  typedef enum int {
    PUSH_NO_FRAME,              // no frame open, the last verdict good
    PUSH_HELD,                  // a frame is open, the order waits for its verdict
    PUSH_FIRST_OPEN,            // the first open cycle after a bad verdict
    PUSH_GOOD_CYCLE,            // the frame_good cycle
    PUSH_GOOD_AFTER_BAD,        // the frame_good cycle of a frame that followed a bad one
    PUSH_GOOD_SHORT_AFTER_BAD,  // the same, for a frame open one cycle only
    PUSH_BAD_CYCLE,             // the frame_bad cycle
    PUSH_LATE                   // after a bad verdict, no frame open since
  } push_e;

  // Rare cases of the bucket, the queue and the kill switch
  typedef enum int {
    EVENT_BAD_HELD,       // frame_bad dropped held orders
    EVENT_GOOD_HELD,      // frame_good released held orders
    EVENT_REFUND_CHECK,   // a check other than the rate limit gave a token back
    EVENT_REFUND_QUEUE,   // a full queue gave a token back
    EVENT_REFUND_BAD,     // a bad frame gave tokens back
    EVENT_REFUND_FLUSH,   // a queue refund as large as the queue or larger
    EVENT_TOKEN_REFILL,   // an order found the bucket empty and took the refill of its cycle
    EVENT_TOKEN_REFUND,   // an order found the bucket empty and took the check refund of its cycle
    EVENT_TWO_ADDS,       // a refill and a check refund in one cycle
    EVENT_CAPPED_TAKE,    // an order took a token as the adds of its edge went past RATE_TOKENS
    EVENT_SLOW_REFUND,    // an order was rate limited while a queue refund was on its way
    EVENT_FULL_AT_POP,    // an order met a full queue in the cycle the output took its head
    EVENT_KILL_QUEUED,    // the kill cleared orders from the queue or the output
    EVENT_KILL_TAKE,      // the TX generator took an order in the first cycle of a kill
    EVENT_KILL_IN_RESET,  // the kill switch was pressed while rst_n was low
    EVENT_KILL_AT_RISE,   // the kill switch was pressed in the first cycle after reset
    EVENT_QTY_ALONE,      // only the quantity cap stopped an order
    EVENT_BUS_HELD_FAIL,  // an idle cycle held an order on the bus that fails a check
    EVENT_BACKPRESSURE    // the output held an order while tready was low
  } event_e;

  // Quantity of an arriving order, against MAX_QTY
  typedef enum int {
    QTY_ZERO,    // no shares
    QTY_UNDER,   // below the cap
    QTY_AT,      // the cap
    QTY_OVER,    // above the cap
    QTY_TOP_BIT  // above the cap with the top bit set
  } qty_e;

  // Price times quantity of an arriving order, against MAX_ORDER_VAL
  typedef enum int {
    VALUE_UNDER,           // below the cap
    VALUE_AT,              // the cap
    VALUE_ONE_OVER,        // one above the cap
    VALUE_FIRST_BIT_OVER,  // above the cap, with bit VALUE_CAP_W the highest set
    VALUE_FAR_OVER,        // further above the cap
    VALUE_HIGH_WORD        // above the cap, with the low PRICE_W bits at or below it
  } value_e;

  // Phase of the parser model
  typedef enum int {
    FRAME_IDLE,  // no frame open
    FRAME_OPEN   // a frame is open, its verdict ends it
  } frame_e;

  // One order inside the model
  typedef struct {
    trade_t      trade;         // as sent
    logic        user;          // tuser, 1 for a buy
    int unsigned id;            // order number, for messages
    bit          rate_limited;  // found no token when it arrived
    bit          over_qty;      // quantity above MAX_QTY
    bit          over_value;    // price times quantity above MAX_ORDER_VAL
    bit          listed;        // ticker on the blacklist
  } order_t;

  // The inputs of one cycle, sampled by the DUT at the next rising edge
  typedef struct {
    logic        rst_n;
    logic        order_valid;  // s_axis_order_tvalid
    trade_t      trade;        // s_axis_order_tdata
    logic        user;         // s_axis_order_tuser
    int unsigned id;           // order number, kept by the model
    logic        kill;         // hw_kill_switch
    logic        frame_open;
    logic        frame_good;
    logic        frame_bad;
    logic        tready;       // m_axis_tx_tready
  } cycle_inputs_t;

  // The stimulus weights of one seed. order_kind takes its own as plain members, as xsim
  // ignores a dist weight when its variable is in another constraint.
  class knob_draw;
    rand int unsigned back_to_back_weight;  // orders with no idle cycle before them
    rand int unsigned long_gap_weight;      // orders after a long gap
    rand int unsigned small_size_weight;    // orders under both caps
    rand int unsigned listed_weight;        // orders for a blacklisted ticker
    rand int unsigned kill_weight;          // orders followed by a kill
    rand int unsigned reset_weight;         // orders followed by a reset
    rand int unsigned bad_frame_percent;    // frames that end bad
    rand int unsigned busy_short_percent;   // busy stretches that are short
    rand int unsigned busy_long_percent;    // busy stretches that are long

    // inside is not picked evenly by the Verilator solver, so dist gives each value one weight.
    // Each knob has its own constraint, as xsim drops a dist weight otherwise.
    constraint c_back_to_back_weight { back_to_back_weight dist { [20:45] :/ 1 }; }
    constraint c_long_gap_weight     { long_gap_weight     dist { [8:20] :/ 1 }; }
    constraint c_small_size_weight   { small_size_weight   dist { [45:70] :/ 1 }; }
    constraint c_listed_weight       { listed_weight       dist { [5:20] :/ 1 }; }
    constraint c_kill_weight         { kill_weight         dist { [2:6] :/ 1 }; }
    constraint c_reset_weight        { reset_weight        dist { [2:6] :/ 1 }; }
    constraint c_bad_frame_percent   { bad_frame_percent   dist { [15:45] :/ 1 }; }
    constraint c_busy_short_percent  { busy_short_percent  dist { [45:70] :/ 1 }; }
    constraint c_busy_long_percent   { busy_long_percent   dist { [5:20] :/ 1 }; }
  endclass

  // Weighted choices only. Nothing else may constrain these variables. They are apart from
  // order_body because xsim ignores a dist weight when its variable is in any other constraint.
  class order_kind;
    rand gap_e    gap_kind;
    rand size_e   size_kind;
    rand ticker_e ticker_kind;
    rand after_e  after;
    rand bit      buy;  // tuser

    // Weights of this seed, from knob_draw
    int unsigned back_to_back_weight;
    int unsigned long_gap_weight;
    int unsigned small_size_weight;
    int unsigned listed_weight;
    int unsigned kill_weight;
    int unsigned reset_weight;

    constraint c_gap    { gap_kind dist { GAP_BACK_TO_BACK := back_to_back_weight,
                                          GAP_SHORT := 25, GAP_MEDIUM := 25,
                                          GAP_LONG := long_gap_weight, GAP_IDLE := 5 }; }
    constraint c_size   { size_kind dist { SIZE_SMALL := small_size_weight, SIZE_QTY_AT := 5,
                                           SIZE_QTY_OVER := 10, SIZE_VALUE_AT := 5,
                                           SIZE_VALUE_ONE_OVER := 5, SIZE_VALUE_OVER := 15,
                                           SIZE_VALUE_HIGH_WORD := 3 }; }
    constraint c_ticker { ticker_kind dist { TICKER_CLEAN := 70, TICKER_LISTED := listed_weight,
                                             TICKER_NEAR := 10, TICKER_UNUSED := 5 }; }
    constraint c_after  { after dist { AFTER_NONE := 970, AFTER_BURST := 25,
                                       AFTER_KILL := kill_weight, AFTER_RESET := reset_weight }; }
  endclass

  // Fields drawn after order_kind. gap_kind and size_kind are set before randomize().
  class order_body;
    gap_e  gap_kind;   // spacing class taken from order_kind
    size_e size_kind;  // size class taken from order_kind

    rand int unsigned            gap;           // idle cycles before the order
    rand int unsigned            qty;           // quantity, or the bound of a divisor search
    rand int unsigned            qty_shift;     // spreads an over-cap quantity over every length
    rand int unsigned            price_pick;    // made into a price by the size class
    rand int unsigned            price_shift;   // spreads a far-over price over every length
    rand int unsigned            ticker_pick;   // picks a ticker of the ticker class
    rand logic [TIMESTAMP_W-1:0] stamp;         // timestamp field
    rand int unsigned            burst_len;     // orders of a burst
    rand int unsigned            event_delay;   // cycles from the order to a kill or a reset
    rand int unsigned            event_len;     // cycles the kill is pressed or rst_n is low
    rand int unsigned            event_orders;  // orders sent between a kill and its reset

    constraint c_gap   { (gap_kind == GAP_BACK_TO_BACK) -> gap == 0;
                         (gap_kind == GAP_SHORT)  -> gap inside {[1:SHORT_GAP_MAX]};
                         (gap_kind == GAP_MEDIUM) -> gap inside {[SHORT_GAP_MAX+1:RATE_PERIOD]};
                         (gap_kind == GAP_LONG)   -> gap inside {[RATE_PERIOD+1:LONG_GAP_MAX]};
                         (gap_kind == GAP_IDLE)   -> gap inside {[IDLE_GAP_MIN:IDLE_GAP_MAX]}; }
    constraint c_qty   { (size_kind != SIZE_QTY_OVER) -> qty inside {[1:MAX_QTY]};
                         (size_kind == SIZE_VALUE_HIGH_WORD) -> qty >= HIGH_WORD_QTY_MIN; }
    constraint c_shift { qty_shift < QTY_W;
                         price_shift < PRICE_W; }
    constraint c_burst { burst_len inside {[BURST_MIN:BURST_MAX]}; }
    constraint c_event { event_delay <= EVENT_DELAY_MAX;
                         event_len inside {[1:EVENT_LEN_MAX]};
                         event_orders inside {[1:EVENT_ORDERS_MAX]}; }
  endclass

  // Cycle model of the gateway, written from its header. step() takes the inputs of one cycle
  // and moves every register to the next cycle. The bench reads what the step did afterwards.
  class gateway_model;
    // Registers, as seen during the current cycle
    order_t      stage [PIPE_STAGES];        // the check pipeline, the last stage decides
    bit          stage_valid [PIPE_STAGES];
    bit          kill_latched;               // hw_kill_switch was seen, until reset
    bit          reset_last;                 // rst_n was low in the last cycle
    int          tokens;                     // the token bucket
    int          period_count;               // cycles into the refill period
    bit          refill_now;                 // the refill pulse of this cycle
    int          queue_refund;               // queue drops of the last edge, refunded at the next
    order_t      queue [$];                  // the order queue, oldest first
    int          confirmed;                  // entries at its head that may leave
    bit          last_bad;                   // last verdict bad, and no frame opened since
    bit          previous_verdict_bad;       // the verdict before the current frame, for coverage
    int          open_run;                   // cycles frame_open was high in a row, for coverage
    bit          out_valid;                  // m_axis_tx_tvalid
    order_t      out_order;                  // m_axis_tx_tdata and m_axis_tx_tuser
    int          out_wait;                   // cycles the output has waited for tready
    bit          drop_now;                   // queue_drop
    int          bad_pending;                // bad_q, the bad-frame drops of the last edge
    int unsigned bad_total;                  // corrupt_drop_count

    // What the last step did
    bit          took;            // the TX generator took out_order at the edge
    order_t      took_order;
    bit          arrived;         // an order arrived
    int          arrival_tokens;  // the bucket it found
    bit          pushed;          // an approved order reached the queue
    int          push_depth;      // queue entries it found
    push_e       push_context;    // frame state it found
    fate_e       fates [$];       // fates decided in the step
    event_e      events [$];      // events of the step

    // Orders a reset threw away, over the run
    int unsigned lost_to_reset;

    function new();
      reset();
      lost_to_reset = 0;
    endfunction

    // The state rst_n leaves
    function void reset();
      for (int unsigned stage_idx = 0; stage_idx < PIPE_STAGES; stage_idx++) begin
        stage_valid[stage_idx] = 1'b0;
      end
      kill_latched         = 1'b0;
      reset_last           = 1'b1;
      tokens               = RATE_TOKENS;
      period_count         = 0;
      refill_now           = 1'b0;
      queue_refund         = 0;
      queue.delete();
      confirmed            = 0;
      last_bad             = 1'b0;
      previous_verdict_bad = 1'b0;
      open_run             = 0;
      out_valid            = 1'b0;
      out_wait             = 0;
      drop_now             = 1'b0;
      bad_pending          = 0;
      bad_total            = 0;
    endfunction

    // Price times quantity, full width
    static function logic [VALUE_W-1:0] value_of(input trade_t trade);
      return VALUE_W'(trade.price) * VALUE_W'(trade.quantity);
    endfunction

    // An entry in use matches the ticker
    function bit on_blacklist(input logic [TICKER_W-1:0] ticker);
      for (int unsigned entry = 0; entry < BLACKLIST_N; entry++) begin
        if (ticker == BLACKLIST[entry]) begin
          return 1'b1;
        end
      end
      return 1'b0;
    endfunction

    // An arriving order with the results of its checks, taken from its fields
    function order_t arrival(input cycle_inputs_t inputs, input bit rate_limited);
      order_t order;
      order.trade        = inputs.trade;
      order.user         = inputs.user;
      order.id           = inputs.id;
      order.rate_limited = rate_limited;
      order.over_qty     = (inputs.trade.quantity > QTY_W'(MAX_QTY));
      order.over_value   = (value_of(inputs.trade) > VALUE_W'(MAX_ORDER_VAL));
      order.listed       = on_blacklist(inputs.trade.ticker);
      return order;
    endfunction

    // Orders in the pipeline, the queue and the output register
    function int orders_inside();
      int count;
      count = queue.size() + int'(out_valid);
      for (int unsigned stage_idx = 0; stage_idx < PIPE_STAGES; stage_idx++) begin
        count += int'(stage_valid[stage_idx]);
      end
      return count;
    endfunction

    // No order inside and no token on its way to the bucket
    function bit is_idle();
      return (orders_inside() == 0) && (queue_refund == 0) && !drop_now;
    endfunction

    // Cycles from the coming cycle to the next refill pulse, 0 when the pulse is in it
    function int cycles_to_refill();
      return refill_now ? 0 : RATE_PERIOD - period_count;
    endfunction

    // The frame state an approved order meets
    function push_e push_context_of(input cycle_inputs_t inputs);
      if (inputs.frame_bad) begin
        return PUSH_BAD_CYCLE;
      end
      if (inputs.frame_good && previous_verdict_bad && open_run == 1) begin
        return PUSH_GOOD_SHORT_AFTER_BAD;
      end
      if (inputs.frame_good) begin
        return previous_verdict_bad ? PUSH_GOOD_AFTER_BAD : PUSH_GOOD_CYCLE;
      end
      if (inputs.frame_open) begin
        return last_bad ? PUSH_FIRST_OPEN : PUSH_HELD;
      end
      return last_bad ? PUSH_LATE : PUSH_NO_FRAME;
    endfunction

    // Why stage [3] stops an order. One reason is named when several apply.
    function fate_e stop_reason(input order_t order);
      if (order.rate_limited) begin
        return FATE_RATE_LIMIT;
      end
      if (kill_latched) begin
        return FATE_KILL;
      end
      if (order.over_qty) begin
        return FATE_MAX_QTY;
      end
      if (order.over_value) begin
        return FATE_MAX_VALUE;
      end
      return FATE_BLACKLIST;
    endfunction

    // The kill empties the queue and the output register at the first edge it is latched.
    // An order the TX generator takes at that edge still leaves.
    function void clear_for_kill(input cycle_inputs_t inputs);
      int cleared;  // orders thrown away
      cleared = queue.size() + int'(out_valid && !inputs.tready);
      for (int unsigned order_idx = 0; order_idx < cleared; order_idx++) begin
        fates.push_back(FATE_KILL);
      end
      if (cleared > 0) begin
        events.push_back(EVENT_KILL_QUEUED);
      end
      if (took) begin
        events.push_back(EVENT_KILL_TAKE);
      end
      queue.delete();
      confirmed    = 0;
      queue_refund = 0;
      bad_pending  = 0;
      drop_now     = 1'b0;
      out_valid    = 1'b0;
      out_wait     = 0;
    endfunction

    // One edge of the output register and the order queue with its frame hold. order is the
    // one at stage [3], approved when it passed every check.
    function void move_queue(input cycle_inputs_t inputs, input bit approved, input order_t order);
      int queue_size;  // entries at the start of the cycle
      int held;        // entries waiting for a verdict
      bit queue_full;
      bit popped;      // the output register took the head of the queue
      bit stored;      // the approved order stays in the queue
      int bad_count;   // orders dropped for a bad frame, refunded at the next edge

      queue_size = queue.size();
      held       = queue_size - confirmed;
      queue_full = (queue_size == QUEUE_DEPTH);

      // The output register loads the oldest confirmed order when it is empty or being taken
      popped = 1'b0;
      if (!out_valid || inputs.tready) begin
        out_valid = (confirmed > 0);
        out_wait  = 0;
        if (confirmed > 0) begin
          out_order = queue.pop_front();
          confirmed--;
          popped = 1'b1;
        end
      end else begin
        if (out_wait == 0) begin
          events.push_back(EVENT_BACKPRESSURE);
        end
        out_wait++;
      end

      // The approved order goes into the queue, unless the queue is full or its frame is bad
      stored    = 1'b0;
      bad_count = inputs.frame_bad ? held : 0;
      if (approved) begin
        pushed       = 1'b1;
        push_depth   = queue_size;
        push_context = push_context_of(inputs);
        if (queue_full) begin
          fates.push_back(FATE_QUEUE_FULL);
          events.push_back(EVENT_REFUND_QUEUE);
          if (popped) begin
            events.push_back(EVENT_FULL_AT_POP);
          end
        end else if (inputs.frame_bad) begin
          fates.push_back(FATE_BAD_FRAME);
          bad_count++;
        end else if (!inputs.frame_open && last_bad) begin
          fates.push_back(FATE_LATE);
          bad_count++;
        end else begin
          stored = 1'b1;
        end
      end

      // frame_bad drops every held order, the newest are at the tail
      if (inputs.frame_bad) begin
        for (int unsigned order_idx = 0; order_idx < held; order_idx++) begin
          void'(queue.pop_back());
          fates.push_back(FATE_BAD_FRAME);
        end
      end

      // A stored order may leave at once when no frame is open and nothing waits for a verdict
      if (stored) begin
        queue.push_back(order);
        if (!inputs.frame_open && held == 0) begin
          confirmed++;
        end
      end

      // frame_good frees every held order and the one stored in its cycle
      if (inputs.frame_good) begin
        confirmed = queue.size();
      end

      // Verdicts and refunds, for coverage
      if (inputs.frame_bad && held > 0) begin
        events.push_back(EVENT_BAD_HELD);
      end
      if (inputs.frame_good && held > 0) begin
        events.push_back(EVENT_GOOD_HELD);
      end
      if (bad_count > 0) begin
        events.push_back(EVENT_REFUND_BAD);
      end

      // Drops of this edge are refunded at the next one, where the bad-frame ones are also
      // counted. queue_drop is a register too.
      queue_refund = bad_count + int'(approved && queue_full);
      bad_pending  = bad_count;
      drop_now     = approved && queue_full;

      // A refund as large as the queue needs the top bit of the refund count, for coverage
      if (queue_refund >= QUEUE_DEPTH) begin
        events.push_back(EVENT_REFUND_FLUSH);
      end

      // last_bad follows the verdicts and clears when a frame opens
      if (inputs.frame_bad) begin
        last_bad = 1'b1;
      end else if (inputs.frame_good || inputs.frame_open) begin
        last_bad = 1'b0;
      end
      if (inputs.frame_good || inputs.frame_bad) begin
        previous_verdict_bad = inputs.frame_bad;
      end
    endfunction

    // One cycle. The inputs are those the DUT samples at the next rising edge.
    function void step(input cycle_inputs_t inputs);
      order_t at_last_stage;  // the order at stage [3]
      order_t on_bus;         // the order the bus holds in an idle cycle
      bit     holds_token;    // a valid order at stage [3] that took a token on arrival
      bit     failed_check;   // it breaks max quantity, max value or the blacklist
      bit     qty_alone;      // it breaks max quantity and nothing else
      bit     stopped;        // a check other than the rate limit stops it
      bit     check_refund;   // so its token comes back in this cycle
      bit     approved;       // it passed every check
      bit     has_token;      // the arriving order finds a token
      int     gained;         // tokens added at the edge
      int     next_tokens;

      took    = 1'b0;
      arrived = 1'b0;
      pushed  = 1'b0;
      fates.delete();
      events.delete();

      // The TX generator takes the output at the edge, whatever else happens there
      if (out_valid && inputs.tready) begin
        took       = 1'b1;
        took_order = out_order;
        fates.push_back(FATE_PASSED);
      end

      // rst_n clears every register and leaves the kill switch unlatched
      if (!inputs.rst_n) begin
        if (inputs.kill) begin
          events.push_back(EVENT_KILL_IN_RESET);
        end
        lost_to_reset += orders_inside() - int'(took);
        reset();
        return;
      end

      // A kill pressed as rst_n rises is latched, for coverage
      if (reset_last && inputs.kill) begin
        events.push_back(EVENT_KILL_AT_RISE);
      end
      reset_last = 1'b0;

      // corrupt_drop_count adds the bad-frame drops of the last edge
      bad_total += bad_pending;

      // Stage [3]. The rate limit was decided on arrival. The other checks and the kill
      // switch are decided now.
      at_last_stage = stage[PIPE_STAGES-1];
      holds_token   = stage_valid[PIPE_STAGES-1] && !at_last_stage.rate_limited;
      failed_check  = at_last_stage.over_qty || at_last_stage.over_value || at_last_stage.listed;
      qty_alone     = at_last_stage.over_qty && !at_last_stage.over_value && !at_last_stage.listed;
      stopped       = failed_check || kill_latched;
      check_refund  = holds_token && stopped;
      approved      = holds_token && !stopped;
      if (stage_valid[PIPE_STAGES-1] && !approved) begin
        fates.push_back(stop_reason(at_last_stage));
      end
      if (check_refund) begin
        events.push_back(EVENT_REFUND_CHECK);
      end
      if (check_refund && refill_now) begin
        events.push_back(EVENT_TWO_ADDS);
      end
      if (holds_token && !kill_latched && qty_alone) begin
        events.push_back(EVENT_QTY_ALONE);
      end

      // Stage [0]. An order finds a token in the bucket, or in a refill or check refund of
      // this cycle. A queue refund reaches the bucket one edge too late for it.
      has_token = (tokens > 0) || refill_now || check_refund;
      if (inputs.order_valid) begin
        arrived        = 1'b1;
        arrival_tokens = tokens;
        if (tokens == 0 && refill_now) begin
          events.push_back(EVENT_TOKEN_REFILL);
        end else if (tokens == 0 && check_refund) begin
          events.push_back(EVENT_TOKEN_REFUND);
        end else if (!has_token && queue_refund > 0) begin
          events.push_back(EVENT_SLOW_REFUND);
        end
      end

      // An idle cycle whose bus holds an order that fails a check, for coverage. Its empty
      // slot must give no token back.
      if (!inputs.order_valid && !kill_latched) begin
        on_bus = arrival(inputs, 1'b0);
        if (on_bus.listed || on_bus.over_value) begin
          events.push_back(EVENT_BUS_HELD_FAIL);
        end
      end

      // Every add of the edge lands together, the arriving order takes its token, and the
      // sum is capped at RATE_TOKENS
      gained      = int'(refill_now) + int'(check_refund) + queue_refund;
      next_tokens = tokens + gained - int'(inputs.order_valid && has_token);
      tokens      = (next_tokens > RATE_TOKENS) ? RATE_TOKENS : next_tokens;

      // A take in an edge the cap cut short, where capping before the take would lose a token
      if (inputs.order_valid && has_token && next_tokens >= RATE_TOKENS) begin
        events.push_back(EVENT_CAPPED_TAKE);
      end

      // One refill pulse every RATE_PERIOD cycles, counted from reset
      refill_now   = (period_count == RATE_PERIOD - 1);
      period_count = refill_now ? 0 : period_count + 1;

      if (kill_latched) begin
        clear_for_kill(inputs);
      end else begin
        move_queue(inputs, approved, at_last_stage);
      end

      // The kill latch, set by the input until reset
      kill_latched = kill_latched || inputs.kill;

      // Cycles frame_open has been high in a row, for coverage
      open_run = inputs.frame_open ? open_run + 1 : 0;

      // The pipeline moves one stage and the arriving order enters stage [0]
      for (int unsigned stage_idx = PIPE_STAGES - 1; stage_idx > 0; stage_idx--) begin
        stage[stage_idx]       = stage[stage_idx-1];
        stage_valid[stage_idx] = stage_valid[stage_idx-1];
      end
      stage_valid[0] = inputs.order_valid;
      if (inputs.order_valid) begin
        stage[0] = arrival(inputs, !has_token);
      end
    endfunction
  endclass

  // Clock and reset
  logic core_clk;
  logic rst_n;

  initial core_clk = 1'b0;
  always #(CORE_PERIOD_NS/2.0) core_clk = ~core_clk;

  // DUT
  logic [TRADE_W-1:0] s_axis_order_tdata;
  logic               s_axis_order_tuser;
  logic               s_axis_order_tvalid;
  logic               hw_kill_switch;
  logic               frame_open;
  logic               frame_good;
  logic               frame_bad;
  logic [TRADE_W-1:0] m_axis_tx_tdata;
  logic               m_axis_tx_tuser;
  logic               m_axis_tx_tvalid;
  logic               m_axis_tx_tready;
  logic               queue_drop;

  pre_trade_risk_gateway #(
    .MAX_QTY       (MAX_QTY),
    .MAX_ORDER_VAL (MAX_ORDER_VAL),
    .RATE_TOKENS   (RATE_TOKENS),
    .RATE_PERIOD   (RATE_PERIOD),
    .BLACKLIST_N   (BLACKLIST_N),
    .BLACKLIST     (BLACKLIST)
  ) dut (
    .core_clk            (core_clk),
    .rst_n               (rst_n),
    .s_axis_order_tdata  (s_axis_order_tdata),
    .s_axis_order_tuser  (s_axis_order_tuser),
    .s_axis_order_tvalid (s_axis_order_tvalid),
    .hw_kill_switch      (hw_kill_switch),
    .frame_open          (frame_open),
    .frame_good          (frame_good),
    .frame_bad           (frame_bad),
    .m_axis_tx_tdata     (m_axis_tx_tdata),
    .m_axis_tx_tuser     (m_axis_tx_tuser),
    .m_axis_tx_tvalid    (m_axis_tx_tvalid),
    .m_axis_tx_tready    (m_axis_tx_tready),
    .queue_drop          (queue_drop)
  );

  // Scoreboard
  gateway_model model;                       // the reference
  order_t       expected_takes [$];          // orders the model handed over, not yet matched
  int unsigned  cycle               = 0;     // cycles since time 0
  int unsigned  order_id            = 0;     // number of the last order sent
  bit           compare_on          = 1'b0;  // the DUT was reset, so its outputs are known
  int unsigned  idle_run            = 0;     // cycles since the last order, the gap of the next
  int unsigned  n_output_compares   = 0;     // C1 compares
  int unsigned  n_take_compares     = 0;     // C2 compares
  int unsigned  n_drop_compares     = 0;     // C3 compares
  int unsigned  n_output_mismatches = 0;     // C1 cycles that differ
  int unsigned  n_take_mismatches   = 0;     // C2 orders that differ
  int unsigned  n_drop_mismatches   = 0;     // C3 cycles that differ
  int unsigned  n_dut_takes         = 0;     // orders the DUT handed over
  int unsigned  n_model_takes       = 0;     // orders the model handed over
  int unsigned  n_dut_drops         = 0;     // queue_drop pulses of the DUT
  int unsigned  n_model_drops       = 0;     // queue_drop pulses of the model
  int unsigned  n_x_cycles          = 0;     // cycles with X on a valid output
  int unsigned  n_corrupt_cycles    = 0;     // cycles with corrupt_drop_count off the model's
  int unsigned  n_printed           = 0;     // mismatches printed so far
  int unsigned  fate_count  [fate_e];        // orders per fate, for the summary
  int unsigned  event_count [event_e];       // events per kind, for the summary

  // Print one mismatch. Past MAX_PRINTED_MISMATCHES the counts go on without a print.
  task automatic print_mismatch(input string msg);
    if (n_printed < MAX_PRINTED_MISMATCHES) begin
      $display("  mismatch at cycle %0d %s", cycle, msg);
    end else if (n_printed == MAX_PRINTED_MISMATCHES) begin
      $display("  mismatch at cycle %0d, more follow, counted but not printed", cycle);
    end
    n_printed++;
  endtask

  // An order, for a message
  function automatic string describe(input logic user, input trade_t trade);
    return $sformatf("{%s %0d x %0d, %s, stamp %04h}", user ? "buy" : "sell", trade.quantity,
                     trade.price, trade.ticker, trade.timestamp);
  endfunction

  // What became of each order
  covergroup cg_fate with function sample(fate_e fate);
    option.per_instance = 1;
    cp_fate : coverpoint fate;  // every value of fate_e
  endgroup

  // Each order as it arrives
  covergroup cg_order with function sample(int gap, int bucket, qty_e qty_class,
                                           value_e value_class, ticker_e ticker_class);
    option.per_instance = 1;
    cp_gap    : coverpoint gap    { bins back_to_back = {0};
                                    bins short_gap    = {[1:SHORT_GAP_MAX]};
                                    bins medium_gap   = {[SHORT_GAP_MAX+1:RATE_PERIOD]};
                                    bins long_gap     = {[RATE_PERIOD+1:IDLE_GAP_MAX]}; }
    cp_bucket : coverpoint bucket { bins empty = {0};
                                    bins part  = {[1:RATE_TOKENS-1]};
                                    bins full  = {RATE_TOKENS}; }
    cp_qty    : coverpoint qty_class;     // every value of qty_e
    cp_value  : coverpoint value_class;   // every value of value_e
    cp_ticker : coverpoint ticker_class;  // every value of ticker_e
  endgroup

  // Each approved order as it reaches the queue
  covergroup cg_push with function sample(int depth, push_e push_context);
    option.per_instance = 1;
    cp_depth   : coverpoint depth { bins empty  = {0};
                                    bins middle = {[1:QUEUE_DEPTH-1]};
                                    bins full   = {QUEUE_DEPTH}; }
    cp_context : coverpoint push_context;  // every value of push_e
  endgroup

  // Rare cases of the bucket, the queue and the kill switch
  covergroup cg_event with function sample(event_e event_kind);
    option.per_instance = 1;
    cp_event : coverpoint event_kind;  // every value of event_e
  endgroup

  cg_fate  cov_fate  = new();
  cg_order cov_order = new();
  cg_push  cov_push  = new();
  cg_event cov_event = new();

  // Coverage class of a quantity
  function automatic qty_e qty_class_of(input trade_t trade);
    if (trade.quantity == '0) begin
      return QTY_ZERO;
    end
    if (trade.quantity[QTY_W-1]) begin
      return QTY_TOP_BIT;
    end
    if (trade.quantity == QTY_W'(MAX_QTY)) begin
      return QTY_AT;
    end
    return (trade.quantity > QTY_W'(MAX_QTY)) ? QTY_OVER : QTY_UNDER;
  endfunction

  // Coverage class of price times quantity. The low word is as wide as a price.
  function automatic value_e value_class_of(input trade_t trade);
    logic [VALUE_W-1:0] value;
    value = gateway_model::value_of(trade);
    if ((value >> PRICE_W) != '0 && PRICE_W'(value) <= PRICE_W'(MAX_ORDER_VAL)) begin
      return VALUE_HIGH_WORD;
    end
    if (value == VALUE_W'(MAX_ORDER_VAL)) begin
      return VALUE_AT;
    end
    if (value == VALUE_W'(MAX_ORDER_VAL + 1)) begin
      return VALUE_ONE_OVER;
    end
    if ((value >> VALUE_CAP_W) == VALUE_W'(1)) begin
      return VALUE_FIRST_BIT_OVER;
    end
    return (value > VALUE_W'(MAX_ORDER_VAL)) ? VALUE_FAR_OVER : VALUE_UNDER;
  endfunction

  // Coverage class of a ticker
  function automatic ticker_e ticker_class_of(input logic [TICKER_W-1:0] ticker);
    ticker_e ticker_class;
    ticker_class = TICKER_CLEAN;
    for (int unsigned entry = 0; entry < BLACKLIST_SIZE; entry++) begin
      if (entry < BLACKLIST_N && ticker == BLACKLIST[entry]) begin
        return TICKER_LISTED;
      end else if (entry < BLACKLIST_N && $countones(ticker ^ BLACKLIST[entry]) == 1) begin
        ticker_class = TICKER_NEAR;
      end else if (entry >= BLACKLIST_N && ticker == BLACKLIST[entry]) begin
        ticker_class = TICKER_UNUSED;
      end
    end
    return ticker_class;
  endfunction

  // C1, C3, C4 and C7 for the cycle that has just begun
  task automatic compare_outputs();
    logic [TRADE_W:0] dut_word;      // {tuser, tdata} of the DUT
    logic [TRADE_W:0] model_word;    // the same of the model
    bit               x_on_control;  // tvalid or queue_drop is X
    bit               x_on_data;     // tdata or tuser is X while tvalid is high
    string            dut_text;      // the DUT's output, for a message
    string            model_text;    // the model's, for a message
    dut_word   = {m_axis_tx_tuser, m_axis_tx_tdata};
    model_word = {model.out_order.user, model.out_order.trade};

    // C1. The output register equals the model's while either one is valid
    if (m_axis_tx_tvalid !== 1'b0 || model.out_valid) begin
      n_output_compares++;
      if (m_axis_tx_tvalid !== model.out_valid) begin
        n_output_mismatches++;
        print_mismatch($sformatf("C1 m_axis_tx_tvalid = %b, the model's is %b (order %0d)",
                                 m_axis_tx_tvalid, model.out_valid, model.out_order.id));
      end else if (dut_word !== model_word) begin
        n_output_mismatches++;
        dut_text   = describe(m_axis_tx_tuser, trade_t'(m_axis_tx_tdata));
        model_text = describe(model.out_order.user, model.out_order.trade);
        print_mismatch($sformatf("C1 output %s, the model's is order %0d %s",
                                 dut_text, model.out_order.id, model_text));
      end
    end

    // C3. queue_drop equals the model's while either one pulses
    if (queue_drop !== 1'b0 || model.drop_now) begin
      n_drop_compares++;
      if (queue_drop !== model.drop_now) begin
        n_drop_mismatches++;
        print_mismatch($sformatf("C3 queue_drop = %b, the model's is %b", queue_drop,
                                 model.drop_now));
      end
    end
    if (queue_drop === 1'b1) begin
      n_dut_drops++;
    end
    if (model.drop_now) begin
      n_model_drops++;
    end

    // C4. No X on an output while it is valid
    x_on_control = $isunknown({m_axis_tx_tvalid, queue_drop});
    x_on_data    = (m_axis_tx_tvalid === 1'b1) && $isunknown(dut_word);
    if (x_on_control || x_on_data) begin
      n_x_cycles++;
    end

    // C7. The count of orders dropped for a bad frame equals the model's
    if (dut.corrupt_drop_count !== model.bad_total) begin
      n_corrupt_cycles++;
    end
  endtask

  // C2. The order the TX generator takes at the next edge is the model's next one
  task automatic check_take();
    order_t expected;
    string  dut_text;       // the order taken, for a message
    string  expected_text;  // the model's next order, for a message
    n_dut_takes++;
    dut_text = describe(m_axis_tx_tuser, trade_t'(m_axis_tx_tdata));
    if (expected_takes.size() == 0) begin
      n_take_mismatches++;
      print_mismatch($sformatf("C2 the TX generator takes %s, the model handed over nothing",
                               dut_text));
    end else begin
      expected = expected_takes.pop_front();
      n_take_compares++;
      if ({m_axis_tx_tuser, m_axis_tx_tdata} !== {expected.user, expected.trade}) begin
        n_take_mismatches++;
        expected_text = describe(expected.user, expected.trade);
        print_mismatch($sformatf("C2 the TX generator takes %s, the model's next is order %0d %s",
                                 dut_text, expected.id, expected_text));
      end
    end
  endtask

  // Coverage and tallies of the step just taken
  task automatic note_step(input cycle_inputs_t inputs);
    int      gap;  // idle cycles before the arriving order, the last bin holds every longer gap
    qty_e    qty_class;
    value_e  value_class;
    ticker_e ticker_class;
    fate_e   fate;
    event_e  event_kind;

    if (model.arrived) begin
      gap          = (idle_run > IDLE_GAP_MAX) ? IDLE_GAP_MAX : int'(idle_run);
      qty_class    = qty_class_of(inputs.trade);
      value_class  = value_class_of(inputs.trade);
      ticker_class = ticker_class_of(inputs.trade.ticker);
      cov_order.sample(gap, model.arrival_tokens, qty_class, value_class, ticker_class);
      idle_run = 0;
    end else begin
      idle_run++;
    end
    if (model.pushed) begin
      cov_push.sample(model.push_depth, model.push_context);
    end
    for (int unsigned fate_idx = 0; fate_idx < model.fates.size(); fate_idx++) begin
      fate = model.fates[fate_idx];
      cov_fate.sample(fate);
      fate_count[fate]++;
    end
    for (int unsigned event_idx = 0; event_idx < model.events.size(); event_idx++) begin
      event_kind = model.events[event_idx];
      cov_event.sample(event_kind);
      event_count[event_kind]++;
    end
  endtask

  // The order bus between orders. It keeps the last order, as alpha_engine_core drives it.
  trade_t last_trade = '0;
  logic   last_user  = 1'b0;

  // A cycle asked of the cycle process by tick
  cycle_inputs_t cycle_request;          // inputs of the cycle
  bit            cycle_asked   = 1'b0;   // tick waits for this cycle
  event          cycle_done;             // the cycle process has run the cycle

  // One clock cycle with these inputs, run by the cycle process below. The work is in one
  // process, not here, as the simulator copies a task into each of its callers and this way
  // keeps one copy of the work.
  task automatic tick(input cycle_inputs_t inputs);
    cycle_request = inputs;
    cycle_asked   = 1'b1;
    @(cycle_done);
  endtask

  // The cycle process. At each falling edge tick asked for, it compares the outputs of this
  // cycle, drives the inputs the DUT samples at the next rising edge, and steps the model.
  always @(negedge core_clk) begin
    if (cycle_asked) begin
      cycle_asked = 1'b0;
      run_cycle(cycle_request);
      -> cycle_done;
    end
  end

  // The work of one cycle, for the cycle process only
  task automatic run_cycle(input cycle_inputs_t inputs);
    if (compare_on) begin
      compare_outputs();
    end
    rst_n               = inputs.rst_n;
    s_axis_order_tvalid = inputs.order_valid;
    s_axis_order_tdata  = inputs.trade;
    s_axis_order_tuser  = inputs.user;
    hw_kill_switch      = inputs.kill;
    frame_open          = inputs.frame_open;
    frame_good          = inputs.frame_good;
    frame_bad           = inputs.frame_bad;
    m_axis_tx_tready    = inputs.tready;
    if (inputs.order_valid) begin
      last_trade = inputs.trade;
      last_user  = inputs.user;
    end

    model.step(inputs);
    if (model.took) begin
      expected_takes.push_back(model.took_order);
      n_model_takes++;
    end
    if (compare_on && m_axis_tx_tvalid === 1'b1 && inputs.tready) begin
      check_take();
    end
    note_step(inputs);
    if (!inputs.rst_n) begin
      compare_on = 1'b1;
    end
    cycle++;
  endtask

  // Inputs of an idle cycle out of reset. The order bus keeps the last order.
  function automatic cycle_inputs_t idle_inputs();
    cycle_inputs_t inputs;
    inputs.rst_n       = 1'b1;
    inputs.order_valid = 1'b0;
    inputs.trade       = last_trade;
    inputs.user        = last_user;
    inputs.id          = 0;
    inputs.kill        = 1'b0;
    inputs.frame_open  = 1'b0;
    inputs.frame_good  = 1'b0;
    inputs.frame_bad   = 1'b0;
    inputs.tready      = 1'b1;
    return inputs;
  endfunction

  // A stretch length. short_percent of them are short, long_percent long and the rest medium.
  function automatic int unsigned stretch(input int unsigned shortest,
                                          input int unsigned short_max,
                                          input int unsigned medium_max,
                                          input int unsigned long_max,
                                          input int unsigned short_percent,
                                          input int unsigned long_percent);
    int unsigned roll;
    roll = $urandom_range(PERCENT - 1);
    if (roll < short_percent) begin
      return $urandom_range(short_max, shortest);
    end
    if (roll >= PERCENT - long_percent) begin
      return $urandom_range(long_max, medium_max + 1);
    end
    return $urandom_range(medium_max, short_max + 1);
  endfunction

  // The random objects
  knob_draw  knobs;
  order_kind kind;
  order_body body;

  // The next random order, drawn when the one before it is sent. kind and body keep its
  // choices until then.
  trade_t      next_trade;
  logic        next_user;
  int unsigned next_gap;         // idle cycles still to wait before it
  int unsigned orders_sent = 0;  // random orders sent
  int unsigned burst_left  = 0;  // orders of the current burst still to come

  // Kill and reset plan of the random phase, in cycle numbers, NEVER when nothing is planned
  int unsigned kill_start      = NEVER;        // first cycle the kill is pressed
  int unsigned kill_end        = NEVER;        // first cycle after it
  int unsigned reset_start     = NEVER;        // first cycle rst_n is low
  int unsigned reset_end       = NEVER;        // first cycle after it
  int          orders_to_reset = NOT_PLANNED;  // orders to send before the reset that ends a kill
  int unsigned reset_delay     = 0;            // cycles from that last order to the reset
  int unsigned reset_len       = 0;            // cycles rst_n stays low

  // Parser model
  frame_e      frame_phase    = FRAME_IDLE;
  int unsigned frame_left     = 0;     // cycles left in the phase
  bit          frame_ends_bad = 1'b0;  // verdict of the open frame
  bit          frames_stop    = 1'b0;  // no frame opens any more

  // TX generator model
  logic        tready_now  = 1'b0;
  int unsigned tready_left = 0;  // cycles left in the stretch

  // The price at which qty shares are worth just over 2 to the PRICE_W. The low word of that
  // value is at most qty, so only the high word breaks the value cap.
  function automatic int unsigned high_word_price(input int unsigned qty);
    return PRICE_W'((VALUE_W'(1) << PRICE_W) / VALUE_W'(qty)) + 1;
  endfunction

  // Quantity and price of the size class. SIZE_VALUE_AT and SIZE_VALUE_ONE_OVER take the
  // largest divisor of their product that is not above the drawn quantity, so the product is
  // exact.
  task automatic size_fields(output logic [QTY_W-1:0] qty, output logic [PRICE_W-1:0] price);
    longint unsigned product;      // price times quantity wanted
    int unsigned     divisor;
    int unsigned     extra_price;  // added to the lowest price over the value cap
    qty = body.qty;
    case (kind.size_kind)
      SIZE_SMALL: begin
        price = 1 + body.price_pick % ((MAX_ORDER_VAL - 1) / body.qty);
      end
      SIZE_QTY_AT: begin
        qty   = MAX_QTY;
        price = 1 + body.price_pick % (MAX_ORDER_VAL / MAX_QTY);
      end
      SIZE_QTY_OVER: begin
        qty = body.qty >> body.qty_shift;
        if (qty <= QTY_W'(MAX_QTY)) begin
          qty = qty + QTY_W'(MAX_QTY) + 1;  // just over the cap
        end
        price = body.price_pick % (MAX_ORDER_VAL / qty + 1);  // the value cap still holds
      end
      SIZE_VALUE_AT, SIZE_VALUE_ONE_OVER: begin
        product = (kind.size_kind == SIZE_VALUE_AT) ? 64'(MAX_ORDER_VAL) : 64'(MAX_ORDER_VAL + 1);
        divisor = body.qty;
        while (product % 64'(divisor) != 0) begin
          divisor--;
        end
        qty   = divisor;
        price = PRICE_W'(product / 64'(divisor));
      end
      SIZE_VALUE_OVER: begin
        extra_price = (body.price_pick % PRICE_SPAN) >> body.price_shift;
        price       = (MAX_ORDER_VAL + 1) / body.qty + 1 + extra_price;
      end
      SIZE_VALUE_HIGH_WORD: begin
        price = high_word_price(body.qty);
      end
      default: begin
        price = 1;  // no other size class
      end
    endcase
  endtask

  // A ticker of the ticker class
  function automatic logic [TICKER_W-1:0] pick_ticker(input ticker_e ticker_kind,
                                                      input int unsigned pick);
    int unsigned entry;  // an entry in use
    entry = pick % BLACKLIST_N;
    case (ticker_kind)
      TICKER_LISTED: return BLACKLIST[entry];
      TICKER_NEAR:   return BLACKLIST[entry] ^ (TICKER_W'(1) << ((pick / BLACKLIST_N) % TICKER_W));
      TICKER_UNUSED: return BLACKLIST[BLACKLIST_N + pick % (BLACKLIST_SIZE - BLACKLIST_N)];
      TICKER_CLEAN:  return CLEAN_TICKERS[pick % CLEAN_COUNT];
      default:       return CLEAN_TICKERS[0];  // no other ticker class
    endcase
  endfunction

  // Draws the next random order and its gap. The orders of a burst come back to back.
  task automatic draw_order();
    logic [QTY_W-1:0]   qty;
    logic [PRICE_W-1:0] price;
    if (kind.randomize() == 0) begin
      $fatal(1, "order_kind randomize() failed");
    end
    body.gap_kind  = kind.gap_kind;
    body.size_kind = kind.size_kind;
    if (body.randomize() == 0) begin
      $fatal(1, "order_body randomize() failed");
    end
    size_fields(qty, price);
    next_trade.timestamp = body.stamp;
    next_trade.ticker    = pick_ticker(kind.ticker_kind, body.ticker_pick);
    next_trade.quantity  = qty;
    next_trade.price     = price;
    next_user            = kind.buy;
    next_gap             = (burst_left > 0) ? 0 : body.gap;
    if (burst_left > 0) begin
      burst_left--;
    end
  endtask

  // Plans a reset. A kill still pressed when the reset ends is released there.
  task automatic plan_reset(input int unsigned delay, input int unsigned len);
    reset_start = cycle + 1 + delay;
    reset_end   = reset_start + len;
    if (kill_end > reset_end) begin
      kill_end = reset_end;
    end
  endtask

  // Plans what follows the order just sent. A kill or a reset drawn while another is planned
  // is dropped.
  task automatic plan_after();
    bit planned;
    planned = (kill_start != NEVER) || (reset_start != NEVER) || (orders_to_reset != NOT_PLANNED);
    case (kind.after)
      AFTER_NONE: begin
      end
      AFTER_BURST: begin
        burst_left = body.burst_len;
      end
      AFTER_KILL: begin
        if (!planned) begin
          kill_start      = cycle + 1 + body.event_delay;
          kill_end        = kill_start + body.event_len;
          orders_to_reset = int'(body.event_orders);
          reset_delay     = body.event_delay;
          reset_len       = body.event_len;
        end
      end
      AFTER_RESET: begin
        if (!planned) begin
          plan_reset(body.event_delay, body.event_len);
        end
      end
      default: begin
      end
    endcase
  endtask

  // Sends the drawn order, plans what follows it and draws the next one
  task automatic send_random(inout cycle_inputs_t inputs);
    order_id++;
    orders_sent++;
    inputs.order_valid = 1'b1;
    inputs.trade       = next_trade;
    inputs.user        = next_user;
    inputs.id          = order_id;

    // The reset that ends a kill waits for its number of orders
    if (orders_to_reset > 0) begin
      orders_to_reset--;
    end
    if (orders_to_reset == 0) begin
      plan_reset(reset_delay, reset_len);
      orders_to_reset = NOT_PLANNED;
    end

    // What follows this order, and the next one
    plan_after();
    if (orders_sent < NORD) begin
      draw_order();
    end
  endtask

  // Parser model. After an idle stretch a frame opens and stays open, then its verdict pulses
  // in the cycle frame_open falls, as cut_through_parser drives them.
  task automatic frame_cycle(output logic open, output logic good, output logic bad);
    int unsigned frame_len;  // cycles the new frame stays open
    open = 1'b0;
    good = 1'b0;
    bad  = 1'b0;
    if (frame_phase == FRAME_OPEN && frame_left == 0) begin
      good        = !frame_ends_bad;
      bad         = frame_ends_bad;
      frame_phase = FRAME_IDLE;
      frame_left  = stretch(0, FRAME_GAP_SHORT, FRAME_GAP_MEDIUM, FRAME_GAP_LONG,
                            FRAME_SHORT_PERCENT, FRAME_LONG_PERCENT);
    end else if (frame_phase == FRAME_OPEN) begin
      open = 1'b1;
      frame_left--;
    end else if (frame_left > 0) begin
      frame_left--;
    end else if (!frames_stop) begin
      frame_len      = stretch(1, FRAME_LEN_SHORT, FRAME_LEN_MEDIUM, FRAME_LEN_LONG,
                               FRAME_SHORT_PERCENT, FRAME_LONG_PERCENT);
      open           = 1'b1;
      frame_phase    = FRAME_OPEN;
      frame_left     = frame_len - 1;
      frame_ends_bad = ($urandom_range(PERCENT - 1) < knobs.bad_frame_percent);
    end
  endtask

  // TX generator model. tready alternates between ready and busy stretches.
  task automatic tready_cycle(output logic ready);
    if (tready_left == 0 && tready_now) begin
      tready_now  = 1'b0;
      tready_left = stretch(1, BUSY_LEN_SHORT, BUSY_LEN_MEDIUM, BUSY_LEN_LONG,
                            knobs.busy_short_percent, knobs.busy_long_percent);
    end else if (tready_left == 0) begin
      tready_now  = 1'b1;
      tready_left = $urandom_range(READY_LEN_MAX, 1);
    end
    tready_left--;
    ready = tready_now;
  endtask

  // The inputs of one random cycle. Orders wait while rst_n is low, and the parser model
  // drops its frame.
  task automatic random_cycle(output cycle_inputs_t inputs);
    bit   in_reset;
    logic open;
    logic good;
    logic bad;
    logic ready;

    if (cycle >= reset_end) begin
      kill_start  = NEVER;
      kill_end    = NEVER;
      reset_start = NEVER;
      reset_end   = NEVER;
    end
    in_reset     = (cycle >= reset_start) && (cycle < reset_end);
    inputs       = idle_inputs();
    inputs.rst_n = !in_reset;
    inputs.kill  = (cycle >= kill_start) && (cycle < kill_end);
    tready_cycle(ready);
    inputs.tready = ready;
    if (in_reset) begin
      frame_phase = FRAME_IDLE;
      frame_left  = stretch(0, FRAME_GAP_SHORT, FRAME_GAP_MEDIUM, FRAME_GAP_LONG,
                            FRAME_SHORT_PERCENT, FRAME_LONG_PERCENT);
    end else begin
      frame_cycle(open, good, bad);
      inputs.frame_open = open;
      inputs.frame_good = good;
      inputs.frame_bad  = bad;
    end
    if (next_gap > 0) begin
      next_gap--;
    end else if (!in_reset && orders_sent < NORD) begin
      send_random(inputs);
    end
  endtask

  // Ends the random phase. A planned reset still runs, an open frame gets its verdict, and
  // tready stays high until the model holds nothing.
  task automatic drain();
    cycle_inputs_t inputs;
    int unsigned   waited;
    frames_stop = 1'b1;
    if (orders_to_reset != NOT_PLANNED) begin
      plan_reset(reset_delay, reset_len);
      orders_to_reset = NOT_PLANNED;
    end
    waited = 0;
    while (reset_start != NEVER || frame_phase != FRAME_IDLE || !model.is_idle()) begin
      if (waited > DRAIN_LIMIT) begin
        break;
      end
      random_cycle(inputs);
      inputs.tready = 1'b1;
      tick(inputs);
      waited++;
    end
    check("C6 the end of the random phase drained", waited <= DRAIN_LIMIT,
          $sformatf("in %0d cycles", waited));
  endtask

  // Bus state of the directed phase, held from cycle to cycle
  logic bus_frame_open = 1'b0;
  logic bus_tready     = 1'b1;
  logic bus_kill       = 1'b0;

  // One directed cycle. send presents the order, good and bad pulse a verdict.
  task automatic directed_cycle(input bit send, input trade_t trade, input bit good,
                                input bit bad);
    cycle_inputs_t inputs;
    inputs            = idle_inputs();
    inputs.kill       = bus_kill;
    inputs.frame_open = bus_frame_open;
    inputs.frame_good = good;
    inputs.frame_bad  = bad;
    inputs.tready     = bus_tready;
    if (send) begin
      order_id++;
      inputs.order_valid = 1'b1;
      inputs.trade       = trade;
      inputs.user        = order_id[0];  // buys and sells in turn
      inputs.id          = order_id;
    end
    tick(inputs);
  endtask

  // Cycles with no order and no verdict
  task automatic idle(input int unsigned cycles);
    for (int unsigned count = 0; count < cycles; count++) begin
      directed_cycle(1'b0, '0, 1'b0, 1'b0);
    end
  endtask

  // One cycle with an order
  task automatic send(input trade_t trade);
    directed_cycle(1'b1, trade, 1'b0, 1'b0);
  endtask

  // frame_open rises in this cycle
  task automatic open_frame();
    bus_frame_open = 1'b1;
    directed_cycle(1'b0, '0, 1'b0, 1'b0);
  endtask

  // The verdict cycle, frame_open is low in it
  task automatic verdict(input bit bad);
    bus_frame_open = 1'b0;
    directed_cycle(1'b0, '0, !bad, bad);
  endtask

  // rst_n low for RESET_CYCLES, then an idle cycle with tready high. kill_low presses the kill
  // while rst_n is low, and kill_rise keeps it pressed in the idle cycle.
  task automatic directed_reset(input bit kill_low = 1'b0, input bit kill_rise = 1'b0);
    cycle_inputs_t inputs;
    bus_frame_open = 1'b0;
    bus_tready     = 1'b1;
    inputs         = idle_inputs();
    inputs.rst_n   = 1'b0;
    inputs.kill    = kill_low;
    for (int unsigned count = 0; count < RESET_CYCLES; count++) begin
      tick(inputs);
    end
    bus_kill = kill_rise;
    idle(1);
    bus_kill = 1'b0;
  endtask

  // A directed order. Its stamp is its order number.
  function automatic trade_t make_trade(input logic [TICKER_W-1:0] ticker,
                                        input int unsigned qty, input int unsigned price);
    trade_t trade;
    trade.timestamp = TIMESTAMP_W'(order_id + 1);
    trade.ticker    = ticker;
    trade.quantity  = QTY_W'(qty);
    trade.price     = PRICE_W'(price);
    return trade;
  endfunction

  // A directed order built from its fields
  task automatic send_order(input logic [TICKER_W-1:0] ticker, input int unsigned qty,
                            input int unsigned price);
    trade_t trade;
    trade = make_trade(ticker, qty, price);
    send(trade);
  endtask

  // A directed order that passes every check
  task automatic send_pass();
    send_order(CLEAN_TICKERS[0], PASS_QTY, PASS_PRICE);
  endtask

  // Idles until the coming cycle is ahead cycles before a refill pulse
  task automatic idle_until_refill(input int unsigned ahead);
    int unsigned waited;
    waited = 0;
    while (model.cycles_to_refill() != int'(ahead) && waited <= RATE_PERIOD) begin
      idle(1);
      waited++;
    end
  endtask

  // D1. One order for each check, both caps met exactly and missed by one, every ticker class.
  // The gaps between them reach every gap bin.
  task automatic directed_checks();
    directed_reset();
    send_pass();  // finds a full bucket
    idle(1);

    // One share over the quantity cap, then both caps met exactly
    send_order(CLEAN_TICKERS[1], MAX_QTY + 1, 1);
    idle(1);
    send_order(CLEAN_TICKERS[2], MAX_QTY, MAX_ORDER_VAL / MAX_QTY);
    idle(SHORT_GAP_MAX + 1);

    // Quantities over the cap whose low half is 0 or whose top bit alone is set. The value
    // cap holds, so only the quantity check stops them.
    send_order(CLEAN_TICKERS[3], WIDE_QTY, 1);
    send_order(CLEAN_TICKERS[0], TOP_BIT_QTY, 0);

    // The value cap met exactly, missed by one, missed in the bit above its width alone,
    // missed in the high word alone, and missed far
    send_order(CLEAN_TICKERS[3], 1, MAX_ORDER_VAL);
    send_order(CLEAN_TICKERS[0], 1, MAX_ORDER_VAL + 1);
    send_order(CLEAN_TICKERS[1], 1, 1 << VALUE_CAP_W);
    send_order(CLEAN_TICKERS[3], MAX_QTY, high_word_price(MAX_QTY));
    send_order(CLEAN_TICKERS[1], MAX_QTY, MAX_ORDER_VAL);

    // Quantity 0, so the highest price passes and every price bit reaches the output
    send_order(CLEAN_TICKERS[2], 0, '1);

    // A listed ticker, one a bit away from an entry, and an entry not in use
    send_order(BLACKLIST[0], PASS_QTY, PASS_PRICE);
    send_order(BLACKLIST[BLACKLIST_N-1] ^ TICKER_W'(1), PASS_QTY, PASS_PRICE);
    send_order(BLACKLIST[BLACKLIST_N], PASS_QTY, PASS_PRICE);
    idle(RATE_PERIOD + 1);
    send_pass();  // after a long gap
    idle(PIPE_STAGES + 2);
  endtask

  // D2. The rate limit, and tokens that arrive in the very cycle an order needs one
  task automatic directed_rate();
    trade_t over_cap;  // an order over MAX_QTY, its token comes back at stage [3]
    directed_reset();
    over_cap = make_trade(CLEAN_TICKERS[1], MAX_QTY + 1, 1);

    // RATE_TOKENS - 1 orders, then one over the cap that takes the last token and gives it
    // back PIPE_STAGES cycles later. The orders between find the bucket empty, the next one
    // takes the refund, and the one after is limited again. No refill comes this soon.
    for (int unsigned count = 0; count < RATE_TOKENS - 1; count++) begin
      send_pass();
    end
    send(over_cap);
    for (int unsigned count = 0; count < PIPE_STAGES + 1; count++) begin
      send_pass();
    end

    // An order in a refill cycle takes the refill, and the next is limited
    idle_until_refill(0);
    send_pass();
    send_pass();

    // One refill is banked. At the next one an order over the cap is refunded in the same
    // cycle, so two tokens arrive together and both orders that follow pass.
    idle_until_refill(0);
    idle(1);
    idle_until_refill(PIPE_STAGES);
    send(over_cap);
    idle(PIPE_STAGES - 1);
    send_pass();
    send_pass();
    idle(PIPE_STAGES + 2);

    // An order in a refill cycle finds the bucket full. The cap applies after its take, so the
    // bucket stays full and exactly RATE_TOKENS of the next orders pass before the next refill.
    directed_reset();
    idle_until_refill(0);
    send_pass();
    for (int unsigned count = 0; count <= RATE_TOKENS; count++) begin
      send_pass();
    end
    idle(PIPE_STAGES + 2);

    // RATE_TOKENS orders empty the bucket, then a listed order stays on the bus while idle.
    // The empty slots behind it give no token back, so the next order is rate limited.
    directed_reset();
    for (int unsigned count = 0; count < RATE_TOKENS; count++) begin
      send_pass();
    end
    send_order(BLACKLIST[0], PASS_QTY, PASS_PRICE);
    idle(PIPE_STAGES + 2);
    send_pass();
    idle(PIPE_STAGES + 2);
  endtask

  // D3. Pushes lined up on each frame state. An order sent in cycle c is pushed in cycle
  // c + PIPE_STAGES.
  task automatic directed_frames();
    directed_reset();

    // A bad frame with held orders, the last of them pushed in its verdict cycle
    open_frame();
    for (int unsigned count = 0; count < HELD_ORDERS; count++) begin
      send_pass();
    end
    idle(PIPE_STAGES - 1);
    verdict(1'b1);

    // A late order of that frame, then one pushed in the first open cycle of the next frame
    send_pass();
    idle(PIPE_STAGES - 1);
    send_pass();
    idle(PIPE_STAGES - 1);
    open_frame();

    // An order pushed in the good verdict cycle of that frame, which followed a bad one
    send_pass();
    idle(PIPE_STAGES - 1);
    verdict(1'b0);

    // A frame that opens at once, with an order held in it and one pushed in its verdict cycle
    open_frame();
    send_pass();
    send_pass();
    idle(PIPE_STAGES - 1);
    verdict(1'b0);

    // An order with no frame open
    send_pass();
    idle(PIPE_STAGES + 2);

    // A bad frame, then a frame open for one cycle whose good verdict cycle meets a push. The
    // order stays, because the open cycle ended the late window.
    open_frame();
    verdict(1'b1);
    send_pass();
    idle(PIPE_STAGES - 2);
    open_frame();
    verdict(1'b0);
    idle(PIPE_STAGES + 2);
  endtask

  // D4. tready stays low until the queue is full. The last order meets the full queue in the
  // cycle tready rises and the output takes the head, and it is still dropped.
  task automatic directed_queue_full();
    directed_reset();
    bus_tready = 1'b0;
    for (int unsigned count = 0; count < QUEUE_DEPTH + HELD_ORDERS; count++) begin
      send_pass();
    end
    idle(PIPE_STAGES - 1);
    bus_tready = 1'b1;
    idle(QUEUE_DEPTH + PIPE_STAGES);
  endtask

  // D5. A bad frame refunds its held orders one edge late, so an order in the next cycle still
  // finds the bucket empty. It all fits before the first refill after reset.
  task automatic directed_slow_refund();
    directed_reset();
    for (int unsigned count = 0; count < RATE_TOKENS - HELD_ORDERS; count++) begin
      send_pass();
    end
    idle(PIPE_STAGES + 2);
    open_frame();
    for (int unsigned count = 0; count < HELD_ORDERS; count++) begin
      send_pass();
    end
    idle(PIPE_STAGES);
    verdict(1'b1);
    send_pass();

    // A good frame ends the late window of the bad one. The refunded tokens then pass exactly
    // HELD_ORDERS of the next orders.
    open_frame();
    verdict(1'b0);
    for (int unsigned count = 0; count <= HELD_ORDERS; count++) begin
      send_pass();
    end
    idle(PIPE_STAGES + 2);
  endtask

  // D6. The kill switch with orders queued. The TX generator takes the output in the first
  // latched cycle, the queue is cleared, and the orders after it stop at stage [3].
  task automatic directed_kill();
    directed_reset();
    bus_tready = 1'b0;
    for (int unsigned count = 0; count <= HELD_ORDERS; count++) begin
      send_pass();
    end
    idle(PIPE_STAGES + 2);
    bus_kill = 1'b1;
    send_pass();
    bus_kill   = 1'b0;
    bus_tready = 1'b1;
    idle(1);
    send_pass();
    idle(PIPE_STAGES + 2);

    // The kill pressed only while rst_n is low is not latched, so the next order passes
    directed_reset(1'b1, 1'b0);
    send_pass();
    idle(PIPE_STAGES + 2);

    // The kill still pressed as rst_n rises is latched, so the next order stops
    directed_reset(1'b1, 1'b1);
    send_pass();
    idle(PIPE_STAGES + 2);
    directed_reset();
    idle(1);
  endtask

  // D7. A bad frame flushes a queue full of held orders in the cycle another order meets it.
  // The refund fills the bucket again, so exactly RATE_TOKENS of the next orders pass. It all
  // fits before the first refill after reset.
  task automatic directed_full_flush();
    directed_reset();
    open_frame();
    for (int unsigned count = 0; count < QUEUE_DEPTH + 2; count++) begin
      send_pass();
    end
    idle(PIPE_STAGES - 1);
    verdict(1'b1);
    open_frame();
    verdict(1'b0);
    for (int unsigned count = 0; count <= RATE_TOKENS; count++) begin
      send_pass();
    end
    idle(PIPE_STAGES + 2);
  endtask

  // C5. One check per coverpoint. The (covered, total) form of get_inst_coverage() crashes
  // the xsim 2025.2 kernel.
  task automatic cov_line(input string name, input real percent);
    check($sformatf("C5 coverage %-18s", name), percent >= real'(PERCENT),
          $sformatf("%5.1f%%", percent));
  endtask

  task automatic report_coverage();
    real total;
    cov_line("cg_fate.cp_fate",     cov_fate.cp_fate.get_inst_coverage());
    cov_line("cg_order.cp_gap",     cov_order.cp_gap.get_inst_coverage());
    cov_line("cg_order.cp_bucket",  cov_order.cp_bucket.get_inst_coverage());
    cov_line("cg_order.cp_qty",     cov_order.cp_qty.get_inst_coverage());
    cov_line("cg_order.cp_value",   cov_order.cp_value.get_inst_coverage());
    cov_line("cg_order.cp_ticker",  cov_order.cp_ticker.get_inst_coverage());
    cov_line("cg_push.cp_depth",    cov_push.cp_depth.get_inst_coverage());
    cov_line("cg_push.cp_context",  cov_push.cp_context.get_inst_coverage());
    cov_line("cg_event.cp_event",   cov_event.cp_event.get_inst_coverage());
    total = cov_fate.get_inst_coverage() + cov_order.get_inst_coverage();
    total += cov_push.get_inst_coverage() + cov_event.get_inst_coverage();
    $display("  coverage total: %0.1f%%", total / real'(COVERGROUPS));
  endtask

  // What the run reached, for the log
  task automatic report_stimulus();
    $display("\n  stimulus reached:");
    $display("    random orders           %0d", orders_sent);
    $display("    directed orders         %0d", order_id - orders_sent);
    $display("    passed                  %0d", fate_count[FATE_PASSED]);
    $display("    max quantity            %0d", fate_count[FATE_MAX_QTY]);
    $display("    max value               %0d", fate_count[FATE_MAX_VALUE]);
    $display("    blacklist               %0d", fate_count[FATE_BLACKLIST]);
    $display("    rate limit              %0d", fate_count[FATE_RATE_LIMIT]);
    $display("    kill switch             %0d", fate_count[FATE_KILL]);
    $display("    queue full              %0d", fate_count[FATE_QUEUE_FULL]);
    $display("    bad frame               %0d", fate_count[FATE_BAD_FRAME]);
    $display("    late after a bad frame  %0d", fate_count[FATE_LATE]);
    $display("    lost to a reset         %0d", model.lost_to_reset);
    $display("    frames dropping held    %0d", event_count[EVENT_BAD_HELD]);
    $display("    refunds of a check      %0d", event_count[EVENT_REFUND_CHECK]);
    $display("    tokens from a refill    %0d", event_count[EVENT_TOKEN_REFILL]);
    $display("    tokens from a refund    %0d", event_count[EVENT_TOKEN_REFUND]);
    $display("    stopped by qty alone    %0d", event_count[EVENT_QTY_ALONE]);
    $display("    kills clearing orders   %0d", event_count[EVENT_KILL_QUEUED]);
    $display("    output cycles compared  %0d", n_output_compares);
    $display("    queue_drop compares     %0d", n_drop_compares);
  endtask

  // Draws the weights of this seed, prints them and hands order_kind its own
  task automatic draw_knobs();
    if (knobs.randomize() == 0) begin
      $fatal(1, "knob_draw randomize() failed");
    end
    kind.back_to_back_weight = knobs.back_to_back_weight;
    kind.long_gap_weight     = knobs.long_gap_weight;
    kind.small_size_weight   = knobs.small_size_weight;
    kind.listed_weight       = knobs.listed_weight;
    kind.kill_weight         = knobs.kill_weight;
    kind.reset_weight        = knobs.reset_weight;
    $display("   weights no gap %0d, long gap %0d, small %0d, listed %0d, kill %0d, reset %0d",
             knobs.back_to_back_weight, knobs.long_gap_weight, knobs.small_size_weight,
             knobs.listed_weight, knobs.kill_weight, knobs.reset_weight);
    $display("   bad frames %0d%%, busy short %0d%%, busy long %0d%%", knobs.bad_frame_percent,
             knobs.busy_short_percent, knobs.busy_long_percent);
  endtask

  // Main
  initial begin
    cycle_inputs_t inputs;
    int unsigned   fate_total;
    int unsigned   pass_min;    // random orders that must reach the output in a long run

    plusarg_found = $value$plusargs("SEED=%d", SEED);
    plusarg_found = $value$plusargs("NORD=%d", NORD);
    process::self().srandom(SEED);  // seeds the random objects, which must be created after it
    knobs = new();
    kind  = new();
    body  = new();
    model = new();

    $display("\n==============================================================");
    $display(" Risk gateway constrained-random bench");
    $display("   seed = %0d, orders = %0d", SEED, NORD);
    draw_knobs();
    $display("==============================================================");

    for (int unsigned fate = FATE_PASSED; fate <= FATE_LATE; fate++) begin
      fate_count[fate_e'(fate)] = 0;
    end
    for (int unsigned kind_idx = EVENT_BAD_HELD; kind_idx <= EVENT_BACKPRESSURE; kind_idx++) begin
      event_count[event_e'(kind_idx)] = 0;
    end

    rst_n               = 1'b0;
    s_axis_order_tvalid = 1'b0;
    s_axis_order_tdata  = '0;
    s_axis_order_tuser  = 1'b0;
    hw_kill_switch      = 1'b0;
    frame_open          = 1'b0;
    frame_good          = 1'b0;
    frame_bad           = 1'b0;
    m_axis_tx_tready    = 1'b1;

    inputs       = idle_inputs();
    inputs.rst_n = 1'b0;
    for (int unsigned count = 0; count < RESET_CYCLES; count++) begin
      tick(inputs);
    end

    // Random phase
    if (NORD > 0) begin
      draw_order();
    end
    while (orders_sent < NORD) begin
      random_cycle(inputs);
      tick(inputs);
    end
    drain();
    $display("\n  coverage after the random phase, before the directed one:");
    $display("    cg_fate %0.1f%%, cg_order %0.1f%%, cg_push %0.1f%%, cg_event %0.1f%%",
             cov_fate.get_inst_coverage(), cov_order.get_inst_coverage(),
             cov_push.get_inst_coverage(), cov_event.get_inst_coverage());

    // C6. A long random phase reaches the common cases before the directed phase adds any
    if (NORD >= RANDOM_CHECK_MIN) begin
      pass_min = NORD * RANDOM_PASS_PERCENT / PERCENT;
      check_min("C6 random orders compared at the output", int'(n_take_compares), int'(pass_min));
      check_min("C6 random orders dropped for a bad frame", int'(fate_count[FATE_BAD_FRAME]), 1);
      check_min("C6 random orders late after a bad frame", int'(fate_count[FATE_LATE]), 1);
      check_min("C6 random orders that met a full queue", int'(fate_count[FATE_QUEUE_FULL]), 1);
      check_min("C6 random waits for tready", int'(event_count[EVENT_BACKPRESSURE]), 1);
    end

    // Directed phase
    directed_checks();
    directed_rate();
    directed_frames();
    directed_queue_full();
    directed_slow_refund();
    directed_kill();
    directed_full_flush();

    // Every order sent ended in one fate or was lost to a reset, or the model is wrong
    fate_total = model.lost_to_reset;
    for (int unsigned fate = FATE_PASSED; fate <= FATE_LATE; fate++) begin
      fate_total += fate_count[fate_e'(fate)];
    end
    if (fate_total != order_id) begin
      $fatal(1, "model: %0d orders sent, %0d accounted for", order_id, fate_total);
    end

    $display("");
    check_int("C1 output cycles that differ", int'(n_output_mismatches), 0);
    check_int("C2 orders taken that differ", int'(n_take_mismatches), 0);
    check_int("C2 orders the model handed over that never left", expected_takes.size(), 0);
    check_int("C2 orders handed over, DUT against model", int'(n_dut_takes), int'(n_model_takes));
    check_int("C3 queue_drop cycles that differ", int'(n_drop_mismatches), 0);
    check_int("C3 queue_drop pulses, DUT against model", int'(n_dut_drops), int'(n_model_drops));
    check_int("C4 cycles with X on a valid output", int'(n_x_cycles), 0);
    check_min("C6 orders compared at the output", int'(n_take_compares), 1);
    check_min("C6 output cycles compared", int'(n_output_compares), 1);
    check_int("C7 cycles with a wrong corrupt_drop_count", int'(n_corrupt_cycles), 0);

    report_stimulus();

    $display("\n  coverage:");
    report_coverage();

    $display("\n==============================================================");
    $display("  risk_gateway_crv_tb : %0d checks, %0d failures", checks, errors);
    if (errors == 0) begin
      $display("  RESULT: ALL TESTS PASSED");
    end else begin
      $display("  RESULT: %0d FAILURE(S)  (reproduce with +SEED=%0d)", errors, SEED);
    end
    $display("==============================================================\n");
    $finish;
  end

  // Watchdog. The limit grows with +NORD.
  initial begin
    int unsigned orders;
    orders = NORD;
    plusarg_found = $value$plusargs("NORD=%d", orders);
    repeat (WATCHDOG_BASE + orders * WATCHDOG_PER_ORDER) @(negedge core_clk);
    check("watchdog", 1'b0, "timeout");
    $display("  risk_gateway_crv_tb : %0d checks, %0d failures", checks, errors);
    $display("  RESULT: TIMEOUT");
    $finish;
  end

endmodule
