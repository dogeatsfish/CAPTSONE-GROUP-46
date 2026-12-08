//==============================================================================
// Testbench: tb_pre_trade_risk_gateway
// Features: Cycle-accurate pipeline scoreboard, Back-to-back burst testing,
//           parallel constraint checking, and automated Pass/Fail flags.
//
// Two DUT instances see the same stimulus:
//   dut    : default parameters (blacklist empty)
//   dut_bl : BLACKLIST_N = 2, BLACKLIST = {"TSLA    ", "AMZN    "}
// The scoreboard checks both outputs exactly 5 cycles after every named order.
// dut_bl's expectation is dut's, except that blacklisted tickers are dropped.
//
// Test groups after the original TEST 1-7:
//   TEST 7b   kill switch stays latched after the input is released
//   TEST 8    corrupt-frame drop window (rx_error / parser_error, viol_crc),
//             including the window edges, retrigger and token refund
//   TEST 9    blacklist hit and miss, back-to-back, token refund
//   TEST 10   rate-limit refill timing measured against RATE_PERIOD
//==============================================================================
module tb_pre_trade_risk_gateway;
  import ct_pkg::*;
  // Parameters matching the DUT defaults
  localparam int MAX_QTY       = 32'd10_000;
  localparam int MAX_ORDER_VAL = 32'd1_000_000;
  localparam int RATE_TOKENS   = 16;
  localparam int RATE_PERIOD   = 225_000;
  localparam int CORRUPT_DROP_CYCLES = 64;
  localparam logic [63:0] BL_TICKER_0 = "TSLA    ";
  localparam logic [63:0] BL_TICKER_1 = "AMZN    ";
  // Clock and Reset
  logic core_clk;
  logic rst_n;
  // AXI4-Stream Inputs
  logic [TRADE_W-1:0] s_axis_order_tdata;
  logic               s_axis_order_tuser;
  logic               s_axis_order_tvalid;
  // Kill Inputs
  logic rx_error;
  logic parser_error;
  logic hw_kill_switch;
  // AXI4-Stream Outputs
  logic [TRADE_W-1:0] m_axis_tx_tdata;
  logic               m_axis_tx_tuser;
  logic               m_axis_tx_tvalid;
  logic [TRADE_W-1:0] bl_tx_tdata;
  logic               bl_tx_tuser;
  logic               bl_tx_tvalid;
  // Global Test Tracking
  int tests_passed = 0;
  int tests_failed = 0;
  bit all_tests_passed = 1;
  string current_test_name = "IDLE";
  logic  current_test_expected = 0;
  logic  current_bl_expected = 0;
  // DUT Instantiation
  pre_trade_risk_gateway #(
    .MAX_QTY(MAX_QTY),
    .MAX_ORDER_VAL(MAX_ORDER_VAL),
    .RATE_TOKENS(RATE_TOKENS),
    .RATE_PERIOD(RATE_PERIOD),
    .CORRUPT_DROP_CYCLES(CORRUPT_DROP_CYCLES)
  ) dut (
    .core_clk(core_clk),
    .rst_n(rst_n),
    .s_axis_order_tdata(s_axis_order_tdata),
    .s_axis_order_tuser(s_axis_order_tuser),
    .s_axis_order_tvalid(s_axis_order_tvalid),
    .rx_error(rx_error),
    .parser_error(parser_error),
    .hw_kill_switch(hw_kill_switch),
    .m_axis_tx_tdata(m_axis_tx_tdata),
    .m_axis_tx_tuser(m_axis_tx_tuser),
    .m_axis_tx_tvalid(m_axis_tx_tvalid)
  );
  pre_trade_risk_gateway #(
    .MAX_QTY(MAX_QTY),
    .MAX_ORDER_VAL(MAX_ORDER_VAL),
    .RATE_TOKENS(RATE_TOKENS),
    .RATE_PERIOD(RATE_PERIOD),
    .CORRUPT_DROP_CYCLES(CORRUPT_DROP_CYCLES),
    .BLACKLIST_N(2),
    .BLACKLIST('{BL_TICKER_0, BL_TICKER_1, 64'h0, 64'h0, 64'h0, 64'h0, 64'h0, 64'h0})
  ) dut_bl (
    .core_clk(core_clk),
    .rst_n(rst_n),
    .s_axis_order_tdata(s_axis_order_tdata),
    .s_axis_order_tuser(s_axis_order_tuser),
    .s_axis_order_tvalid(s_axis_order_tvalid),
    .rx_error(rx_error),
    .parser_error(parser_error),
    .hw_kill_switch(hw_kill_switch),
    .m_axis_tx_tdata(bl_tx_tdata),
    .m_axis_tx_tuser(bl_tx_tuser),
    .m_axis_tx_tvalid(bl_tx_tvalid)
  );
  // 225 MHz core clock (ct_pkg::CORE_PERIOD_NS)
  initial begin
    core_clk = 0;
    forever #(CORE_PERIOD_NS/2.0) core_clk = ~core_clk;
  end
  // Free-running cycle counter (posedges since time 0), used by TEST 10.
  longint unsigned cyc = 0;
  always @(posedge core_clk) cyc++;
  //==============================================================================
  // CYCLE-ACCURATE PIPELINE SCOREBOARD
  // Validates that outputs arrive exactly 5 cycles after input insertion.
  //==============================================================================
  typedef struct {
      string name;
      logic  expected;
      logic  expected_bl;
  } check_t;
  check_t check_pipe [0:5];
  always @(negedge core_clk) begin
      if (rst_n) begin
          // Shift the pipeline forward
          for (int i = 5; i > 0; i--) begin
              check_pipe[i] = check_pipe[i-1];
          end
          // Insert the current cycle's expectation
          check_pipe[0].name        = current_test_name;
          check_pipe[0].expected    = current_test_expected;
          check_pipe[0].expected_bl = current_bl_expected;
          // Check the tail of the pipe (Cycle 5 output)
          if (check_pipe[5].name != "IDLE") begin
              if (m_axis_tx_tvalid === check_pipe[5].expected) begin
                  $display("[PASS] %s | Expected=%b, Got=%b",
                            check_pipe[5].name, check_pipe[5].expected, m_axis_tx_tvalid);
                  tests_passed++;
              end else begin
                  $display("[FAIL] %s | Expected=%b, Got=%b",
                            check_pipe[5].name, check_pipe[5].expected, m_axis_tx_tvalid);
                  tests_failed++;
                  all_tests_passed = 0;
              end
              if (bl_tx_tvalid === check_pipe[5].expected_bl) begin
                  $display("[PASS] %s (blacklist DUT) | Expected=%b, Got=%b",
                            check_pipe[5].name, check_pipe[5].expected_bl, bl_tx_tvalid);
                  tests_passed++;
              end else begin
                  $display("[FAIL] %s (blacklist DUT) | Expected=%b, Got=%b",
                            check_pipe[5].name, check_pipe[5].expected_bl, bl_tx_tvalid);
                  tests_failed++;
                  all_tests_passed = 0;
              end
          end
      end else begin
          for (int i = 0; i < 6; i++) begin
              check_pipe[i].name = "IDLE";
              check_pipe[i].expected = 0;
              check_pipe[i].expected_bl = 0;
          end
      end
  end
  //==============================================================================
  // CHECK HELPER (non-scoreboard checks: counters, token bucket, timing)
  //==============================================================================
  task automatic check(input string name, input bit ok, input string detail = "");
    if (ok) begin
      $display("[PASS] %s %s", name, detail);
      tests_passed++;
    end else begin
      $display("[FAIL] %s %s", name, detail);
      tests_failed++;
      all_tests_passed = 0;
    end
  endtask
  //==============================================================================
  // TEST DRIVER TASKS
  // Drives data on negedge so the DUT properly captures it on the posedge.
  //==============================================================================
  // Sets the order inputs and the scoreboard expectation, without waiting.
  task set_trade(
    input string name,
    input logic [15:0] t_stamp,
    input logic [63:0] t_ticker,
    input logic [31:0] t_qty,
    input logic [31:0] t_price,
    input logic        t_user,
    input logic        expect_pass
  );
    begin
      current_test_name     = name;
      current_test_expected = expect_pass;
      current_bl_expected   = expect_pass &&
                              (t_ticker != BL_TICKER_0) && (t_ticker != BL_TICKER_1);
      s_axis_order_tvalid <= 1'b1;
      s_axis_order_tuser  <= t_user;
      // Pack struct bits: [143:128] Timestamp, [127:64] Ticker, [63:32] Qty, [31:0] Price
      s_axis_order_tdata  <= {t_stamp, t_ticker, t_qty, t_price};
    end
  endtask
  task drive_trade(
    input string name,
    input logic [15:0] t_stamp,
    input logic [63:0] t_ticker,
    input logic [31:0] t_qty,
    input logic [31:0] t_price,
    input logic        t_user,
    input logic        expect_pass
  );
    begin
      @(negedge core_clk);
      set_trade(name, t_stamp, t_ticker, t_qty, t_price, t_user, expect_pass);
    end
  endtask
  task drive_idle();
    begin
      @(negedge core_clk);
      current_test_name     = "IDLE";
      current_test_expected = 0;
      current_bl_expected   = 0;
      s_axis_order_tvalid <= 1'b0;
      s_axis_order_tdata  <= '0;
      s_axis_order_tuser  <= 1'b0;
    end
  endtask
  task do_reset();
    begin
      rst_n = 0;
      repeat(4) @(posedge core_clk);
      rst_n = 1;
      repeat(4) @(posedge core_clk);
    end
  endtask
  // One-cycle error pulse (rx_error if use_parser = 0, else parser_error),
  // then a valid order sampled k cycles after the pulse (k = 0: same cycle).
  task automatic corrupt_then_order(
    input string name,
    input bit    use_parser,
    input int    k,
    input logic  expect_pass
  );
    begin
      @(negedge core_clk);
      if (use_parser) parser_error = 1'b1; else rx_error = 1'b1;
      if (k == 0)
        set_trade(name, 16'h8000 + k[15:0], "IBM     ", 32'd100, 32'd100, 1'b1, expect_pass);
      for (int i = 1; i <= k; i++) begin
        @(negedge core_clk);
        if (i == 1) begin
          rx_error     = 1'b0;
          parser_error = 1'b0;
        end
        if (i == k)
          set_trade(name, 16'h8000 + k[15:0], "IBM     ", 32'd100, 32'd100, 1'b1, expect_pass);
      end
      drive_idle();
      rx_error     = 1'b0;
      parser_error = 1'b0;
      repeat(8) @(posedge core_clk);
    end
  endtask
  //==============================================================================
  // MAIN STIMULUS
  //==============================================================================
  int unsigned exp_drops;
  int unsigned tok_before;
  longint unsigned refill_cyc [2];
  initial begin
    // Init
    rst_n               = 0;
    rx_error            = 0;
    parser_error        = 0;
    hw_kill_switch      = 0;
    drive_idle();
    // Apply Reset
    #20;
    rst_n = 1;
    #20;
    $display("--- Starting Pre-Trade Risk Gateway Tests ---");
    // TEST 1: Valid Trade (Qty = 500, Price = 1000)
    drive_trade("TEST 1: Valid Trade", 16'h1111, "AAPL    ", 32'd500, 32'd1000, 1'b1, 1'b1);
    drive_idle();
    repeat(6) @(posedge core_clk);
    // TEST 2: Max Quantity Violation (Qty = 15,000 > 10,000)
    drive_trade("TEST 2: Max Qty Violation (15k shares)", 16'h2222, "MSFT    ", 32'd15000, 32'd10, 1'b1, 1'b0);
    drive_idle();
    repeat(6) @(posedge core_clk);
    // TEST 3: Max Value Violation (Qty = 2k, Price = 1000 -> 2,000,000 > 1,000,000)
    drive_trade("TEST 3: Max Value Violation ($2M Order)", 16'h3333, "TSLA    ", 32'd2000, 32'd1000, 1'b0, 1'b0);
    drive_idle();
    repeat(6) @(posedge core_clk);
    // TEST 4: Parallelization - Multiple simultaneous violations on one order
    // Qty = 15,000 (Fails) AND Value = 15,000,000 (Fails)
    drive_trade("TEST 4: Parallel Violations (Qty & Value)", 16'h4444, "META    ", 32'd15000, 32'd1000, 1'b1, 1'b0);
    drive_idle();
    repeat(6) @(posedge core_clk);
    // TEST 5: Pipeline Parallelization - Burst back-to-back trades without gaps
    $display("--- Starting Back-to-Back Pipeline Test ---");
    drive_trade("TEST 5A: Pipe Burst (Valid)",     16'h500A, "MSFT    ", 32'd100, 32'd100, 1'b1, 1'b1);
    drive_trade("TEST 5B: Pipe Burst (Qty Fail)",  16'h500B, "MSFT    ", 32'd20000, 32'd10, 1'b1, 1'b0);
    drive_trade("TEST 5C: Pipe Burst (Val Fail)",  16'h500C, "MSFT    ", 32'd2000, 32'd1000, 1'b1, 1'b0);
    drive_trade("TEST 5D: Pipe Burst (Valid)",     16'h500D, "MSFT    ", 32'd100, 32'd100, 1'b1, 1'b1);
    drive_idle();
    repeat(8) @(posedge core_clk);
    // Refill the token bucket by resetting the system before the burst
    do_reset();
    // TEST 6: Rate Limiter Exhaustion (Tokens = 16)
    $display("--- Starting Rate Limiter Token Burst ---");
    for (int i = 0; i < 16; i++) begin
      drive_trade($sformatf("TEST 6: Token Bucket Fill #%0d", i+1), 16'h6000+i, "NVDA    ", 32'd10, 32'd10, 1'b1, 1'b1);
    end
    // 17th consecutive order must drop
    drive_trade("TEST 6: Rate Limiter Exhausted (Fail)", 16'h60FF, "NVDA    ", 32'd10, 32'd10, 1'b1, 1'b0);
    drive_idle();
    repeat(10) @(posedge core_clk);
    // TEST 7: Hardware Kill Switch
    @(negedge core_clk);
    hw_kill_switch = 1'b1;
    drive_trade("TEST 7: HW Kill Switch Latched (Fail)", 16'h7777, "AMD     ", 32'd100, 32'd100, 1'b1, 1'b0);
    drive_idle();
    repeat(6) @(posedge core_clk);
    // TEST 7b: the kill switch latches. Releasing the input does not re-enable
    // trading; only reset does.
    @(negedge core_clk);
    hw_kill_switch = 1'b0;
    repeat(4) @(posedge core_clk);
    drive_trade("TEST 7b: Kill Switch Released, Still Latched (Fail)", 16'h7778, "AMD     ", 32'd100, 32'd100, 1'b1, 1'b0);
    drive_idle();
    repeat(6) @(posedge core_clk);
    do_reset();
    drive_trade("TEST 7b: After Reset, Trading Re-enabled", 16'h7779, "AMD     ", 32'd100, 32'd100, 1'b1, 1'b1);
    drive_idle();
    repeat(6) @(posedge core_clk);
    //==========================================================================
    // TEST 8: corrupt-frame drop window (viol_crc)
    //==========================================================================
    $display("--- Starting Corrupt-Frame Drop Tests ---");
    do_reset();
    exp_drops = 0;
    check("TEST 8: corrupt_drop_count is 0 after reset", dut.corrupt_drop_count == 0,
          $sformatf("(got %0d)", dut.corrupt_drop_count));
    // One good order first so the bucket is below full; a refunded drop must
    // then leave it unchanged (a full bucket would hide a missing refund).
    drive_trade("TEST 8: Pre-drop Valid Order", 16'h8001, "IBM     ", 32'd100, 32'd100, 1'b1, 1'b1);
    drive_idle();
    repeat(8) @(posedge core_clk);
    tok_before = dut.token_bucket;
    check("TEST 8: Bucket one below full before drop", tok_before == RATE_TOKENS - 1,
          $sformatf("(got %0d)", tok_before));
    // G-a: rx_error, order 10 cycles later -> dropped, counted, token refunded
    corrupt_then_order("TEST 8a: rx_error, Order +10 Cycles (Fail)", 1'b0, 10, 1'b0);
    exp_drops++;
    check("TEST 8a: corrupt_drop_count incremented", dut.corrupt_drop_count == exp_drops,
          $sformatf("(exp %0d got %0d)", exp_drops, dut.corrupt_drop_count));
    check("TEST 8a: Token refunded on corrupt drop", dut.token_bucket == tok_before,
          $sformatf("(exp %0d got %0d)", tok_before, dut.token_bucket));
    // G-b: order well after the window -> passes, not counted
    corrupt_then_order("TEST 8b: rx_error, Order +WINDOW+5 (Pass)", 1'b0, CORRUPT_DROP_CYCLES + 5, 1'b1);
    check("TEST 8b: corrupt_drop_count unchanged", dut.corrupt_drop_count == exp_drops,
          $sformatf("(exp %0d got %0d)", exp_drops, dut.corrupt_drop_count));
    // G-c: parser_error behaves the same as rx_error
    corrupt_then_order("TEST 8c: parser_error, Order +10 Cycles (Fail)", 1'b1, 10, 1'b0);
    exp_drops++;
    check("TEST 8c: corrupt_drop_count incremented", dut.corrupt_drop_count == exp_drops,
          $sformatf("(exp %0d got %0d)", exp_drops, dut.corrupt_drop_count));
    // G-d: order in the same cycle as the pulse -> dropped
    corrupt_then_order("TEST 8d: rx_error, Order Same Cycle (Fail)", 1'b0, 0, 1'b0);
    exp_drops++;
    corrupt_then_order("TEST 8d: parser_error, Order Same Cycle (Fail)", 1'b1, 0, 1'b0);
    exp_drops++;
    check("TEST 8d: corrupt_drop_count incremented twice", dut.corrupt_drop_count == exp_drops,
          $sformatf("(exp %0d got %0d)", exp_drops, dut.corrupt_drop_count));
    // Window edges: last dropped cycle is +CORRUPT_DROP_CYCLES, first passing
    // cycle is +CORRUPT_DROP_CYCLES+1.
    corrupt_then_order("TEST 8e: Order +WINDOW, Last Dropped Cycle (Fail)", 1'b0, CORRUPT_DROP_CYCLES, 1'b0);
    exp_drops++;
    corrupt_then_order("TEST 8e: Order +WINDOW+1, First Passing Cycle (Pass)", 1'b1, CORRUPT_DROP_CYCLES + 1, 1'b1);
    check("TEST 8e: corrupt_drop_count after edge cases", dut.corrupt_drop_count == exp_drops,
          $sformatf("(exp %0d got %0d)", exp_drops, dut.corrupt_drop_count));
    // Retrigger: a second pulse inside the window restarts it.
    @(negedge core_clk); rx_error = 1'b1;
    @(negedge core_clk); rx_error = 1'b0;
    repeat(CORRUPT_DROP_CYCLES - 14) @(negedge core_clk);
    corrupt_then_order("TEST 8f: Retriggered Window, Order +60 (Fail)", 1'b1, 60, 1'b0);
    exp_drops++;
    check("TEST 8f: corrupt_drop_count after retrigger", dut.corrupt_drop_count == exp_drops,
          $sformatf("(exp %0d got %0d)", exp_drops, dut.corrupt_drop_count));
    // Back-to-back orders straddling the window close.
    @(negedge core_clk); parser_error = 1'b1;
    @(negedge core_clk); parser_error = 1'b0;
    repeat(CORRUPT_DROP_CYCLES - 3) @(negedge core_clk);
    // The next negedge drive is sampled CORRUPT_DROP_CYCLES-1 cycles after the pulse.
    drive_trade("TEST 8g: Burst +WINDOW-1 (Fail)", 16'h8A01, "IBM     ", 32'd100, 32'd100, 1'b1, 1'b0);
    drive_trade("TEST 8g: Burst +WINDOW (Fail)",   16'h8A02, "IBM     ", 32'd100, 32'd100, 1'b1, 1'b0);
    drive_trade("TEST 8g: Burst +WINDOW+1 (Pass)", 16'h8A03, "IBM     ", 32'd100, 32'd100, 1'b1, 1'b1);
    drive_trade("TEST 8g: Burst +WINDOW+2 (Pass)", 16'h8A04, "IBM     ", 32'd100, 32'd100, 1'b1, 1'b1);
    drive_idle();
    repeat(8) @(posedge core_clk);
    exp_drops += 2;
    check("TEST 8g: corrupt_drop_count after burst", dut.corrupt_drop_count == exp_drops,
          $sformatf("(exp %0d got %0d)", exp_drops, dut.corrupt_drop_count));
    check("TEST 8: Blacklist DUT counts the same corrupt drops", dut_bl.corrupt_drop_count == exp_drops,
          $sformatf("(exp %0d got %0d)", exp_drops, dut_bl.corrupt_drop_count));
    // Non-corrupt drops are not counted as corrupt.
    drive_trade("TEST 8h: Max Qty Drop Outside Window (Fail)", 16'h8B01, "IBM     ", 32'd20000, 32'd1, 1'b1, 1'b0);
    drive_idle();
    repeat(8) @(posedge core_clk);
    check("TEST 8h: Max-qty drop not counted as corrupt", dut.corrupt_drop_count == exp_drops,
          $sformatf("(exp %0d got %0d)", exp_drops, dut.corrupt_drop_count));
    //==========================================================================
    // TEST 9: blacklist (dut_bl only; dut has an empty list)
    //==========================================================================
    $display("--- Starting Blacklist Tests ---");
    do_reset();
    drive_trade("TEST 9a: TSLA (dut Pass, dut_bl Fail)", 16'h9001, "TSLA    ", 32'd100, 32'd100, 1'b1, 1'b1);
    drive_idle();
    repeat(6) @(posedge core_clk);
    drive_trade("TEST 9b: MSFT (Both Pass)",             16'h9002, "MSFT    ", 32'd100, 32'd100, 1'b1, 1'b1);
    drive_idle();
    repeat(6) @(posedge core_clk);
    drive_trade("TEST 9c: AMZN (dut Pass, dut_bl Fail)", 16'h9003, "AMZN    ", 32'd100, 32'd100, 1'b0, 1'b1);
    drive_idle();
    repeat(6) @(posedge core_clk);
    // Near miss: one character different from a list entry.
    drive_trade("TEST 9d: TSLB Near Miss (Both Pass)",   16'h9004, "TSLB    ", 32'd100, 32'd100, 1'b1, 1'b1);
    drive_idle();
    repeat(6) @(posedge core_clk);
    // Back-to-back: per-cycle alignment of the 2-stage compare.
    drive_trade("TEST 9e: Burst TSLA",                   16'h9005, "TSLA    ", 32'd100, 32'd100, 1'b1, 1'b1);
    drive_trade("TEST 9e: Burst MSFT",                   16'h9006, "MSFT    ", 32'd100, 32'd100, 1'b1, 1'b1);
    drive_trade("TEST 9e: Burst AMZN",                   16'h9007, "AMZN    ", 32'd100, 32'd100, 1'b1, 1'b1);
    drive_trade("TEST 9e: Burst NVDA",                   16'h9008, "NVDA    ", 32'd100, 32'd100, 1'b1, 1'b1);
    drive_trade("TEST 9e: Burst TSLA Qty Fail",          16'h9009, "TSLA    ", 32'd20000, 32'd1, 1'b1, 1'b0);
    drive_idle();
    repeat(8) @(posedge core_clk);
    // 9 orders: dut used 8 tokens (one max-qty drop refunded); dut_bl passed
    // only MSFT x2, TSLB and NVDA, the rest are refunded.
    check("TEST 9: dut token bucket (8 consumed)", dut.token_bucket == RATE_TOKENS - 8,
          $sformatf("(exp %0d got %0d)", RATE_TOKENS - 8, dut.token_bucket));
    check("TEST 9: dut_bl token bucket (blacklist drops refunded)", dut_bl.token_bucket == RATE_TOKENS - 4,
          $sformatf("(exp %0d got %0d)", RATE_TOKENS - 4, dut_bl.token_bucket));
    check("TEST 9: Blacklist drops not counted as corrupt", dut_bl.corrupt_drop_count == 0,
          $sformatf("(got %0d)", dut_bl.corrupt_drop_count));
    //==========================================================================
    // TEST 10: rate-limit refill timing at RATE_PERIOD
    //==========================================================================
    $display("--- Starting Rate Limiter Refill Timing Test ---");
    do_reset();
    for (int i = 0; i < RATE_TOKENS; i++) begin
      drive_trade($sformatf("TEST 10: Drain #%0d", i+1), 16'hA000+i, "NVDA    ", 32'd10, 32'd10, 1'b1, 1'b1);
    end
    drive_idle();
    repeat(8) @(posedge core_clk);
    check("TEST 10: Bucket empty after drain", dut.token_bucket == 0,
          $sformatf("(got %0d)", dut.token_bucket));
    // A rate-limited order that also breaks another check must not be refunded
    // (it never consumed a token): the bucket stays at 0.
    drive_trade("TEST 10: Empty Bucket + Max Qty (Fail)", 16'hA0F0, "NVDA    ", 32'd20000, 32'd1, 1'b1, 1'b0);
    drive_idle();
    repeat(8) @(posedge core_clk);
    check("TEST 10: No refund for a rate-limited order", dut.token_bucket == 0,
          $sformatf("(got %0d)", dut.token_bucket));
    // Measure the refill period from two consecutive refill pulses.
    @(posedge dut.refill_pulse); refill_cyc[0] = cyc;
    @(posedge dut.refill_pulse); refill_cyc[1] = cyc;
    check("TEST 10: Refill period equals RATE_PERIOD cycles",
          refill_cyc[1] - refill_cyc[0] == RATE_PERIOD,
          $sformatf("(exp %0d got %0d)", RATE_PERIOD, refill_cyc[1] - refill_cyc[0]));
    repeat(2) @(posedge core_clk);   // the second refill lands one edge later
    check("TEST 10: Two refills banked two tokens", dut.token_bucket == 2,
          $sformatf("(got %0d)", dut.token_bucket));
    drive_trade("TEST 10: Spend Refill Token 1", 16'hA101, "NVDA    ", 32'd10, 32'd10, 1'b1, 1'b1);
    drive_trade("TEST 10: Spend Refill Token 2", 16'hA102, "NVDA    ", 32'd10, 32'd10, 1'b1, 1'b1);
    drive_trade("TEST 10: Empty Again (Fail)",   16'hA103, "NVDA    ", 32'd10, 32'd10, 1'b1, 1'b0);
    drive_idle();
    // Line up so the next drive_trade is sampled in the cycle just before the
    // refill pulse: at the negedge where cycle_cnt == RATE_PERIOD-2, the next
    // posedge samples cycle_cnt == RATE_PERIOD-1 with refill_pulse still 0.
    do @(negedge core_clk); while (dut.cycle_cnt != RATE_PERIOD - 2);
    drive_trade("TEST 10: One Cycle Before Refill (Fail)", 16'hA201, "NVDA    ", 32'd10, 32'd10, 1'b1, 1'b0);
    drive_trade("TEST 10: Refill Cycle (Pass)",            16'hA202, "NVDA    ", 32'd10, 32'd10, 1'b1, 1'b1);
    drive_trade("TEST 10: One Cycle After Refill (Fail)",  16'hA203, "NVDA    ", 32'd10, 32'd10, 1'b1, 1'b0);
    drive_idle();
    repeat(8) @(posedge core_clk);
    //==============================================================================
    // FINAL PASS/FAIL SUMMARY
    //==============================================================================
    $display("\n=================================================");
    $display("              SIMULATION SUMMARY                 ");
    $display("=================================================");
    $display(" Tests Passed : %0d", tests_passed);
    $display(" Tests Failed : %0d", tests_failed);
    $display("-------------------------------------------------");
    if (all_tests_passed && tests_passed > 0) begin
        $display(" >>>  FLAG: ALL TESTS PASSED SUCCESSFULLY!  <<<");
    end else begin
        $display(" >>>  FLAG: SOME TESTS FAILED. CHECK LOGS.  <<<");
    end
    $display("=================================================\n");
    // Machine-readable line in the shared format sim/run_all_tb.sh keys off.
    // Keep it: the regression treats a missing summary as a failure, so that a
    // bench which builds and runs but checks nothing cannot look green.
    $display("  tb_pre_trade_risk_gateway : %0d checks, %0d failures",
             tests_passed + tests_failed, tests_failed);
    $finish;
  end
endmodule
