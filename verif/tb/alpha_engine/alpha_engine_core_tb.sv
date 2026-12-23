//==============================================================================
// alpha_engine_core_tb
//
// Unit test of alpha_engine_core, for both required strategies (FS-7).
//
// Four DUTs see the same top of book inputs. dut_ema, dut_rl and dut_built run the EMA mean
// reversion strategy and dut_spread runs the pairs spread strategy on assets 0 and 1.
// dut_rl has a short RATE_LIMIT cooldown and dut_built the cooldown of the built chip. The
// bench drives one tob_updated pulse at a time, drains the pipeline and checks the orders the
// monitors captured. An order is issued only if its strobe is at least RATE_LIMIT + 4 cycles
// after the previous one.
//
// Tests
//   A1-A2  priming sample and a flat market inside the threshold emit nothing
//   A3-A5  mid below the EMA gives a BUY at the best ask capped by its quantity, mid above
//          it gives a SELL at the best bid
//   A6-A8  zero liquidity suppresses the order, FS-7 latency is 4 cycles, book_busy masks
//   B1-B4  spread strategy, converged emits nothing, SELL the rich leg, BUY the cheap leg,
//          assets outside the pair are ignored
//   B5     an order caused by a PAIR_B update carries the timestamp of PAIR_B
//   C1-C5  cooldown blocks inside it, issues at RATE_LIMIT + 4 cycles, is per asset, counts
//          cycles not timestamps, RATE_LIMIT 0 issues back-to-back
//   C6     the cooldown of the built chip blocks and issues at the same two distances
//   D1     a BUY needs available cash
//   D2     the order carries the ticker of an asset no other test trades
//   D3     a delta of exactly THRESHOLD is not a sell, one more is
//   E1-E5  every asset with full-width prices, quantities and timestamps: book_busy of that
//          asset masks its strobe, then a BUY at the ask, a SELL at the bid, and a SELL whose
//          quantity has only high bits set
//   F1-F2  a held inventory leans the signal but does not move the EMA average
//
// Clock is core_clk. The run takes about 0.35 ms of simulated time, most of it in C6.
//==============================================================================

