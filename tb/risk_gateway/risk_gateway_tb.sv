//==============================================================================
// Testbench: tb_pre_trade_risk_gateway
// Features: Cycle-accurate pipeline scoreboard, Back-to-back burst testing,
//           parallel constraint checking, and automated Pass/Fail flags.
//
// Two DUT instances see the same stimulus:
//   dut    : default parameters (blacklist empty)
//   dut_bl : BLACKLIST_N = 2, BLACKLIST = {"TSLA    ", "AMZN    "}
// With tready high and no frame open, the scoreboard checks both outputs exactly
// 6 cycles after every named order. dut_bl's expectation is dut's, except that
// blacklisted tickers are dropped.
//
// Test groups after the original TEST 1-7:
//   TEST 7b   kill switch stays latched after the input is released
//   TEST 8    order queue: latency, TX busy, frame_good / frame_bad, push in the
//             pulse cycle, overflow, confirmed entries survive a flush, kill
//   TEST 9    blacklist hit and miss, back-to-back, token refund
//   TEST 10   rate-limit refill timing measured against RATE_PERIOD
//   TEST 11   token bucket with 32 and 1000 tokens (TODO "Token bucket breaks
//             at 32+ tokens")
// TEST 8 and 11 drive orders without a scoreboard name and watch the output
// with the tx monitor below (a model of the TX generator, set by tready).
//==============================================================================
module tb_pre_trade_risk_gateway;
  import ct_pkg::*;
  // Parameters matching the DUT defaults
  localparam int MAX_QTY       = 32'd10_000;
  localparam int MAX_ORDER_VAL = 32'd1_000_000;
  localparam int RATE_TOKENS   = 16;
  localparam int RATE_PERIOD   = ct_pkg::CORE_CLK_HZ / 1000;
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
  logic hw_kill_switch;
  // Frame verdict (parser model) and TX generator model
  logic frame_open;
  logic frame_good;
  logic frame_bad;
  logic tready;
  // AXI4-Stream Outputs
  logic [TRADE_W-1:0] m_axis_tx_tdata;
  logic               m_axis_tx_tuser;
  logic               m_axis_tx_tvalid;
  logic               queue_drop;
  logic [TRADE_W-1:0] bl_tx_tdata;
  logic               bl_tx_tuser;
  logic               bl_tx_tvalid;
  logic               bl_queue_drop;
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
    .RATE_PERIOD(RATE_PERIOD)
  ) dut (
    .core_clk(core_clk),
    .rst_n(rst_n),
    .s_axis_order_tdata(s_axis_order_tdata),
    .s_axis_order_tuser(s_axis_order_tuser),
    .s_axis_order_tvalid(s_axis_order_tvalid),
    .hw_kill_switch(hw_kill_switch),
    .frame_open(frame_open),
    .frame_good(frame_good),
    .frame_bad(frame_bad),
    .m_axis_tx_tdata(m_axis_tx_tdata),
    .m_axis_tx_tuser(m_axis_tx_tuser),
    .m_axis_tx_tvalid(m_axis_tx_tvalid),
    .m_axis_tx_tready(tready),
    .queue_drop(queue_drop)
  );
  pre_trade_risk_gateway #(
    .MAX_QTY(MAX_QTY),
    .MAX_ORDER_VAL(MAX_ORDER_VAL),
    .RATE_TOKENS(RATE_TOKENS),
    .RATE_PERIOD(RATE_PERIOD),
    .BLACKLIST_N(2),
    .BLACKLIST('{BL_TICKER_0, BL_TICKER_1, 64'h0, 64'h0, 64'h0, 64'h0, 64'h0, 64'h0})
  ) dut_bl (
    .core_clk(core_clk),
    .rst_n(rst_n),
    .s_axis_order_tdata(s_axis_order_tdata),
    .s_axis_order_tuser(s_axis_order_tuser),
    .s_axis_order_tvalid(s_axis_order_tvalid),
    .hw_kill_switch(hw_kill_switch),
    .frame_open(frame_open),
    .frame_good(frame_good),
    .frame_bad(frame_bad),
    .m_axis_tx_tdata(bl_tx_tdata),
    .m_axis_tx_tuser(bl_tx_tuser),
    .m_axis_tx_tvalid(bl_tx_tvalid),
    .m_axis_tx_tready(tready),
    .queue_drop(bl_queue_drop)
  );

  // Bucket-size instances (TEST 11): same stimulus, always ready, no frames.
  // The period is longer than the burst, so no refill lands mid-burst.
  localparam int T32_PERIOD  = 200;
  localparam int T1K_PERIOD  = 3000;
  logic [TRADE_W-1:0] t32_tdata, t1k_tdata;
  logic               t32_tuser, t1k_tuser, t32_tvalid, t1k_tvalid;
  logic               t32_qdrop, t1k_qdrop;
  pre_trade_risk_gateway #(
    .RATE_TOKENS(32), .RATE_PERIOD(T32_PERIOD)
  ) dut_t32 (
    .core_clk(core_clk), .rst_n(rst_n),
    .s_axis_order_tdata(s_axis_order_tdata),
    .s_axis_order_tuser(s_axis_order_tuser),
    .s_axis_order_tvalid(s_axis_order_tvalid),
    .hw_kill_switch(hw_kill_switch),
    .frame_open(1'b0), .frame_good(1'b0), .frame_bad(1'b0),
    .m_axis_tx_tdata(t32_tdata), .m_axis_tx_tuser(t32_tuser),
    .m_axis_tx_tvalid(t32_tvalid), .m_axis_tx_tready(1'b1),
    .queue_drop(t32_qdrop)
  );
  pre_trade_risk_gateway #(
    .RATE_TOKENS(1000), .RATE_PERIOD(T1K_PERIOD)
  ) dut_t1k (
    .core_clk(core_clk), .rst_n(rst_n),
    .s_axis_order_tdata(s_axis_order_tdata),
    .s_axis_order_tuser(s_axis_order_tuser),
    .s_axis_order_tvalid(s_axis_order_tvalid),
    .hw_kill_switch(hw_kill_switch),
    .frame_open(1'b0), .frame_good(1'b0), .frame_bad(1'b0),
    .m_axis_tx_tdata(t1k_tdata), .m_axis_tx_tuser(t1k_tuser),
    .m_axis_tx_tvalid(t1k_tvalid), .m_axis_tx_tready(1'b1),
    .queue_drop(t1k_qdrop)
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
  // Validates that outputs arrive exactly 6 cycles after input insertion
  // (tready high, no frame open).
  //==============================================================================
  typedef struct {
      string name;
      logic  expected;
      logic  expected_bl;
  } check_t;
  check_t check_pipe [0:6];
  always @(negedge core_clk) begin
      if (rst_n) begin
          // Shift the pipeline forward
          for (int i = 6; i > 0; i--) begin
              check_pipe[i] = check_pipe[i-1];
          end
          // Insert the current cycle's expectation
          check_pipe[0].name        = current_test_name;
          check_pipe[0].expected    = current_test_expected;
          check_pipe[0].expected_bl = current_bl_expected;
          // Check the tail of the pipe (Cycle 6 output)
          if (check_pipe[6].name != "IDLE") begin
              if (m_axis_tx_tvalid === check_pipe[6].expected) begin
                  $display("[PASS] %s | Expected=%b, Got=%b",
                            check_pipe[6].name, check_pipe[6].expected, m_axis_tx_tvalid);
                  tests_passed++;
              end else begin
                  $display("[FAIL] %s | Expected=%b, Got=%b",
                            check_pipe[6].name, check_pipe[6].expected, m_axis_tx_tvalid);
                  tests_failed++;
                  all_tests_passed = 0;
              end
              if (bl_tx_tvalid === check_pipe[6].expected_bl) begin
                  $display("[PASS] %s (blacklist DUT) | Expected=%b, Got=%b",
                            check_pipe[6].name, check_pipe[6].expected_bl, bl_tx_tvalid);
                  tests_passed++;
              end else begin
                  $display("[FAIL] %s (blacklist DUT) | Expected=%b, Got=%b",
                            check_pipe[6].name, check_pipe[6].expected_bl, bl_tx_tvalid);
                  tests_failed++;
                  all_tests_passed = 0;
              end
          end
      end else begin
          for (int i = 0; i < 7; i++) begin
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
  //==============================================================================
  // TX MONITOR (model of the TX generator, tready is set by the tests)
  // Samples at posedge, so it sees the values the DUT had before the edge.
  //==============================================================================
  int          mcyc = 0;                 // posedge counter
  int          in_cyc = -1;              // cycle of the first order input
  int          out_cyc = -1;             // cycle the output first showed valid
  int          taken_n = 0;              // orders taken (tvalid & tready)
  logic [15:0] taken_stamp [$];          // their timestamps, in order
  int          qdrop_n = 0;              // queue_drop pulses
  int          hold_fail = 0;            // output changed while waiting for tready
  bit          prev_hold = 0;
  logic [TRADE_W:0] prev_word;
  bit          saw_push_good = 0;        // an order was pushed in a frame_good cycle
  bit          saw_push_bad  = 0;        // ... or a frame_bad cycle
  int          t32_n = 0, t1k_n = 0;     // orders out of the bucket-size instances
  logic [15:0] t32_last = 0, t1k_last = 0;
  always @(posedge core_clk) begin
    if (!rst_n) begin
      prev_hold = 0;
    end else begin
      if (s_axis_order_tvalid && in_cyc < 0) in_cyc = mcyc;
      if (m_axis_tx_tvalid && out_cyc < 0)   out_cyc = mcyc;
      if (m_axis_tx_tvalid && tready) begin
        taken_n++;
        taken_stamp.push_back(m_axis_tx_tdata[143:128]);
      end
      if (queue_drop) qdrop_n++;
      if (prev_hold && !(m_axis_tx_tvalid && {m_axis_tx_tuser, m_axis_tx_tdata} == prev_word))
        hold_fail++;
      prev_hold = m_axis_tx_tvalid && !tready && !dut.viol_kill_switch;
      prev_word = {m_axis_tx_tuser, m_axis_tx_tdata};
      if (dut.push && frame_good) saw_push_good = 1;
      if (dut.push && frame_bad)  saw_push_bad  = 1;
      if (t32_tvalid) begin t32_n++; t32_last = t32_tdata[143:128]; end
      if (t1k_tvalid) begin t1k_n++; t1k_last = t1k_tdata[143:128]; end
    end
    mcyc++;
  end

  // Clears the monitor between tests.
  task mon_clear();
    begin
      taken_stamp.delete();
      taken_n = 0; qdrop_n = 0; hold_fail = 0;
      in_cyc = -1; out_cyc = -1;
      saw_push_good = 0; saw_push_bad = 0;
      t32_n = 0; t1k_n = 0;
    end
  endtask

  // One unnamed order (no scoreboard entry); the stamp tags it in the tx monitor.
  task send(input logic [15:0] stamp);
    begin
      @(negedge core_clk);
      s_axis_order_tvalid <= 1'b1;
      s_axis_order_tuser  <= 1'b1;
      s_axis_order_tdata  <= {stamp, "IBM     ", 32'd100, 32'd100};
    end
  endtask

  // n back-to-back orders with stamps base, base+1, ...
  task send_burst(input logic [15:0] base, input int n);
    begin
      for (int i = 0; i < n; i++) send(base + 16'(i));
      drive_idle();
    end
  endtask

  task idle(input int n);
    begin
      repeat (n) @(posedge core_clk);
    end
  endtask

  task frame_start();
    begin
      @(negedge core_clk);
      frame_open = 1'b1;
    end
  endtask

  // The frame ends: frame_open drops and the verdict pulses for one cycle.
  task frame_end(input bit good);
    begin
      @(negedge core_clk);
      frame_open = 1'b0;
      frame_good = good;
      frame_bad  = !good;
      @(negedge core_clk);
      frame_good = 1'b0;
      frame_bad  = 1'b0;
    end
  endtask

  // The taken stamps are exactly base, base+1, ... base+n-1, in order.
  function automatic bit taken_in_order(input logic [15:0] base, input int n);
    bit ok = (taken_stamp.size() == n);
    for (int i = 0; i < n && i < taken_stamp.size(); i++)
      if (taken_stamp[i] != base + 16'(i)) ok = 0;
    return ok;
  endfunction
  //==============================================================================
  // MAIN STIMULUS
  //==============================================================================
  longint unsigned refill_cyc [2];
  initial begin
    // Init
    rst_n               = 0;
    frame_open          = 0;
    frame_good          = 0;
    frame_bad           = 0;
    tready              = 1;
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
    // TEST 8: order queue
    //==========================================================================
    $display("--- Starting Order Queue Tests ---");
    // 8a: no frame open, tready high: out 6 cycles after the input.
    do_reset(); mon_clear();
    check("TEST 8a: corrupt_drop_count is 0 after reset", dut.corrupt_drop_count == 0,
          $sformatf("(got %0d)", dut.corrupt_drop_count));
    send(16'h8A01); drive_idle();
    idle(12);
    check("TEST 8a: Order taken once", taken_n == 1 && taken_in_order(16'h8A01, 1),
          $sformatf("(taken %0d)", taken_n));
    check("TEST 8a: Latency is 6 cycles", out_cyc - in_cyc == 6,
          $sformatf("(got %0d)", out_cyc - in_cyc));
    // 8a2: tready low: the order waits, tvalid and data hold, then it is taken.
    do_reset(); mon_clear();
    tready = 1'b0;
    send(16'h8A02); drive_idle();
    idle(20);
    check("TEST 8a2: Order waits for tready", dut.m_axis_tx_tvalid && taken_n == 0,
          $sformatf("(tvalid %b taken %0d)", dut.m_axis_tx_tvalid, taken_n));
    check("TEST 8a2: tdata stable while waiting", hold_fail == 0 &&
          dut.m_axis_tx_tdata[143:128] == 16'h8A02, $sformatf("(hold_fail %0d)", hold_fail));
    @(negedge core_clk); tready = 1'b1;
    idle(4);
    check("TEST 8a2: Taken after tready", taken_n == 1 && taken_in_order(16'h8A02, 1) &&
          !dut.m_axis_tx_tvalid, $sformatf("(taken %0d)", taken_n));
    tready = 1'b1;

    // 8b: TX busy for 80 cycles, 3 orders queue up and leave in order.
    do_reset(); mon_clear();
    tready = 1'b0;
    send_burst(16'h8B01, 3);
    idle(80);
    check("TEST 8b: Nothing taken while busy", taken_n == 0, $sformatf("(taken %0d)", taken_n));
    @(negedge core_clk); tready = 1'b1;
    idle(10);
    check("TEST 8b: 3 orders out in order, none lost", taken_in_order(16'h8B01, 3) &&
          qdrop_n == 0 && hold_fail == 0, $sformatf("(taken %0d qdrop %0d)", taken_n, qdrop_n));

    // 8c: frame open, 2 orders held, frame_good releases both in order.
    do_reset(); mon_clear();
    frame_start(); idle(2);
    send_burst(16'h8C01, 2);
    idle(15);
    check("TEST 8c: Held while the frame is open", taken_n == 0, $sformatf("(taken %0d)", taken_n));
    frame_end(1'b1);
    idle(10);
    check("TEST 8c: frame_good releases both in order", taken_in_order(16'h8C01, 2),
          $sformatf("(taken %0d)", taken_n));

    // 8d: frame open, 2 orders held, frame_bad drops both and refunds the tokens.
    do_reset(); mon_clear();
    frame_start(); idle(2);
    send_burst(16'h8D01, 2);
    idle(15);
    frame_end(1'b0);
    idle(10);
    check("TEST 8d: frame_bad drops both", taken_n == 0 && dut.wr_ptr == dut.conf_ptr,
          $sformatf("(taken %0d)", taken_n));
    check("TEST 8d: Both counted as corrupt drops", dut.corrupt_drop_count == 2 &&
          dut_bl.corrupt_drop_count == 2, $sformatf("(got %0d)", dut.corrupt_drop_count));
    // A late order of the bad frame (no new frame_open) is dropped.
    send(16'h8D10); drive_idle();
    idle(12);
    check("TEST 8d: Late order after frame_bad dropped", taken_n == 0 &&
          dut.corrupt_drop_count == 3, $sformatf("(taken %0d count %0d)", taken_n, dut.corrupt_drop_count));
    // Next frame, clean: the next order passes.
    frame_start(); frame_end(1'b1);
    send(16'h8D20); drive_idle();
    idle(12);
    check("TEST 8d: Order after next frame_open + frame_good passes",
          taken_in_order(16'h8D20, 1), $sformatf("(taken %0d)", taken_n));
    // Tokens: 3 refunded + 1 spent = 15 left, so 15 of 18 orders pass in a burst.
    mon_clear();
    send_burst(16'h8D40, 18);
    idle(14);
    check("TEST 8d: Refunds restored the bucket (exactly 15 of 18 pass)", taken_n == 15,
          $sformatf("(taken %0d)", taken_n));

    // 8e: push in the same cycle as the verdict pulse.
    do_reset(); mon_clear();
    frame_start(); idle(2);
    send(16'h8E01); drive_idle(); repeat (3) @(negedge core_clk);
    frame_open = 1'b0; frame_good = 1'b1;       // pulse lines up with the push
    @(negedge core_clk); frame_good = 1'b0;
    idle(10);
    check("TEST 8e: Push in the frame_good cycle is released",
          saw_push_good && taken_in_order(16'h8E01, 1),
          $sformatf("(push seen %b taken %0d)", saw_push_good, taken_n));
    do_reset(); mon_clear();
    frame_start(); idle(2);
    send(16'h8E02); drive_idle(); repeat (3) @(negedge core_clk);
    frame_open = 1'b0; frame_bad = 1'b1;
    @(negedge core_clk); frame_bad = 1'b0;
    idle(10);
    check("TEST 8e: Push in the frame_bad cycle is dropped",
          saw_push_bad && taken_n == 0 && dut.corrupt_drop_count == 1,
          $sformatf("(push seen %b taken %0d)", saw_push_bad, taken_n));
    check("TEST 8e: Its token is refunded", dut.token_bucket == RATE_TOKENS,
          $sformatf("(got %0d)", dut.token_bucket));

    // 8f: overflow. The output register holds 1 and the queue 8, so with tready
    // low the 10th back-to-back order is the first one dropped.
    do_reset(); mon_clear();
    tready = 1'b0;
    send_burst(16'h8F01, 12);
    idle(12);
    check("TEST 8f: queue_drop pulses once per dropped order", qdrop_n == 3,
          $sformatf("(got %0d)", qdrop_n));
    check("TEST 8f: Dropped orders refunded", dut.token_bucket == RATE_TOKENS - 9,
          $sformatf("(got %0d)", dut.token_bucket));
    @(negedge core_clk); tready = 1'b1;
    idle(14);
    check("TEST 8f: The first 9 orders leave in order", taken_in_order(16'h8F01, 9),
          $sformatf("(taken %0d)", taken_n));
    check("TEST 8f: Overflow is not a corrupt drop", dut.corrupt_drop_count == 0,
          $sformatf("(got %0d)", dut.corrupt_drop_count));

    // 8g: confirmed entries ahead of a bad frame's entries survive the flush.
    do_reset(); mon_clear();
    tready = 1'b0;
    send_burst(16'h8001, 2);                    // confirmed (1 in the output reg)
    idle(10);                                   // let them reach the queue first
    frame_start(); idle(2);
    send_burst(16'h8011, 3);                    // held
    idle(10);
    frame_end(1'b0);
    idle(6);
    check("TEST 8g: Only the confirmed entry is left in the queue",
          dut.wr_ptr - dut.rd_ptr == 1 && dut.corrupt_drop_count == 3,
          $sformatf("(occupancy %0d count %0d)", dut.wr_ptr - dut.rd_ptr, dut.corrupt_drop_count));
    @(negedge core_clk); tready = 1'b1;
    idle(10);
    check("TEST 8g: Confirmed orders leave, held ones do not", taken_in_order(16'h8001, 2),
          $sformatf("(taken %0d)", taken_n));
    check("TEST 8g: Flushed tokens refunded", dut.token_bucket == RATE_TOKENS - 2,
          $sformatf("(got %0d)", dut.token_bucket));

    // 8h: kill switch empties the queue; nothing leaves afterwards.
    do_reset(); mon_clear();
    tready = 1'b0;
    send_burst(16'h8801, 3);
    idle(10);
    frame_start(); idle(2);
    send_burst(16'h8811, 2);
    idle(8);
    check("TEST 8h: Orders queued before the kill", dut.wr_ptr != 0 && dut.m_axis_tx_tvalid);
    @(negedge core_clk); hw_kill_switch = 1'b1;
    idle(4);
    check("TEST 8h: Kill clears queue and output",
          dut.rd_ptr == 0 && dut.conf_ptr == 0 && dut.wr_ptr == 0 && !dut.m_axis_tx_tvalid);
    @(negedge core_clk); tready = 1'b1;
    frame_end(1'b1);
    send(16'h8821); drive_idle();
    idle(14);
    check("TEST 8h: Nothing leaves after the kill", taken_n == 0,
          $sformatf("(taken %0d)", taken_n));
    @(negedge core_clk); hw_kill_switch = 1'b0;
    do_reset();
    check("TEST 8: Blacklist DUT saw no corrupt drops from the kill test",
          dut_bl.corrupt_drop_count == 0);
    // Non-corrupt drops are not counted as corrupt.
    mon_clear();
    drive_trade("TEST 8i: Max Qty Drop (Fail)", 16'h8B01, "IBM     ", 32'd20000, 32'd1, 1'b1, 1'b0);
    drive_idle();
    repeat(8) @(posedge core_clk);
    check("TEST 8i: Max-qty drop not counted as corrupt", dut.corrupt_drop_count == 0,
          $sformatf("(got %0d)", dut.corrupt_drop_count));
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
    //==========================================================================
    // TEST 11: token bucket with 32 and 1000 tokens
    //==========================================================================
    $display("--- Starting Token Bucket Size Tests ---");
    do_reset(); mon_clear();
    send_burst(16'hB000, 40);
    idle(14);
    check("TEST 11: 32 tokens, exactly 32 of 40 back-to-back orders pass",
          t32_n == 32 && t32_last == 16'hB000 + 16'd31, $sformatf("(got %0d)", t32_n));
    check("TEST 11: 32 tokens, bucket empty", dut_t32.token_bucket == 0,
          $sformatf("(got %0d)", dut_t32.token_bucket));
    check("TEST 11: 1000 tokens, all 40 orders pass", t1k_n == 40, $sformatf("(got %0d)", t1k_n));
    @(posedge dut_t32.refill_pulse); idle(3);
    check("TEST 11: 32 tokens, one refill restores one token", dut_t32.token_bucket == 1,
          $sformatf("(got %0d)", dut_t32.token_bucket));
    mon_clear();
    send_burst(16'hB100, 2);
    idle(14);
    check("TEST 11: 32 tokens, the refilled token passes one order", t32_n == 1,
          $sformatf("(got %0d)", t32_n));
    idle(36 * T32_PERIOD);
    check("TEST 11: 32 tokens, bucket saturates at 32", dut_t32.token_bucket == 32,
          $sformatf("(got %0d)", dut_t32.token_bucket));
    idle(2 * T32_PERIOD);
    check("TEST 11: 32 tokens, bucket stays at 32", dut_t32.token_bucket == 32,
          $sformatf("(got %0d)", dut_t32.token_bucket));
    do_reset(); mon_clear();
    send_burst(16'hC000, 1010);
    idle(14);
    check("TEST 11: 1000 tokens, exactly 1000 of 1010 orders pass",
          t1k_n == 1000 && t1k_last == 16'hC000 + 16'd999, $sformatf("(got %0d)", t1k_n));
    check("TEST 11: 1000 tokens, bucket empty", dut_t1k.token_bucket == 0,
          $sformatf("(got %0d)", dut_t1k.token_bucket));
    @(posedge dut_t1k.refill_pulse); idle(3);
    check("TEST 11: 1000 tokens, one refill restores one token", dut_t1k.token_bucket == 1,
          $sformatf("(got %0d)", dut_t1k.token_bucket));
    mon_clear();
    send_burst(16'hC400, 2);
    idle(14);
    check("TEST 11: 1000 tokens, the refilled token passes one order", t1k_n == 1,
          $sformatf("(got %0d)", t1k_n));
    check("TEST 11: No unexpected queue drops", !t32_qdrop && !t1k_qdrop);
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
