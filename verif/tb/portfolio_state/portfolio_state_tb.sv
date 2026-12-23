//==============================================================================
// portfolio_state_tb
//
// Testbench of portfolio_state, the tracker of cash, positions and profit.
//
// It sends trades into the DUT one at a time and reads the portfolio the DUT
// publishes. The expected cash, position, value, average price and realized
// profit are worked out by hand for each test and written in the checks. After the accept edge
// the bus carries a different trade with valid low, so a late read of the bus shows.
//
// Tests
//   T1  Buy 100 AAPL, the first position of an asset
//   T2  Buy more AAPL at a higher price, the average entry price moves
//   T3  Sell part of the AAPL position, profit is realized
//   T4  Two MSFT buys eight cycles apart, the second reads what the first wrote
//   T5  Two MSFT sells eight cycles apart, profit is realized twice
//   T6  Sell a whole AMZN long at a loss, the position goes flat
//   T7  Sell more GOOG than the long holds, the position flips to short
//   T8  Buy back a whole TSLA short at a loss, the position goes flat
//   T9  Buy more AMZN than the short holds, the position flips to long
//   T10 A trade for an unknown ticker changes nothing, also with every field all ones
//   T11 TSLA with quantities and prices above 2^16, two buys then a sell at a loss and a
//       sell at a gain, so every partial product of the multiplier is nonzero
//   T12 Buy back part of the GOOG short, it stays short
//   T13 After a reset, a long and a short whose total value passes 2^32, so the divider needs
//       the upper half of its numerator
//
// Clock is core_clk. The run takes about 400 cycles. The wait after a buy lets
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
  logic [15:0] trade_ts = 16'h1234;  // timestamp field of the trades sent, not used by the DUT

  // Sends one trade, one cycle of valid and one cycle of idle. The bus changes 1 ns after a
  // rising edge, and the task takes two cycles from the edge it is called at.
  task automatic send_trade(
    input logic        is_buy,
    input logic [63:0] ticker,
    input logic [31:0] qty,
    input logic [31:0] price
  );
    #1;
    trade.timestamp  = trade_ts;
    trade.ticker     = ticker;
    trade.quantity   = qty;
    trade.price      = price;
    s_axis_tx_tdata  = trade;
    s_axis_tx_tuser  = is_buy;
    s_axis_tx_tvalid = 1'b1;
    @(posedge core_clk);
    #1;

    // A different trade that is never valid
    trade.ticker     = (ticker == "AAPL    ") ? "MSFT    " : "AAPL    ";
    trade.quantity   = qty + 32'd7;
    trade.price      = price + 32'd13;
    s_axis_tx_tdata  = trade;
    s_axis_tx_tuser  = !is_buy;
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
    #1;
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

    // T6. Selling the whole long closes it. The loss is realized and nothing is left.
    $display("\n[T6] Buy 100 AMZN @ 50, then sell 100 AMZN @ 40");
    send_trade(DIR_BUY, "AMZN    ", 100, 50);
    repeat (40) @(posedge core_clk);  // the divider finishes before the next trade
    send_trade(DIR_SELL, "AMZN    ", 100, 40);
    repeat (10) @(posedge core_clk);

    check_int("T6 Net Position == 0", m_portfolio_state.assets[2].net_position, 0);
    check_hex("T6 Total Value == 0", m_portfolio_state.assets[2].total_position_value, 64'd0);
    check_hex("T6 Avg Price == 0", 64'(m_portfolio_state.assets[2].avg_entry_price), 64'd0);
    check_hex("T6 Realized PnL == -1000", m_portfolio_state.assets[2].realized_pnl, -64'sd1000);
    check_hex("T6 Cash == 9,974,000", m_portfolio_state.available_cash, 64'd9_974_000);

    // T7. Selling more than the long holds closes it and opens a short of the rest at the sell price.
    $display("\n[T7] Buy 100 GOOG @ 50, then sell 150 GOOG @ 70");
    send_trade(DIR_BUY, "GOOG    ", 100, 50);
    repeat (40) @(posedge core_clk);
    send_trade(DIR_SELL, "GOOG    ", 150, 70);
    repeat (40) @(posedge core_clk);

    check_int("T7 Net Position == -50", m_portfolio_state.assets[3].net_position, -50);
    check_hex("T7 Total Value == 3500", m_portfolio_state.assets[3].total_position_value, 64'd3500);
    check_hex("T7 Avg Price == 70", 64'(m_portfolio_state.assets[3].avg_entry_price), 64'd70);
    check_hex("T7 Realized PnL == 2000", m_portfolio_state.assets[3].realized_pnl, 64'sd2000);
    check_hex("T7 Cash == 9,979,500", m_portfolio_state.available_cash, 64'd9_979_500);

    // T8. Buying back the whole short closes it. The loss is realized and nothing is left.
    $display("\n[T8] Sell 100 TSLA @ 80, then buy 100 TSLA @ 100");
    send_trade(DIR_SELL, "TSLA    ", 100, 80);
    repeat (40) @(posedge core_clk);
    send_trade(DIR_BUY, "TSLA    ", 100, 100);
    repeat (10) @(posedge core_clk);

    check_int("T8 Net Position == 0", m_portfolio_state.assets[4].net_position, 0);
    check_hex("T8 Total Value == 0", m_portfolio_state.assets[4].total_position_value, 64'd0);
    check_hex("T8 Avg Price == 0", 64'(m_portfolio_state.assets[4].avg_entry_price), 64'd0);
    check_hex("T8 Realized PnL == -2000", m_portfolio_state.assets[4].realized_pnl, -64'sd2000);
    check_hex("T8 Cash == 9,977,500", m_portfolio_state.available_cash, 64'd9_977_500);

    // T9. Buying more than the short holds closes it and opens a long of the rest at the buy price.
    // AMZN is flat from T6 with a realized loss of 1000.
    $display("\n[T9] Sell 100 AMZN @ 90, then buy 150 AMZN @ 70");
    send_trade(DIR_SELL, "AMZN    ", 100, 90);
    repeat (40) @(posedge core_clk);
    send_trade(DIR_BUY, "AMZN    ", 150, 70);
    repeat (40) @(posedge core_clk);

    check_int("T9 Net Position == 50", m_portfolio_state.assets[2].net_position, 50);
    check_hex("T9 Total Value == 3500", m_portfolio_state.assets[2].total_position_value, 64'd3500);
    check_hex("T9 Avg Price == 70", 64'(m_portfolio_state.assets[2].avg_entry_price), 64'd70);
    check_hex("T9 Realized PnL == 1000", m_portfolio_state.assets[2].realized_pnl, 64'sd1000);
    check_hex("T9 Cash == 9,976,000", m_portfolio_state.available_cash, 64'd9_976_000);

    // T10. A trade for a ticker the module does not know is dropped. Cash and positions stay.
    $display("\n[T10] Buy 10 XXXX @ 10");
    send_trade(DIR_BUY, "XXXX    ", 10, 10);
    repeat (40) @(posedge core_clk);

    check_hex("T10 Cash unchanged", m_portfolio_state.available_cash, 64'd9_976_000);
    check_int("T10 AAPL Position unchanged", m_portfolio_state.assets[0].net_position, 150);
    check_int("T10 MSFT Position unchanged", m_portfolio_state.assets[1].net_position, 100);
    check_int("T10 AMZN Position unchanged", m_portfolio_state.assets[2].net_position, 50);
    check_int("T10 GOOG Position unchanged", m_portfolio_state.assets[3].net_position, -50);
    check_int("T10 TSLA Position unchanged", m_portfolio_state.assets[4].net_position, 0);

    // The same with every field all ones, so each input bit of the trade is seen high
    trade_ts = 16'hFFFF;
    send_trade(DIR_BUY, 64'hFFFF_FFFF_FFFF_FFFF, 32'hFFFF_FFFF, 32'hFFFF_FFFF);
    repeat (40) @(posedge core_clk);
    trade_ts = 16'h1234;

    check_hex("T10 all-ones Cash unchanged", m_portfolio_state.available_cash, 64'd9_976_000);
    check_int("T10 all-ones AAPL Position unchanged", m_portfolio_state.assets[0].net_position, 150);
    check_int("T10 all-ones TSLA Position unchanged", m_portfolio_state.assets[4].net_position, 0);

    // T11. TSLA, flat with a realized loss of 2000 from T8. Quantities above 2^16 and prices
    // or price differences above 2^16 in size give every partial product of the multiplier
    // a nonzero value. Worked by hand, all values exact integers. The total value of the
    // position stays below 2^32 here, and T13 goes past it.
    //   Buy 100003 @ 21001    value 100003 * 21001 = 2,100,163,003
    //                         cash 9,976,000 - 2,100,163,003 = -2,090,187,003, avg 21001
    //   Buy 50001 @ 29999     value 50001 * 29999 = 1,499,979,999, net 150004
    //                         cash -3,590,167,002, total value 3,600,143,002
    //                         avg 3,600,143,002 / 150004 = 24000 (remainder 47002)
    //   Sell 70001 @ 12       price diff 12 - 24000 = -23988, a loss
    //                         pnl -23988 * 70001 = -1,679,183,988, realized -1,679,185,988
    //                         cost basis 24000 * 70001 = 1,680,024,000, total value 1,920,119,002
    //                         cash -3,590,167,002 + 12 * 70001 (840,012) = -3,589,326,990, net 80003
    //   Sell 70001 @ 100003   price diff 100003 - 24000 = 76003, a gain, the price is above 2^16
    //                         pnl 76003 * 70001 = 5,320,286,003, realized 3,641,100,015
    //                         total value 1,920,119,002 - 1,680,024,000 = 240,095,002
    //                         cash -3,589,326,990 + 100003 * 70001 (7,000,310,003) = 3,410,983,013, net 10002
    $display("\n[T11] TSLA operands above 2^16: buy 100003 @ 21001, buy 50001 @ 29999, sell 70001 @ 12, sell 70001 @ 100003");
    send_trade(DIR_BUY, "TSLA    ", 100003, 21001);
    repeat (40) @(posedge core_clk);

    check_int("T11 buy 1 Net Position == 100003", m_portfolio_state.assets[4].net_position, 100003);
    check_hex("T11 buy 1 Total Value == 2100163003", m_portfolio_state.assets[4].total_position_value, 64'd2_100_163_003);
    check_int("T11 buy 1 Avg Price == 21001", m_portfolio_state.assets[4].avg_entry_price, 21001);
    check_hex("T11 buy 1 Cash", m_portfolio_state.available_cash, -64'sd2_090_187_003);

    send_trade(DIR_BUY, "TSLA    ", 50001, 29999);
    repeat (40) @(posedge core_clk);

    check_int("T11 buy 2 Net Position == 150004", m_portfolio_state.assets[4].net_position, 150004);
    check_hex("T11 buy 2 Total Value == 3600143002", m_portfolio_state.assets[4].total_position_value, 64'd3_600_143_002);
    check_int("T11 buy 2 Avg Price == 24000", m_portfolio_state.assets[4].avg_entry_price, 24000);
    check_hex("T11 buy 2 Cash", m_portfolio_state.available_cash, -64'sd3_590_167_002);

    send_trade(DIR_SELL, "TSLA    ", 70001, 12);
    repeat (40) @(posedge core_clk);

    check_int("T11 sell 1 Net Position == 80003", m_portfolio_state.assets[4].net_position, 80003);
    check_hex("T11 sell 1 Total Value == 1920119002", m_portfolio_state.assets[4].total_position_value, 64'd1_920_119_002);
    check_int("T11 sell 1 Avg Price == 24000", m_portfolio_state.assets[4].avg_entry_price, 24000);
    check_hex("T11 sell 1 Realized PnL", m_portfolio_state.assets[4].realized_pnl, -64'sd1_679_185_988);
    check_hex("T11 sell 1 Cash", m_portfolio_state.available_cash, -64'sd3_589_326_990);

    send_trade(DIR_SELL, "TSLA    ", 70001, 100003);
    repeat (40) @(posedge core_clk);

    check_int("T11 sell 2 Net Position == 10002", m_portfolio_state.assets[4].net_position, 10002);
    check_hex("T11 sell 2 Total Value == 240095002", m_portfolio_state.assets[4].total_position_value, 64'd240_095_002);
    check_hex("T11 sell 2 Realized PnL", m_portfolio_state.assets[4].realized_pnl, 64'sd3_641_100_015);
    check_hex("T11 sell 2 Cash", m_portfolio_state.available_cash, 64'sd3_410_983_013);

    // T12. Buying back part of a short keeps it short. GOOG is short 50 at 70 from T7, with a
    // realized profit of 2000. Buy 20 @ 60 pays 1200, the profit grows by (70 - 60) * 20 = 200,
    // and the cost basis falls by 70 * 20 = 1400.
    $display("\n[T12] Buy 20 GOOG @ 60 against a short of 50");
    send_trade(DIR_BUY, "GOOG    ", 20, 60);
    repeat (10) @(posedge core_clk);

    check_int("T12 Net Position == -30", m_portfolio_state.assets[3].net_position, -30);
    check_hex("T12 Total Value == 2100", m_portfolio_state.assets[3].total_position_value, 64'd2100);
    check_int("T12 Avg Price == 70", m_portfolio_state.assets[3].avg_entry_price, 70);
    check_hex("T12 Realized PnL == 2200", m_portfolio_state.assets[3].realized_pnl, 64'sd2200);
    check_hex("T12 Cash, 1200 below the T11 cash", m_portfolio_state.available_cash, 64'sd3_410_981_813);

    // T13. A reset clears every asset and restores the cash. A total value of 2^32 or more
    // needs the upper half of the 64 bit numerator in the divider. Worked by hand.
    //   Buy 100003 @ 200001    value 100003 * 200001 = 20,000,700,003, avg 200001
    //                          cash 10,000,000 - 20,000,700,003 = -19,990,700,003
    //   Buy 50001 @ 300007     value 50001 * 300007 = 15,000,650,007, net 150004
    //                          total value 35,001,350,010, cash -34,991,350,010
    //                          avg 35,001,350,010 / 150004 = 233336 (remainder 16666)
    //   Sell 70001 @ 400000    pnl (400000 - 233336) * 70001 = 11,666,646,664
    //                          cost basis 233336 * 70001 = 16,333,753,336
    //                          total value 35,001,350,010 - 16,333,753,336 = 18,667,596,674
    //                          cash -34,991,350,010 + 400000 * 70001 (28,000,400,000) = -6,990,950,010
    //   The short side repeats the two opening trades as sells of MSFT.
    //   Sell 100003 @ 200001   total value 20,000,700,003, avg 200001
    //                          cash -6,990,950,010 + 20,000,700,003 = 13,009,749,993
    //   Sell 50001 @ 300007    total value 35,001,350,010, avg 233336, net -150004
    //                          cash 13,009,749,993 + 15,000,650,007 = 28,010,400,000
    $display("\n[T13] After a reset, AAPL long and MSFT short with a total value above 2^32");
    #1;
    rst_n = 1'b0;
    repeat (3) @(posedge core_clk);
    #1;
    rst_n = 1'b1;
    @(posedge core_clk);

    send_trade(DIR_BUY, "AAPL    ", 100003, 200001);
    repeat (40) @(posedge core_clk);

    check_hex("T13 buy 1 Total Value == 20000700003", m_portfolio_state.assets[0].total_position_value, 64'd20_000_700_003);
    check_int("T13 buy 1 Avg Price == 200001", m_portfolio_state.assets[0].avg_entry_price, 200001);
    check_hex("T13 buy 1 Cash", m_portfolio_state.available_cash, -64'sd19_990_700_003);

    send_trade(DIR_BUY, "AAPL    ", 50001, 300007);
    repeat (40) @(posedge core_clk);

    check_int("T13 buy 2 Net Position == 150004", m_portfolio_state.assets[0].net_position, 150004);
    check_hex("T13 buy 2 Total Value == 35001350010", m_portfolio_state.assets[0].total_position_value, 64'd35_001_350_010);
    check_int("T13 buy 2 Avg Price == 233336", m_portfolio_state.assets[0].avg_entry_price, 233336);
    check_hex("T13 buy 2 Cash", m_portfolio_state.available_cash, -64'sd34_991_350_010);

    send_trade(DIR_SELL, "AAPL    ", 70001, 400000);
    repeat (40) @(posedge core_clk);

    check_int("T13 sell Net Position == 80003", m_portfolio_state.assets[0].net_position, 80003);
    check_hex("T13 sell Total Value == 18667596674", m_portfolio_state.assets[0].total_position_value, 64'd18_667_596_674);
    check_int("T13 sell Avg Price == 233336", m_portfolio_state.assets[0].avg_entry_price, 233336);
    check_hex("T13 sell Realized PnL", m_portfolio_state.assets[0].realized_pnl, 64'sd11_666_646_664);
    check_hex("T13 sell Cash", m_portfolio_state.available_cash, -64'sd6_990_950_010);

    send_trade(DIR_SELL, "MSFT    ", 100003, 200001);
    repeat (40) @(posedge core_clk);

    check_int("T13 short 1 Net Position == -100003", m_portfolio_state.assets[1].net_position, -100003);
    check_hex("T13 short 1 Total Value == 20000700003", m_portfolio_state.assets[1].total_position_value, 64'd20_000_700_003);
    check_int("T13 short 1 Avg Price == 200001", m_portfolio_state.assets[1].avg_entry_price, 200001);
    check_hex("T13 short 1 Cash", m_portfolio_state.available_cash, 64'sd13_009_749_993);

    send_trade(DIR_SELL, "MSFT    ", 50001, 300007);
    repeat (40) @(posedge core_clk);

    check_int("T13 short 2 Net Position == -150004", m_portfolio_state.assets[1].net_position, -150004);
    check_hex("T13 short 2 Total Value == 35001350010", m_portfolio_state.assets[1].total_position_value, 64'd35_001_350_010);
    check_int("T13 short 2 Avg Price == 233336", m_portfolio_state.assets[1].avg_entry_price, 233336);
    check_hex("T13 short 2 Cash", m_portfolio_state.available_cash, 64'sd28_010_400_000);

    // The bus goes idle at zero, so the odd low bits of the last trade fall
    #1;
    s_axis_tx_tdata = '0;
    repeat (2) @(posedge core_clk);

    $display("\n==============================================================");
    $display("  portfolio_state : %0d checks, %0d failures", checks, errors);
    $display("==============================================================");
    $finish;
  end

endmodule
