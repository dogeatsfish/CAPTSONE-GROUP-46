//==============================================================================
// alpha_engine_core
//
// Turns top-of-book updates into buy and sell orders for the risk gateway.
//
// This block is the user sandbox. Its ports and parameters are the fixed
// interface, so a user strategy that keeps them drops in without any other
// change. The default strategy is mean reversion on an average (EMA) of the mid
// price. It buys when the mid falls below the average by more than THRESHOLD
// and sells when it rises above. A second strategy trades the spread of
// PAIR_A against PAIR_B the same way. Both run side by side in simulation.
// STRATEGY_SEL picks the one that drives the order port, and synthesis removes
// the other. Neither strategy reads book depth, so the depth read port is tied off.
//
// The logic relies on one rule.
//   tob_updated strobes are at least 4 cycles apart, so S0 never reads state that an
//   earlier strobe has yet to write back. The book sends one at most every 10 cycles.
//
// A priority selector picks one updated asset, lowest index first. Stages S0 to S3
// then run one per cycle, and the sN_ registers belong to stage SN. S0 copies the
// operands. S1 forms the mid and the EMA delta. S2 updates the EMA average and
// decides to buy or sell. S3 packs the order, updates the pairs average and starts
// the asset's cooldown.
//
// Clock is core_clk. An order appears 4 cycles after the picked tob_updated strobe,
// for one cycle. The asset's next order needs a strobe at least RATE_LIMIT + 4 cycles
// later, and a signal before that is dropped. Inbound acknowledgements are not handled.
// See TODO.md, "PCIe register file and OUCH ingress" and "Configurable markets and strategy".
//==============================================================================

module alpha_engine_core
  import ct_pkg::*;
