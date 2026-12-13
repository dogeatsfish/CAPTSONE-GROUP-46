//==============================================================================
// portfolio_state_tb
//
// Testbench of portfolio_state, the tracker of cash, positions and profit.
//
// It sends trades into the DUT one at a time and reads the portfolio the DUT
// publishes. The expected cash, position, value, average price and realized
// profit are worked out by hand for each test and written in the checks.
//
// Tests
//   T1  Buy 100 AAPL, the first position of an asset
//   T2  Buy more AAPL at a higher price, the average entry price moves
//   T3  Sell part of the AAPL position, profit is realized
//   T4  Two MSFT buys eight cycles apart, the second reads what the first wrote
//   T5  Two MSFT sells eight cycles apart, profit is realized twice
//
// Clock is core_clk. The run takes about 170 cycles. The wait after a buy lets
// the divider finish the new average price.
//==============================================================================

`timescale 1ns/1ps

module portfolio_state_tb
  import ct_pkg::*;
  import ct_tb_pkg::*;
;

  logic               core_clk;
  logic               rst_n;
  logic [TRADE_W-1:0] s_axis_tx_tdata;
  logic               s_axis_tx_tuser;
  logic               s_axis_tx_tvalid;
  portfolio_state_t   m_portfolio_state;

  portfolio_state dut (
    .core_clk         (core_clk),
    .rst_n            (rst_n),
    .s_axis_tx_tdata  (s_axis_tx_tdata),
    .s_axis_tx_tuser  (s_axis_tx_tuser),
    .s_axis_tx_tvalid (s_axis_tx_tvalid),
    .m_portfolio_state(m_portfolio_state)
  );

  always #(CORE_PERIOD_NS/2.0) core_clk = ~core_clk;  // 225 MHz

  trade_t trade;  // the trade being sent

  // Sends one trade, one cycle of valid and one cycle of idle
  task automatic send_trade(
    input logic        is_buy,
    input logic [63:0] ticker,
    input logic [31:0] qty,
    input logic [31:0] price
  );
    trade.timestamp  = 16'h1234;
    trade.ticker     = ticker;
    trade.quantity   = qty;
    trade.price      = price;
    s_axis_tx_tdata  = trade;
    s_axis_tx_tuser  = is_buy;
    s_axis_tx_tvalid = 1'b1;
    @(posedge core_clk);
    s_axis_tx_tvalid = 1'b0;
    @(posedge core_clk);
  endtask

  initial begin
    core_clk         = 1'b0;
    rst_n            = 1'b0;
    s_axis_tx_tvalid = 1'b0;
    trade            = '0;
    s_axis_tx_tdata  = '0;
    s_axis_tx_tuser  = 1'b0;

    repeat (5) @(posedge core_clk);
    rst_n = 1'b1;
    @(posedge core_clk);

    // Initial cash
    check("Initial Cash is 10M", m_portfolio_state.available_cash === 64'd10_000_000);

    // T1. A first buy opens a position at the trade price and pays for it from the cash
    $display("\n[T1] Buy 100 AAPL @ 150");
    send_trade(DIR_BUY, "AAPL    ", 100, 150);

    repeat (40) @(posedge core_clk);  // wait for the divider

    check("Net Position == 100", m_portfolio_state.assets[0].net_position === 100);
    check("Total Value == 15000", m_portfolio_state.assets[0].total_position_value === 15000);
    check("Avg Price == 150", m_portfolio_state.assets[0].avg_entry_price === 150);
    check("Cash == 9,985,000", m_portfolio_state.available_cash === 64'd9_985_000);

    // T2. A second buy at a higher price raises the average entry price
    $display("\n[T2] Buy 100 AAPL @ 170");
    send_trade(DIR_BUY, "AAPL    ", 100, 170);

    repeat (40) @(posedge core_clk);

    check("Net Position == 200", m_portfolio_state.assets[0].net_position === 200);
    check("Total Value == 32000", m_portfolio_state.assets[0].total_position_value === 32000);
    check("Avg Price == 160", m_portfolio_state.assets[0].avg_entry_price === 160);
    check("Cash == 9,968,000", m_portfolio_state.available_cash === 64'd9_968_000);

    // T3. A partial sell realizes its profit over the average entry price
    $display("\n[T3] Sell 50 AAPL @ 200");
    send_trade(DIR_SELL, "AAPL    ", 50, 200);

    repeat (10) @(posedge core_clk);

    check("Net Position == 150", m_portfolio_state.assets[0].net_position === 150);
    check("Total Value == 24000", m_portfolio_state.assets[0].total_position_value === 24000);
    check("Realized PnL == 2000", m_portfolio_state.assets[0].realized_pnl === 2000);
    check("Cash == 9,978,000", m_portfolio_state.available_cash === 64'd9_978_000);

    // T4. Two buys of one asset eight cycles apart. The second reads the position the first wrote.
    $display("\n[T4] Buy 100 MSFT @ 50, then buy 100 MSFT @ 70 eight cycles later");
    send_trade(DIR_BUY, "MSFT    ", 100, 50);
    repeat (6) @(posedge core_clk);  // send_trade took 2 cycles, so 8 in all
    send_trade(DIR_BUY, "MSFT    ", 100, 70);

    repeat (40) @(posedge core_clk);

    check("T4 Net Position == 200", m_portfolio_state.assets[1].net_position === 200);
    check("T4 Total Value == 12000", m_portfolio_state.assets[1].total_position_value === 12000);
    check("T4 Avg Price == 60", m_portfolio_state.assets[1].avg_entry_price === 60);
    check("T4 Cash == 9,966,000", m_portfolio_state.available_cash === 64'd9_966_000);

    // T5. Two sells of one asset eight cycles apart each realize their profit
    $display("\n[T5] Sell 50 MSFT @ 80, then sell 50 MSFT @ 100 eight cycles later");
    send_trade(DIR_SELL, "MSFT    ", 50, 80);
    repeat (6) @(posedge core_clk);
    send_trade(DIR_SELL, "MSFT    ", 50, 100);

    repeat (10) @(posedge core_clk);

    check("T5 Net Position == 100", m_portfolio_state.assets[1].net_position === 100);
    check("T5 Total Value == 6000", m_portfolio_state.assets[1].total_position_value === 6000);
    check("T5 Realized PnL == 3000", m_portfolio_state.assets[1].realized_pnl === 3000);
    check("T5 Cash == 9,975,000", m_portfolio_state.available_cash === 64'd9_975_000);

    $display("\n==============================================================");
    $display("  portfolio_state : %0d checks, %0d failures", checks, errors);
    $display("==============================================================");
    $finish;
  end

endmodule