`timescale 1ns/1ps

module alpha_engine_core_tb
  import ct_pkg::*;
  import ct_tb_pkg::*;
;

  localparam int EMA_SHIFT = 4;
  localparam int THRESHOLD = 100;
  localparam int RL        = 40;  // RATE_LIMIT of dut_rl

  localparam int BUILT_RATE_LIMIT = 25_000;  // equals ENGINE_RATE_LIMIT of commontrader_top

  localparam logic [63:0] TICKER_AAPL = "AAPL    ";
  localparam logic [63:0] TICKER_MSFT = "MSFT    ";
  localparam logic [63:0] TICKER_AMZN = "AMZN    ";
  localparam logic [63:0] TICKER_GOOG = "GOOG    ";
  localparam logic [63:0] TICKER_TSLA = "TSLA    ";

  logic core_clk;
  logic core_rst_n;

  // Top of book inputs shared by every DUT
  logic [PRICE_W-1:0]     tob_bid_price [NUM_ASSETS];
  logic [QTY_W-1:0]       tob_bid_qty   [NUM_ASSETS];
  logic [PRICE_W-1:0]     tob_ask_price [NUM_ASSETS];
  logic [QTY_W-1:0]       tob_ask_qty   [NUM_ASSETS];
  logic [TIMESTAMP_W-1:0] tob_timestamp [NUM_ASSETS];
  logic [NUM_ASSETS-1:0]  tob_updated;
  logic [NUM_ASSETS-1:0]  book_busy;

  portfolio_state_t mock_portfolio_state;  // enough cash unless a test removes it

  initial begin
    mock_portfolio_state = '0;
    mock_portfolio_state.available_cash = 64'd1000000;
  end

  initial begin
    core_clk = 1'b0;
  end

  always #(CORE_PERIOD_NS/2.0) core_clk = ~core_clk;

  // Outputs of dut_ema
  logic [TRADE_W-1:0]      ema_tdata;
  logic                    ema_tuser;
  logic                    ema_tvalid;
  logic [DEPTH_ADDR_W-1:0] ema_rd_addr;
  logic                    ema_rd_en;

  // Outputs of dut_spread
  logic [TRADE_W-1:0]      spread_tdata;
  logic                    spread_tuser;
  logic                    spread_tvalid;
  logic [DEPTH_ADDR_W-1:0] spread_rd_addr;
  logic                    spread_rd_en;

  // Outputs of dut_rl
  logic [TRADE_W-1:0]      rl_tdata;
  logic                    rl_tuser;
  logic                    rl_tvalid;
  logic [DEPTH_ADDR_W-1:0] rl_rd_addr;
  logic                    rl_rd_en;

  // Outputs of dut_built
  logic [TRADE_W-1:0]      built_tdata;
  logic                    built_tuser;
  logic                    built_tvalid;
  logic [DEPTH_ADDR_W-1:0] built_rd_addr;
  logic                    built_rd_en;

  // EMA DUT with a cooldown
  alpha_engine_core #(
    .EMA_SHIFT(EMA_SHIFT), .THRESHOLD(THRESHOLD),
    .STRATEGY_SEL(0), .PAIR_A(0), .PAIR_B(1), .LOT_SIZE(LOT_SIZE),
    .RATE_LIMIT(RL)
  ) dut_rl (
    .core_clk(core_clk), .core_rst_n(core_rst_n),
    .tob_bid_price(tob_bid_price), .tob_bid_qty(tob_bid_qty),
    .tob_ask_price(tob_ask_price), .tob_ask_qty(tob_ask_qty),
    .tob_timestamp(tob_timestamp), .tob_updated(tob_updated),
    .book_busy(book_busy),
    .portfolio_state(mock_portfolio_state),
    .depth_rd_addr(rl_rd_addr), .depth_rd_en(rl_rd_en), .depth_rd_data(64'd0),
    .m_axis_order_tdata(rl_tdata), .m_axis_order_tuser(rl_tuser),
    .m_axis_order_tvalid(rl_tvalid)
  );

  // EMA DUT with the cooldown of the built chip
  alpha_engine_core #(
    .EMA_SHIFT(EMA_SHIFT), .THRESHOLD(THRESHOLD),
    .STRATEGY_SEL(0), .PAIR_A(0), .PAIR_B(1), .LOT_SIZE(LOT_SIZE),
    .RATE_LIMIT(BUILT_RATE_LIMIT)
  ) dut_built (
    .core_clk(core_clk), .core_rst_n(core_rst_n),
    .tob_bid_price(tob_bid_price), .tob_bid_qty(tob_bid_qty),
    .tob_ask_price(tob_ask_price), .tob_ask_qty(tob_ask_qty),
    .tob_timestamp(tob_timestamp), .tob_updated(tob_updated),
    .book_busy(book_busy),
    .portfolio_state(mock_portfolio_state),
    .depth_rd_addr(built_rd_addr), .depth_rd_en(built_rd_en), .depth_rd_data(64'd0),
    .m_axis_order_tdata(built_tdata), .m_axis_order_tuser(built_tuser),
    .m_axis_order_tvalid(built_tvalid)
  );

  // EMA DUT with no cooldown
  alpha_engine_core #(
    .EMA_SHIFT(EMA_SHIFT), .THRESHOLD(THRESHOLD),
    .STRATEGY_SEL(0), .PAIR_A(0), .PAIR_B(1), .LOT_SIZE(LOT_SIZE),
    .RATE_LIMIT(0)
  ) dut_ema (
    .core_clk(core_clk), .core_rst_n(core_rst_n),
    .tob_bid_price(tob_bid_price), .tob_bid_qty(tob_bid_qty),
    .tob_ask_price(tob_ask_price), .tob_ask_qty(tob_ask_qty),
    .tob_timestamp(tob_timestamp), .tob_updated(tob_updated),
    .book_busy(book_busy),
    .portfolio_state(mock_portfolio_state),
    .depth_rd_addr(ema_rd_addr), .depth_rd_en(ema_rd_en), .depth_rd_data(64'd0),
    .m_axis_order_tdata(ema_tdata), .m_axis_order_tuser(ema_tuser),
    .m_axis_order_tvalid(ema_tvalid)
  );

  // Pairs spread DUT
  alpha_engine_core #(
    .EMA_SHIFT(EMA_SHIFT), .THRESHOLD(THRESHOLD),
    .STRATEGY_SEL(1), .PAIR_A(0), .PAIR_B(1), .LOT_SIZE(LOT_SIZE),
    .RATE_LIMIT(0)
  ) dut_spread (
    .core_clk(core_clk), .core_rst_n(core_rst_n),
    .tob_bid_price(tob_bid_price), .tob_bid_qty(tob_bid_qty),
    .tob_ask_price(tob_ask_price), .tob_ask_qty(tob_ask_qty),
    .tob_timestamp(tob_timestamp), .tob_updated(tob_updated),
    .book_busy(book_busy),
    .portfolio_state(mock_portfolio_state),
    .depth_rd_addr(spread_rd_addr), .depth_rd_en(spread_rd_en), .depth_rd_data(64'd0),
    .m_axis_order_tdata(spread_tdata), .m_axis_order_tuser(spread_tuser),
    .m_axis_order_tvalid(spread_tvalid)
  );

  // Orders captured from each DUT, with their direction and count
  trade_t ema_order    [0:63];
  logic   ema_dir      [0:63];
  int     ema_count;
  trade_t spread_order [0:63];
  logic   spread_dir   [0:63];
  int     spread_count;
  trade_t rl_order     [0:63];
  logic   rl_dir       [0:63];
  int     rl_count;
  trade_t built_order  [0:63];
  logic   built_dir    [0:63];
  int     built_count;

  int rl_start;     // rl_count at the start of a test
  int ema_start;    // ema_count at the start of a test
  int built_start;  // built_count at the start of a test

  // Order monitors, one per DUT
  always @(posedge core_clk) begin
    if (core_rst_n && rl_tvalid) begin
      rl_order[rl_count] = trade_t'(rl_tdata);
      rl_dir[rl_count]   = rl_tuser;
      rl_count           = rl_count + 1;
    end
    if (core_rst_n && built_tvalid) begin
      built_order[built_count] = trade_t'(built_tdata);
      built_dir[built_count]   = built_tuser;
      built_count              = built_count + 1;
    end
    if (core_rst_n && ema_tvalid) begin
      ema_order[ema_count] = trade_t'(ema_tdata);
      ema_dir[ema_count]   = ema_tuser;
      ema_count            = ema_count + 1;
    end
    if (core_rst_n && spread_tvalid) begin
      spread_order[spread_count] = trade_t'(spread_tdata);
      spread_dir[spread_count]   = spread_tuser;
      spread_count               = spread_count + 1;
    end
  end

  // Pulses tob_updated for one cycle, then waits for the pipeline to drain
  task automatic tob_update(input int          asset,
                            input logic [31:0] bid_price,
                            input logic [31:0] bid_qty,
                            input logic [31:0] ask_price,
                            input logic [31:0] ask_qty,
                            input logic [15:0] ts);
    @(negedge core_clk);
    tob_bid_price[asset] = bid_price;
    tob_bid_qty[asset]   = bid_qty;
    tob_ask_price[asset] = ask_price;
    tob_ask_qty[asset]   = ask_qty;
    tob_timestamp[asset] = ts;
    tob_updated          = '0;
    tob_updated[asset]   = 1'b1;
    @(negedge core_clk);
    tob_updated = '0;
    repeat (5) @(negedge core_clk);  // pipeline plus margin
  endtask

  // One strong buy signal (mid 100 against an EMA near 1000) on an asset. The next call starts
  // gap cycles after this one starts.
  task automatic buy_strobe(input int asset, input logic [15:0] ts, input int gap);
    @(negedge core_clk);
    tob_bid_price[asset] = 32'd95;
    tob_bid_qty[asset]   = 32'd500;
    tob_ask_price[asset] = 32'd105;
    tob_ask_qty[asset]   = 32'd500;
    tob_timestamp[asset] = ts;
    tob_updated          = '0;
    tob_updated[asset]   = 1'b1;
    @(negedge core_clk);
    tob_updated = '0;
    repeat (gap - 2) @(negedge core_clk);
  endtask

  // The ticker the engine attaches to an asset
  function automatic logic [63:0] ticker_of_asset(input int asset);
    case (asset)
      0:       return TICKER_AAPL;
      1:       return TICKER_MSFT;
      2:       return TICKER_AMZN;
      3:       return TICKER_GOOG;
      default: return TICKER_TSLA;
    endcase
  endfunction

  // Checks every field of a captured order
  task automatic expect_order(input string label, input trade_t o, input logic dir,
                              input logic exp_dir, input logic [31:0] exp_price,
                              input logic [31:0] exp_qty, input logic [63:0] exp_ticker,
                              input logic [15:0] exp_ts);
    check_int({label, " direction"}, int'(dir),         int'(exp_dir));
    check_int({label, " price"},     int'(o.price),     int'(exp_price));
    check_int({label, " quantity"},  int'(o.quantity),  int'(exp_qty));
    check_hex({label, " ticker"},    o.ticker,          exp_ticker);
    check_int({label, " timestamp"}, int'(o.timestamp), int'(exp_ts));
  endtask

  // Reset, then the tests in the order of the header list
  initial begin
    for (int i = 0; i < NUM_ASSETS; i++) begin
      tob_bid_price[i] = '0;
      tob_bid_qty[i]   = '0;
      tob_ask_price[i] = '0;
      tob_ask_qty[i]   = '0;
      tob_timestamp[i] = '0;
    end
    tob_updated  = '0;
    book_busy    = '0;
    ema_count    = 0;
    spread_count = 0;
    rl_count     = 0;
    built_count  = 0;

    core_rst_n = 1'b0;
    repeat (5) @(posedge core_clk);
    @(negedge core_clk);
    core_rst_n = 1'b1;
    repeat (2) @(posedge core_clk);

    // Phase A. EMA mean reversion on asset 2, which is outside the spread DUT's pair
    $display("\n[A] EMA mean reversion (asset 2)");

    // A1. The priming sample sets the average and emits nothing
    tob_update(2, 32'd990, 32'd500, 32'd1010, 32'd500, 16'h1001);
    check_int("A1 priming emits nothing", ema_count, 0);

    // A2. A flat market has delta 0, inside the threshold
    tob_update(2, 32'd990, 32'd500, 32'd1010, 32'd500, 16'h1002);
    check_int("A2 flat market emits nothing", ema_count, 0);

    // A3. Mid falls from 1000 to 500, delta -500, so BUY at the ask. The ask quantity 50 is
    // below LOT_SIZE, so the order is capped at 50 (A5).
    tob_update(2, 32'd490, 32'd500, 32'd510, 32'd50, 16'h1003);
    check_int("A3 collapse emits one order", ema_count, 1);
    expect_order("A3 buy", ema_order[0], ema_dir[0], DIR_BUY,
                 32'd510, 32'd50, TICKER_AMZN, 16'h1003);

    // A4. Mid rises to 2000 against an average of 968, delta +1032, so SELL at the bid.
    // The bid quantity 500 is above LOT_SIZE, so the order is the full lot.
    tob_update(2, 32'd1990, 32'd500, 32'd2010, 32'd500, 16'h1004);
    check_int("A4 spike emits one order", ema_count, 2);
    expect_order("A4 sell", ema_order[1], ema_dir[1], DIR_SELL,
                 32'd1990, 32'd100, TICKER_AMZN, 16'h1004);

    // A6. A strong buy signal with an empty ask side is suppressed
    tob_update(2, 32'd95, 32'd500, 32'd105, 32'd0, 16'h1005);
    check_int("A6 zero liquidity suppresses order", ema_count, 2);

    // A8. A strobe while the book is busy is ignored
    book_busy[2] = 1'b1;
    tob_update(2, 32'd1990, 32'd500, 32'd2010, 32'd500, 16'h1006);
    book_busy[2] = 1'b0;
    check_int("A8 book_busy masks the strobe", ema_count, 2);

    // B4. The spread DUT stayed silent through phase A, as asset 2 is not in its pair
    check_int("B4 spread DUT ignores non-pair asset", spread_count, 0);

    // A7. FS-7 latency. The order is issued exactly 4 cycles after the strobe.
    // The pipeline stages are select, mid and delta, write-back, and pack.
    $display("\n[A7] FS-7 latency check");
    @(negedge core_clk);
    tob_bid_price[2] = 32'd90;
    tob_bid_qty[2]   = 32'd500;
    tob_ask_price[2] = 32'd110;
    tob_ask_qty[2]   = 32'd500;
    tob_timestamp[2] = 16'h1007;
    tob_updated      = '0;
    tob_updated[2]   = 1'b1;
    @(negedge core_clk);  // posedge T consumed the strobe
    tob_updated = '0;
    check_int("A7 no order at T+1", int'(ema_tvalid), 0);
    @(negedge core_clk);  // cycle T+2
    check_int("A7 no order at T+2", int'(ema_tvalid), 0);
    @(negedge core_clk);  // cycle T+3
    check_int("A7 no order at T+3", int'(ema_tvalid), 0);
    @(negedge core_clk);  // cycle T+4
    check_int("A7 order valid at T+4 (FS-7 boundary)", int'(ema_tvalid), 1);
    repeat (5) @(negedge core_clk);

    // Phase B. Pairs spread on asset 0 against asset 1
    $display("\n[B] Pairs spread strategy (asset 0 vs asset 1)");

    // The pairs average is primed while asset 1's mid is still 0. A constant spread
    // first pulls it to the true spread.
    for (int i = 0; i < 60; i++) begin
      tob_update(0, 32'd995, 32'd300, 32'd1005, 32'd300, 16'h2000);
      tob_update(1, 32'd995, 32'd300, 32'd1005, 32'd300, 16'h2000);
    end

    // B1. A constant spread now produces no order
    spread_count = 0;
    tob_update(0, 32'd995, 32'd300, 32'd1005, 32'd300, 16'h2001);
    tob_update(1, 32'd995, 32'd300, 32'd1005, 32'd300, 16'h2001);
    check_int("B1 converged spread emits nothing", spread_count, 0);

    // B2. Asset 0 re-prices to 2000 while asset 1 holds at 1000. The spread jumps about +1000
    // above its mean, so asset 0 is rich and the order is a SELL of asset 0.
    spread_count = 0;
    tob_update(0, 32'd1995, 32'd300, 32'd2005, 32'd300, 16'h2002);
    check_int("B2 divergence emits one order", spread_count, 1);
    expect_order("B2 sell-rich", spread_order[0], spread_dir[0], DIR_SELL,
                 32'd1995, 32'd100, TICKER_AAPL, 16'h2002);

    // B3. Asset 0 falls to 100, the spread is far below its mean, so BUY asset 0
    spread_count = 0;
    tob_update(0, 32'd95, 32'd300, 32'd105, 32'd200, 16'h2003);
    check_int("B3 reversion emits one order", spread_count, 1);
    expect_order("B3 buy-cheap", spread_order[0], spread_dir[0], DIR_BUY,
                 32'd105, 32'd100, TICKER_AAPL, 16'h2003);

    // B5. Asset 1 re-prices to 2000 while asset 0 sits at 100, so the spread is far below its
    // mean and the order is a BUY of asset 0. Asset 1 caused it, so it carries asset 1's
    // timestamp and not asset 0's.
    spread_count = 0;
    tob_update(1, 32'd1995, 32'd300, 32'd2005, 32'd300, 16'h2004);
    check_int("B5 leg B update emits one order", spread_count, 1);
    expect_order("B5 buy-cheap, leg B trigger", spread_order[0], spread_dir[0], DIR_BUY,
                 32'd105, 32'd100, TICKER_AAPL, 16'h2004);

    // Phase C. Rate limit. The EMA of assets 3 and 4 is primed at mid 1000, so every later
    // strobe (mid 100) is a buy signal on both EMA DUTs.
    $display("\n[C] Rate limit (dut_rl RATE_LIMIT=%0d, dut_ema RATE_LIMIT=0)", RL);
    rl_start = rl_count;
    tob_update(3, 32'd990, 32'd500, 32'd1010, 32'd500, 16'h3000);
    tob_update(4, 32'd990, 32'd500, 32'd1010, 32'd500, 16'h3000);
    check_int("C0 priming emits nothing (rl)", rl_count - rl_start, 0);

    // C1. A second signal 10 cycles after an issued order is blocked
    rl_start  = rl_count;
    ema_start = ema_count;
    buy_strobe(3, 16'h3001, 10);
    buy_strobe(3, 16'h3002, 100);
    check_int("C1 rl: only the first order issues", rl_count - rl_start, 1);
    check_int("C1 no-limit DUT issues both",        ema_count - ema_start, 2);
    expect_order("C1 first order", rl_order[rl_start], rl_dir[rl_start], DIR_BUY,
                 32'd105, 32'd100, TICKER_GOOG, 16'h3001);

    // C2. A strobe at RATE_LIMIT + 3 cycles is blocked, and one at RATE_LIMIT + 4 is issued
    rl_start = rl_count;
    buy_strobe(3, 16'h3003, RL + 3);
    buy_strobe(3, 16'h3004, 100);
    check_int("C2 +43 cycles is blocked", rl_count - rl_start, 1);
    rl_start = rl_count;
    buy_strobe(3, 16'h3005, RL + 4);
    buy_strobe(3, 16'h3006, 100);
    check_int("C2 +44 cycles is issued", rl_count - rl_start, 2);
    expect_order("C2 second order", rl_order[rl_start + 1], rl_dir[rl_start + 1], DIR_BUY,
                 32'd105, 32'd100, TICKER_GOOG, 16'h3006);

    // C3. Asset 4 trades while asset 3 cools down, and asset 3 stays blocked
    rl_start = rl_count;
    buy_strobe(3, 16'h3007, 10);
    buy_strobe(4, 16'h3008, 10);
    buy_strobe(3, 16'h3009, 100);
    check_int("C3 asset 3 issues, asset 3 again blocked, asset 4 issues", rl_count - rl_start, 2);
    expect_order("C3 other asset", rl_order[rl_start + 1], rl_dir[rl_start + 1], DIR_BUY,
                 32'd105, 32'd100, TICKER_TSLA, 16'h3008);

    // C4. The strobes are 100 cycles apart but their timestamps only 4, as after a 16-bit wrap.
    // The cooldown counts cycles, so the second order issues.
    rl_start = rl_count;
    buy_strobe(3, 16'h4000, 100);
    buy_strobe(3, 16'h4004, 100);
    check_int("C4 wrapped timestamp difference still issues", rl_count - rl_start, 2);
    expect_order("C4 second order", rl_order[rl_start + 1], rl_dir[rl_start + 1], DIR_BUY,
                 32'd105, 32'd100, TICKER_GOOG, 16'h4004);

    // C5. With RATE_LIMIT 0, four signals 7 cycles apart all issue
    ema_start = ema_count;
    for (int k = 0; k < 4; k++) begin
      buy_strobe(3, 16'h5000 + 16'(k), (k == 3) ? 100 : 7);
    end
    check_int("C5 RATE_LIMIT=0 back-to-back all issue", ema_count - ema_start, 4);

    // C6. The test of C2 with the cooldown of the built chip. Earlier strobes may have started
    // it, so it is waited out first.
    repeat (BUILT_RATE_LIMIT + 4) @(negedge core_clk);
    built_start = built_count;
    buy_strobe(3, 16'h5100, BUILT_RATE_LIMIT + 3);
    buy_strobe(3, 16'h5101, 100);
    check_int("C6 built cooldown, +3 cycles past it is blocked", built_count - built_start, 1);
    built_start = built_count;
    buy_strobe(3, 16'h5102, BUILT_RATE_LIMIT + 4);
    buy_strobe(3, 16'h5103, 100);
    check_int("C6 built cooldown, +4 cycles past it is issued", built_count - built_start, 2);
    expect_order("C6 second order", built_order[built_start + 1], built_dir[built_start + 1],
                 DIR_BUY, 32'd105, 32'd100, TICKER_GOOG, 16'h5103);

    // Phase D. Cash gate. Asset 4 still gives dut_ema a buy signal, mid 100 against a high average.
    $display("\n[D] A BUY needs available_cash > 0");

    // D1. A BUY with no cash is not issued, and the same BUY with cash is
    mock_portfolio_state.available_cash = 64'd0;
    ema_start = ema_count;
    buy_strobe(4, 16'h6000, 100);
    check_int("D1 BUY with zero cash is not issued", ema_count - ema_start, 0);

    mock_portfolio_state.available_cash = 64'd1000000;
    ema_start = ema_count;
    buy_strobe(4, 16'h6001, 100);
    check_int("D1 same BUY with cash is issued", ema_count - ema_start, 1);

    // D2. The ticker is looked up for every asset. MSFT is the only one no other test trades.
    // Asset 1 has an average near 1000 from phase B, so mid 100 is a buy signal.
    ema_start = ema_count;
    buy_strobe(1, 16'h7000, 100);
    check_int("D2 asset 1 issues one order", ema_count - ema_start, 1);
    expect_order("D2 MSFT order", ema_order[ema_start], ema_dir[ema_start], DIR_BUY,
                 32'd105, 32'd100, TICKER_MSFT, 16'h7000);

    // D3. A delta of exactly THRESHOLD is not a sell, one more is. A reset clears the averages.
    // The priming sample sets the average to 1000, and the next mid 1100 moves it up by 6.
    $display("\n[D3] The sell threshold is strict");
    core_rst_n = 1'b0;
    repeat (5) @(posedge core_clk);
    @(negedge core_clk);
    core_rst_n = 1'b1;
    repeat (2) @(posedge core_clk);
    ema_start = ema_count;
    tob_update(2, 32'd990,  32'd500, 32'd1010, 32'd500, 16'h8001);
    tob_update(2, 32'd1090, 32'd500, 32'd1110, 32'd500, 16'h8002);
    check_int("D3 delta equal to THRESHOLD emits nothing", ema_count - ema_start, 0);
    tob_update(2, 32'd1097, 32'd500, 32'd1117, 32'd500, 16'h8003);
    check_int("D3 delta THRESHOLD + 1 sells", ema_count - ema_start, 1);

    // Phase E. Full-width values on every asset. The reset clears the averages, so each
    // asset starts unprimed. Prices run 0xAAAAAAAA and 0x55555555. The two prices of the first
    // strobe add up to 33 bits, which the work width must hold.
    $display("\n[E] Full-width values and book_busy on every asset");
    core_rst_n = 1'b0;
    repeat (5) @(posedge core_clk);
    @(negedge core_clk);
    core_rst_n = 1'b1;
    repeat (2) @(posedge core_clk);
    for (int a = 0; a < NUM_ASSETS; a++) begin
      ema_start = ema_count;

      // E1. The priming sample emits nothing
      tob_update(a, 32'hAAAA_AAAA, 32'hAAAA_AAAA, 32'hAAAA_AAAA, 32'hAAAA_AAAA, 16'hAAAA);
      check_int($sformatf("E1 asset%0d priming emits nothing", a), ema_count - ema_start, 0);

      // E2. A strong buy signal while this asset's book is busy is ignored
      book_busy[a] = 1'b1;
      tob_update(a, 32'h5555_5555, 32'h5555_5555, 32'h5555_5555, 32'h5555_5555, 16'h5555);
      book_busy[a] = 1'b0;
      check_int($sformatf("E2 asset%0d book_busy masks the strobe", a), ema_count - ema_start, 0);

      // E3. The same strobe with the book idle buys at the ask, capped at LOT_SIZE
      tob_update(a, 32'h5555_5555, 32'h5555_5555, 32'h5555_5555, 32'h5555_5555, 16'h5555);
      check_int($sformatf("E3 asset%0d buy count", a), ema_count - ema_start, 1);
      expect_order($sformatf("E3 asset%0d buy", a), ema_order[ema_start], ema_dir[ema_start],
                   DIR_BUY, 32'h5555_5555, 32'(LOT_SIZE), ticker_of_asset(a), 16'h5555);

      // E4. The mid rises back above the average, so SELL at the bid
      tob_update(a, 32'hAAAA_AAAA, 32'hAAAA_AAAA, 32'hAAAA_AAAA, 32'hAAAA_AAAA, 16'hAAAA);
      check_int($sformatf("E4 asset%0d sell count", a), ema_count - ema_start, 2);
      expect_order($sformatf("E4 asset%0d sell", a), ema_order[ema_start + 1],
                   ema_dir[ema_start + 1], DIR_SELL, 32'hAAAA_AAAA, 32'(LOT_SIZE),
                   ticker_of_asset(a), 16'hAAAA);

      // E5. A bid quantity with only high bits set still counts as liquidity
      tob_update(a, 32'hAAAA_AAAA, 32'h0001_0000, 32'hAAAA_AAAA, 32'hAAAA_AAAA, 16'hAAAB);
      check_int($sformatf("E5 asset%0d sell count", a), ema_count - ema_start, 3);
      expect_order($sformatf("E5 asset%0d sell", a), ema_order[ema_start + 2],
                   ema_dir[ema_start + 2], DIR_SELL, 32'hAAAA_AAAA, 32'(LOT_SIZE),
                   ticker_of_asset(a), 16'hAAAB);
    end

    // Phase F. Inventory skew. SKEW_SHIFT is 0, so the penalty is the net position of 40, below
    // THRESHOLD. It shifts the signal and must not shift the average.
    $display("\n[F] Inventory leans the signal, not the average");
    core_rst_n = 1'b0;
    repeat (5) @(posedge core_clk);
    @(negedge core_clk);
    core_rst_n = 1'b1;
    repeat (2) @(posedge core_clk);
    mock_portfolio_state.assets[2].net_position = 32'sd40;
    ema_start = ema_count;
    tob_update(2, 32'd990, 32'd500, 32'd1010, 32'd500, 16'hF001);
    for (int i = 0; i < 100; i++) begin
      tob_update(2, 32'd990, 32'd500, 32'd1010, 32'd500, 16'hF002);
    end

    // F1. A constant mid held for 100 updates leaves the average at the mid and emits nothing
    check_int("F1 average stays at the mid", int'(dut_ema.ema_avg[2]), 1000);
    check_int("F1 signal inside the threshold emits nothing", ema_count - ema_start, 0);

    // F2. A mid 61 above the average plus the penalty of 40 gives 101, so it sells
    tob_update(2, 32'd1051, 32'd500, 32'd1071, 32'd500, 16'hF003);
    check_int("F2 leaned sell count", ema_count - ema_start, 1);
    expect_order("F2 leaned sell", ema_order[ema_start], ema_dir[ema_start], DIR_SELL,
                 32'd1051, 32'd100, TICKER_AMZN, 16'hF003);
    mock_portfolio_state.assets[2].net_position = 32'sd0;

    // Summary
    $display("\n==================================================");
    $display("  alpha_engine_core_tb : %0d checks, %0d failures", checks, errors);
    $display("==================================================");
    if (errors == 0) begin
      $display("  RESULT: ALL TESTS PASSED");
      $finish;
    end else begin
      $display("  RESULT: TESTBENCH FAILED");
      $fatal(1, "%0d check(s) failed", errors);
    end
  end

  // Watchdog
  initial begin
    #2000000;
    $display("  [FAIL] watchdog timeout");
    $fatal(1, "watchdog timeout");
  end

endmodule