#(
  parameter int EMA_SHIFT    = 4,          // smoothing, an average moves by delta >> EMA_SHIFT
  parameter int THRESHOLD    = 100,        // distance from the average that triggers an order
  parameter int STRATEGY_SEL = 0,          // 0 = EMA mean reversion, 1 = pairs spread
  parameter int PAIR_A       = 0,          // pairs strategy, the traded leg
  parameter int PAIR_B       = 1,          // pairs strategy, the reference leg
  parameter int LOT_SIZE     = 32'd100,    // order size cap, also capped by top-of-book quantity
  parameter int SKEW_SHIFT   = 0,          // inventory penalty shift
  parameter int RATE_LIMIT   = 32'd25_000  // minimum cycles between orders per asset
)
(
  input  logic                    core_clk,
  input  logic                    core_rst_n,

  // Top of book from the order book, no handshake
  input  logic [PRICE_W-1:0]      tob_bid_price [NUM_ASSETS],
  input  logic [QTY_W-1:0]        tob_bid_qty   [NUM_ASSETS],
  input  logic [PRICE_W-1:0]      tob_ask_price [NUM_ASSETS],
  input  logic [QTY_W-1:0]        tob_ask_qty   [NUM_ASSETS],
  input  logic [TIMESTAMP_W-1:0]  tob_timestamp [NUM_ASSETS],
  input  logic [NUM_ASSETS-1:0]   tob_updated,       // pulses when the top of book changes
  input  logic [NUM_ASSETS-1:0]   book_busy,

  // Depth read port, driven by the engine and unused by both strategies
  // Not a toggle target. The outputs are tied to 0 and the input is never read.
  // verilator coverage_off
  output logic [DEPTH_ADDR_W-1:0] depth_rd_addr,
  output logic                    depth_rd_en,
  input  logic [LEVEL_W-1:0]      depth_rd_data,     // 1 cycle after depth_rd_en
  // verilator coverage_on

  // Portfolio state, no wait
  input  portfolio_state_t        portfolio_state,

  // Orders to the pre-trade risk gateway
  output logic [TRADE_W-1:0]      m_axis_order_tdata,   // trade_t
  output logic                    m_axis_order_tuser,   // 1 = buy, 0 = sell
  output logic                    m_axis_order_tvalid
);

  // Prices are unsigned, but mid minus average and the pair spread are signed and
  // can need more bits. All price maths runs 2 bits wider for the sign and carry.
  localparam int WORK_W = PRICE_W + 2;

  localparam logic signed [WORK_W-1:0] THR = WORK_W'(THRESHOLD);  // THRESHOLD, signed

  // Strategy state kept between updates. The EMA average is primed with its first value,
  // so its cold start is not read as a huge signal. The pairs average needs a warm-up.
  logic signed [WORK_W-1:0] mid_reg    [NUM_ASSETS];  // last mid per asset
  logic signed [WORK_W-1:0] ema_avg    [NUM_ASSETS];  // EMA strategy average per asset
  logic                     ema_primed [NUM_ASSETS];
  logic signed [WORK_W-1:0] spread_avg;               // pairs strategy average
  logic                     spread_primed;

  trade_t trade;  // the order register, loaded by S3
  assign m_axis_order_tdata = trade;

  // Neither strategy reads depth
  assign depth_rd_addr = '0;
  assign depth_rd_en   = 1'b0;

  // The datapath uses a small asset index. The OUCH message needs the 8 character
  // ticker, left-justified and space padded, so it is attached here at the output.
  function automatic logic [TICKER_W-1:0] ticker_of(input logic [ASSET_IDX_W-1:0] a);
    case (a)
      // A hit case arm with a return shows as unhit, as the tool counts it after the return
      // verilator coverage_off
      3'd0:    return "AAPL    ";
      3'd1:    return "MSFT    ";
      3'd2:    return "AMZN    ";
      3'd3:    return "GOOG    ";
      3'd4:    return "TSLA    ";
      // verilator coverage_on
      // Unreachable as the asset index is below the asset count
      // verilator coverage_off
      default: return "        ";
      // verilator coverage_on
    endcase
  endfunction

  // Cycle 0 logic. Picks the lowest updated asset whose book is not still changing.
  // The book strobes one asset at a time. A second strobe in one cycle would be lost.
  logic                     picked_valid;
  logic [ASSET_IDX_W-1:0]   picked_asset;  // the asset whose top changed

  always_comb begin
    picked_valid = 1'b0;
    picked_asset = '0;
    for (int asset = NUM_ASSETS - 1; asset >= 0; asset--) begin
      if (tob_updated[asset] && !book_busy[asset]) begin
        picked_valid = 1'b1;
        picked_asset = ASSET_IDX_W'(asset);
      end
    end
  end

  // The order goes to the picked asset, or to PAIR_A in the pairs strategy
  logic [ASSET_IDX_W-1:0]   order_asset;
  assign order_asset = (STRATEGY_SEL == 0) ? picked_asset : ASSET_IDX_W'(PAIR_A);

  // Per-asset cooldown, a down counter so nothing wraps. S3 loads it when it issues an
  // order, even one the gateway rejects later.
  localparam int COOLDOWN_W = (RATE_LIMIT > 0) ? $clog2(RATE_LIMIT + 1) : 1;

  logic [COOLDOWN_W-1:0]    cooldown_count [NUM_ASSETS];  // counts down to 0
  logic                     cooldown_ok    [NUM_ASSETS];  // count is 0, a flop so S0 only copies it

  // S0 registers, cycle 1. Mostly copies, so no adder sits behind the
  // priority pick and the asset muxes.
  logic                     s0_valid;
  logic [ASSET_IDX_W-1:0]   s0_picked_asset;
  logic [ASSET_IDX_W-1:0]   s0_asset;         // the order's asset
  logic                     s0_leg_a;         // picked asset is PAIR_A
  logic                     s0_leg_b;         // picked asset is PAIR_B
  logic signed [WORK_W-1:0] s0_mid_bid;       // mid operands, of the picked asset
  logic signed [WORK_W-1:0] s0_mid_ask;
  logic [PRICE_W-1:0]       s0_bid_price;     // order quote, of the order's asset
  logic [PRICE_W-1:0]       s0_ask_price;
  logic [QTY_W-1:0]         s0_bid_qty;
  logic [QTY_W-1:0]         s0_ask_qty;
  logic [TIMESTAMP_W-1:0]   s0_timestamp;
  logic signed [WORK_W-1:0] s0_ema_avg;       // strategy state snapshots
  logic                     s0_ema_primed;
  logic signed [WORK_W-1:0] s0_mid_a;
  logic signed [WORK_W-1:0] s0_mid_b;
  logic signed [WORK_W-1:0] s0_spread_avg;
  logic                     s0_spread_primed;
  logic signed [31:0]       s0_inventory;
  logic signed [63:0]       s0_cash;
  logic                     s0_cooldown_ok;

  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      s0_valid         <= 1'b0;
      s0_picked_asset  <= '0;
      s0_asset         <= '0;
      s0_leg_a         <= 1'b0;
      s0_leg_b         <= 1'b0;
      s0_mid_bid       <= '0;
      s0_mid_ask       <= '0;
      s0_bid_price     <= '0;
      s0_ask_price     <= '0;
      s0_bid_qty       <= '0;
      s0_ask_qty       <= '0;
      s0_timestamp     <= '0;
      s0_ema_avg       <= '0;
      s0_ema_primed    <= 1'b0;
      s0_mid_a         <= '0;
      s0_mid_b         <= '0;
      s0_spread_avg    <= '0;
      s0_spread_primed <= 1'b0;
      s0_inventory     <= '0;
      s0_cash          <= '0;
      s0_cooldown_ok   <= 1'b0;
    end else begin
      s0_valid <= picked_valid;
      if (picked_valid) begin
        s0_picked_asset  <= picked_asset;
        s0_asset         <= order_asset;
        s0_leg_a         <= (picked_asset == ASSET_IDX_W'(PAIR_A));
        s0_leg_b         <= (picked_asset == ASSET_IDX_W'(PAIR_B));
        s0_mid_bid       <= signed'(WORK_W'(tob_bid_price[picked_asset]));
        s0_mid_ask       <= signed'(WORK_W'(tob_ask_price[picked_asset]));
        s0_bid_price     <= tob_bid_price[order_asset];
        s0_ask_price     <= tob_ask_price[order_asset];
        s0_bid_qty       <= tob_bid_qty[order_asset];
        s0_ask_qty       <= tob_ask_qty[order_asset];
        s0_timestamp     <= tob_timestamp[picked_asset];  // ingress time, kept for latency
        s0_ema_avg       <= ema_avg[picked_asset];
        s0_ema_primed    <= ema_primed[picked_asset];
        s0_mid_a         <= mid_reg[PAIR_A];
        s0_mid_b         <= mid_reg[PAIR_B];
        s0_spread_avg    <= spread_avg;
        s0_spread_primed <= spread_primed;
        s0_inventory     <= portfolio_state.assets[order_asset].net_position;
        s0_cash          <= portfolio_state.available_cash;
        s0_cooldown_ok   <= cooldown_ok[order_asset];
      end
    end
  end

  // S1 registers, cycle 2. The mid and the EMA delta are formed here. This is
  // the only stage with two chained adders.
  logic                     s1_valid;
  logic [ASSET_IDX_W-1:0]   s1_picked_asset;
  logic [ASSET_IDX_W-1:0]   s1_asset;
  logic                     s1_leg_a;
  logic                     s1_leg_b;
  logic signed [WORK_W-1:0] s1_mid;
  logic signed [WORK_W-1:0] s1_ema_delta_raw;  // mid minus average, plus the inventory penalty
  logic signed [WORK_W-1:0] s1_ema_delta;      // mid minus average, moves the average
  logic signed [WORK_W-1:0] s1_ema_avg;
  logic                     s1_ema_primed;
  logic signed [WORK_W-1:0] s1_pre_a;          // spread pre-terms
  logic signed [WORK_W-1:0] s1_pre_b;
  logic signed [WORK_W-1:0] s1_mid_a;
  logic signed [WORK_W-1:0] s1_mid_b;
  logic                     s1_spread_primed;
  logic [PRICE_W-1:0]       s1_bid_price;
  logic [PRICE_W-1:0]       s1_ask_price;
  logic [QTY_W-1:0]         s1_bid_qty;
  logic [QTY_W-1:0]         s1_ask_qty;
  logic [TIMESTAMP_W-1:0]   s1_timestamp;
  logic signed [31:0]       s1_inventory;
  logic signed [63:0]       s1_cash;
  logic                     s1_cooldown_ok;

  // S1 logic. The sum is as wide as its operands, so nothing widens implicitly.
  logic [WORK_W-1:0]        price_sum;
  logic signed [WORK_W-1:0] mid;

  assign price_sum = unsigned'(s0_mid_bid) + unsigned'(s0_mid_ask);
  assign mid       = signed'(price_sum >> 1);

  // Mid minus average, times 2, as one three-input add. One carry chain is faster
  // than two adders.
  logic signed [WORK_W:0]   delta_sum3;
  assign delta_sum3 = signed'({s0_mid_bid[WORK_W-1], s0_mid_bid}) +
                      signed'({s0_mid_ask[WORK_W-1], s0_mid_ask}) -
                      signed'({s0_ema_avg, 1'b0});

  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      s1_valid         <= 1'b0;
      s1_picked_asset  <= '0;
      s1_asset         <= '0;
      s1_leg_a         <= 1'b0;
      s1_leg_b         <= 1'b0;
      s1_mid           <= '0;
      s1_ema_delta_raw <= '0;
      s1_ema_delta     <= '0;
      s1_ema_avg       <= '0;
      s1_ema_primed    <= 1'b0;
      s1_pre_a         <= '0;
      s1_pre_b         <= '0;
      s1_mid_a         <= '0;
      s1_mid_b         <= '0;
      s1_spread_primed <= 1'b0;
      s1_bid_price     <= '0;
      s1_ask_price     <= '0;
      s1_bid_qty       <= '0;
      s1_ask_qty       <= '0;
      s1_timestamp     <= '0;
      s1_inventory     <= '0;
      s1_cash          <= '0;
      s1_cooldown_ok   <= 1'b0;
      for (int asset = 0; asset < NUM_ASSETS; asset++) begin
        mid_reg[asset] <= '0;
      end
    end else begin
      s1_valid <= s0_valid;
      if (s0_valid) begin
        s1_mid <= mid;

        // A positive inventory raises the delta. That makes a buy harder and a sell easier.
        s1_ema_delta_raw <= WORK_W'(delta_sum3 >>> 1) + WORK_W'(s0_inventory >>> SKEW_SHIFT);
        s1_ema_delta     <= WORK_W'(delta_sum3 >>> 1);

        // Spread pre-terms. Folding the average into the other leg makes the S2 delta one subtract.
        //   A moved, delta = mid - pre_b where pre_b = mid_b + spread_avg.
        //   B moved, delta = pre_a - mid where pre_a = mid_a - spread_avg.
        s1_pre_a <= s0_mid_a - s0_spread_avg;
        s1_pre_b <= s0_mid_b + s0_spread_avg;

        mid_reg[s0_picked_asset] <= mid;

        s1_picked_asset  <= s0_picked_asset;
        s1_asset         <= s0_asset;
        s1_leg_a         <= s0_leg_a;
        s1_leg_b         <= s0_leg_b;
        s1_ema_avg       <= s0_ema_avg;
        s1_ema_primed    <= s0_ema_primed;
        s1_mid_a         <= s0_mid_a;
        s1_mid_b         <= s0_mid_b;
        s1_spread_primed <= s0_spread_primed;
        s1_bid_price     <= s0_bid_price;
        s1_ask_price     <= s0_ask_price;
        s1_bid_qty       <= s0_bid_qty;
        s1_ask_qty       <= s0_ask_qty;
        s1_timestamp     <= s0_timestamp;
        s1_inventory     <= s0_inventory;
        s1_cash          <= s0_cash;
        s1_cooldown_ok   <= s0_cooldown_ok;
      end
    end
  end

  // S2 registers, cycle 3. The EMA average is written back and the buy or sell
  // decision is made. Each compare is registered here so S3 has no arithmetic in
  // front of the trade register enables.
  logic                     s2_valid;
  logic [ASSET_IDX_W-1:0]   s2_asset;
  logic                     s2_do_buy;
  logic                     s2_do_sell;
  logic signed [WORK_W-1:0] s2_spread_delta;
  logic signed [WORK_W-1:0] s2_spread_value;
  logic                     s2_is_leg;
  logic                     s2_spread_primed;
  logic [PRICE_W-1:0]       s2_bid_price;
  logic [PRICE_W-1:0]       s2_ask_price;
  logic [QTY_W-1:0]         s2_bid_qty;
  logic [QTY_W-1:0]         s2_ask_qty;
  logic [TIMESTAMP_W-1:0]   s2_timestamp;
  logic                     s2_has_cash;     // available_cash > 0, a 64-bit compare is too slow in S3
  logic                     s2_cooldown_ok;  // the asset's cooldown has expired

  // The order quantity is the smaller of the side's quantity and LOT_SIZE. LOT_SIZE
  // is not 0, so the quantity is not 0 exactly when the side's quantity is not 0.
  // That test is done here, on the raw quantities, and S3 only reads the flag.
  logic                     s2_ask_has_qty;
  logic                     s2_bid_has_qty;

  // The spread and its delta from the average, each one subtract of registers and a select
  logic signed [WORK_W-1:0] spread_delta;
  logic signed [WORK_W-1:0] spread_value;

  assign spread_delta = s1_leg_a ? (s1_mid - s1_pre_b) : (s1_pre_a - s1_mid);
  assign spread_value = s1_leg_a ? (s1_mid - s1_mid_b) : (s1_mid_a - s1_mid);

  // The signal of the chosen strategy. A buy is a signal below -THR and a sell is
  // one above THR. Both compares use S1 registers and are registered in S2.
  logic signed [WORK_W-1:0] strategy_signal;

  always_comb begin
    if (STRATEGY_SEL == 0) begin
      strategy_signal = s1_ema_primed ? s1_ema_delta_raw : '0;
    end else begin
      strategy_signal = ((s1_leg_a || s1_leg_b) && s1_spread_primed) ? spread_delta : '0;
    end
  end

  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      s2_valid         <= 1'b0;
      s2_asset         <= '0;
      s2_do_buy        <= 1'b0;
      s2_do_sell       <= 1'b0;
      s2_spread_delta  <= '0;
      s2_spread_value  <= '0;
      s2_is_leg        <= 1'b0;
      s2_spread_primed <= 1'b0;
      s2_bid_price     <= '0;
      s2_ask_price     <= '0;
      s2_bid_qty       <= '0;
      s2_ask_qty       <= '0;
      s2_timestamp     <= '0;
      s2_ask_has_qty   <= 1'b0;
      s2_bid_has_qty   <= 1'b0;
      s2_has_cash      <= 1'b0;
      s2_cooldown_ok   <= 1'b0;
      for (int asset = 0; asset < NUM_ASSETS; asset++) begin
        ema_avg[asset]    <= '0;
        ema_primed[asset] <= 1'b0;
      end
    end else begin
      s2_valid <= s1_valid;
      if (s1_valid) begin
        // EMA average write-back. The first observation primes it.
        if (!s1_ema_primed) begin
          ema_avg[s1_picked_asset]    <= s1_mid;
          ema_primed[s1_picked_asset] <= 1'b1;
        end else begin
          ema_avg[s1_picked_asset] <= s1_ema_avg + (s1_ema_delta >>> EMA_SHIFT);
        end

        s2_do_buy  <= (strategy_signal < -THR);
        s2_do_sell <= (strategy_signal >  THR);

        // Pairs strategy state for the S3 write-back
        s2_spread_delta  <= spread_delta;
        s2_spread_value  <= spread_value;
        s2_is_leg        <= s1_leg_a || s1_leg_b;
        s2_spread_primed <= s1_spread_primed;

        s2_asset       <= s1_asset;
        s2_bid_price   <= s1_bid_price;
        s2_ask_price   <= s1_ask_price;
        s2_bid_qty     <= s1_bid_qty;
        s2_ask_qty     <= s1_ask_qty;
        s2_timestamp   <= s1_timestamp;
        s2_has_cash    <= (s1_cash > 0);
        s2_cooldown_ok <= s1_cooldown_ok;
        s2_ask_has_qty <= (s1_ask_qty != '0);
        s2_bid_has_qty <= (s1_bid_qty != '0);
      end
    end
  end

  // S3 logic, cycle 4. Packs the order for a buy at the best ask or a sell at the
  // best bid, writes back the pairs average, and runs the cooldowns. The size is
  // capped at the quantity the book shows. A side with no quantity gives no order.
  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      trade               <= '0;
      m_axis_order_tuser  <= 1'b0;
      m_axis_order_tvalid <= 1'b0;
      spread_avg          <= '0;
      spread_primed       <= 1'b0;
      for (int asset = 0; asset < NUM_ASSETS; asset++) begin
        cooldown_count[asset] <= '0;
        cooldown_ok[asset]    <= 1'b1;
      end
    end else begin
      m_axis_order_tvalid <= 1'b0;  // a one-cycle strobe

      // Each cooldown counts down to 0, and its ok flag is set as it reaches 0. An
      // order issued below loads the counter and overrides this.
      for (int asset = 0; asset < NUM_ASSETS; asset++) begin
        if (cooldown_count[asset] != '0) begin
          cooldown_count[asset] <= cooldown_count[asset] - 1'b1;
        end
        // verilator lint_off CMPCONST  // always true when RATE_LIMIT below 2 makes the count 1 bit
        cooldown_ok[asset] <= (cooldown_count[asset] <= COOLDOWN_W'(1));
        // verilator lint_on CMPCONST
      end

      if (s2_valid) begin
        automatic logic             do_buy, do_sell, issue;
        automatic logic [QTY_W-1:0] available, qty;

        // Pairs average write-back. The first observation primes it.
        if (s2_is_leg) begin
          if (!s2_spread_primed) begin
            spread_avg    <= s2_spread_value;
            spread_primed <= 1'b1;
          end else begin
            spread_avg <= spread_avg + (s2_spread_delta >>> EMA_SHIFT);
          end
        end

        do_buy  = s2_do_buy;
        do_sell = s2_do_sell;

        available = do_buy ? s2_ask_qty : s2_bid_qty;
        qty       = (available < QTY_W'(LOT_SIZE)) ? available : QTY_W'(LOT_SIZE);

        // The issue decision reads only registers, with no arithmetic. A buy also
        // needs cash, and every order needs its cooldown expired. A buy wins if
        // both do_buy and do_sell are set, matching the quantity mux above.
        issue = do_buy ? (s2_ask_has_qty && s2_has_cash && s2_cooldown_ok)
                       : (do_sell && s2_bid_has_qty && s2_cooldown_ok);

        if (issue) begin
          trade.price         <= do_buy ? s2_ask_price : s2_bid_price;
          trade.quantity      <= qty;
          trade.ticker        <= ticker_of(s2_asset);
          trade.timestamp     <= s2_timestamp;
          m_axis_order_tuser  <= do_buy ? DIR_BUY : DIR_SELL;
          m_axis_order_tvalid <= 1'b1;

          // Start the asset's cooldown, or none if RATE_LIMIT is 0
          cooldown_count[s2_asset] <= COOLDOWN_W'(RATE_LIMIT);
          cooldown_ok[s2_asset]    <= (RATE_LIMIT == 0);
        end
      end
    end
  end

endmodule
