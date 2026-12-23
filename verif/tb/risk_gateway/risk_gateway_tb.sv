//==============================================================================
// tb_pre_trade_risk_gateway
//
// Tests pre_trade_risk_gateway, which checks each order against the risk limits and
// holds it in a queue until the parser confirms its frame.
//
// Several gateways see the same stimulus. dut has the default parameters. dut_bl has a
// blacklist of TSLA and AMZN. dut_t32 and dut_t1k have 32 and 1000 tokens. A pipeline
// scoreboard checks dut and dut_bl exactly 6 cycles after every named order, with tready
// high and no frame open. Orders without a name are watched by a model of the TX generator
// and by counters read from the DUT.
//
// Tests.
//   T1 to T4    one valid order, and orders that break the quantity or value limit
//   T5          back-to-back orders, valid and invalid
//   T6          the rate limiter after 16 orders
//   T7          the kill switch stays latched until reset
//   T8a to T8i  order queue latency, TX busy, frame verdicts, overflow, flush and kill
//   T9          blacklist hit and miss, back-to-back, token refund
//   T10         refill timing measured against RATE_PERIOD
//   T11         token bucket with 32 and 1000 tokens
//   T13         a rate-rejected order takes no token, even while a flush refunds
//
// Clock is core_clk. The bench runs about 690,000 cycles, almost all of them in T10,
// which waits for three refill periods. A watchdog fails it at 10 ms.
// See TODO.md, "PCIe register file and OUCH ingress".
//==============================================================================

module tb_pre_trade_risk_gateway;
  import ct_pkg::*;
  import ct_tb_pkg::*;

  // Parameters of dut and dut_bl. The limits are the DUT defaults.
  localparam int          MAX_QTY       = 32'd10_000;
  localparam int          MAX_ORDER_VAL = 32'd1_000_000;
  localparam int          RATE_TOKENS   = 16;
  localparam int          RATE_PERIOD   = ct_pkg::CORE_CLK_HZ / 1000;
  localparam logic [63:0] BL_TICKER_0   = "TSLA    ";  // blacklisted in dut_bl
  localparam logic [63:0] BL_TICKER_1   = "AMZN    ";  // blacklisted in dut_bl
  localparam logic [63:0] BL_TICKER_2   = "GOOG    ";  // blacklisted in dut_bl
  localparam logic [63:0] BL_TICKER_3   = "NFLX    ";  // blacklisted in dut_bl
  localparam logic [63:0] BL_TICKER_4   = "ORCL    ";  // blacklisted in dut_bl
  localparam logic [63:0] BL_TICKER_5   = "INTC    ";  // blacklisted in dut_bl
  localparam logic [63:0] BL_TICKER_6   = "QCOM    ";  // blacklisted in dut_bl
  localparam logic [63:0] BL_TICKER_7   = 64'hFFFF_FFFF_FFFF_FFFF;  // blacklisted in dut_bl, every bit set

  // Refill periods of dut_t32 and dut_t1k. Each is longer than a burst, so no refill lands mid-burst.
  localparam int T32_PERIOD = 200;
  localparam int T1K_PERIOD = 3000;

  // Clock and reset
  logic core_clk;
  logic rst_n;

  // Order input
  logic [TRADE_W-1:0] s_axis_order_tdata;
  logic               s_axis_order_tuser;
  logic               s_axis_order_tvalid;

  // Kill input
  logic hw_kill_switch;

  // Frame verdict (parser model) and TX generator model
  logic frame_open;
  logic frame_good;
  logic frame_bad;
  logic tready;

  // Outputs of dut
  logic [TRADE_W-1:0] m_axis_tx_tdata;
  logic               m_axis_tx_tuser;
  logic               m_axis_tx_tvalid;
  logic               queue_drop;

  // Outputs of dut_bl
  logic [TRADE_W-1:0] bl_tx_tdata;
  logic               bl_tx_tuser;
  logic               bl_tx_tvalid;
  logic               bl_queue_drop;

  // Outputs of dut_t32 and dut_t1k
  logic [TRADE_W-1:0] t32_tdata;
  logic               t32_tuser;
  logic               t32_tvalid;
  logic               t32_queue_drop;
  logic [TRADE_W-1:0] t1k_tdata;
  logic               t1k_tuser;
  logic               t1k_tvalid;
  logic               t1k_queue_drop;

  // What the scoreboard expects of the order driven now
  string current_test_name     = "IDLE";  // name of the order, IDLE when none
  logic  current_test_expected = 0;       // dut passes it
  logic  current_bl_expected   = 0;       // dut_bl passes it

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
    .BLACKLIST_N(8),
    .BLACKLIST('{BL_TICKER_0, BL_TICKER_1, BL_TICKER_2, BL_TICKER_3,
                 BL_TICKER_4, BL_TICKER_5, BL_TICKER_6, BL_TICKER_7})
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

  // dut_t32 and dut_t1k, always ready and with no frames. dut_t1k has no quantity cap (all
  // ones as an unsigned compare), so a full-width quantity reaches its output.
  pre_trade_risk_gateway #(
    .RATE_TOKENS(32),
    .RATE_PERIOD(T32_PERIOD)
  ) dut_t32 (
    .core_clk(core_clk),
    .rst_n(rst_n),
    .s_axis_order_tdata(s_axis_order_tdata),
    .s_axis_order_tuser(s_axis_order_tuser),
    .s_axis_order_tvalid(s_axis_order_tvalid),
    .hw_kill_switch(hw_kill_switch),
    .frame_open(1'b0),
    .frame_good(1'b0),
    .frame_bad(1'b0),
    .m_axis_tx_tdata(t32_tdata),
    .m_axis_tx_tuser(t32_tuser),
    .m_axis_tx_tvalid(t32_tvalid),
    .m_axis_tx_tready(1'b1),
    .queue_drop(t32_queue_drop)
  );

  pre_trade_risk_gateway #(
    .MAX_QTY(-1),
    .RATE_TOKENS(1000),
    .RATE_PERIOD(T1K_PERIOD)
  ) dut_t1k (
    .core_clk(core_clk),
    .rst_n(rst_n),
    .s_axis_order_tdata(s_axis_order_tdata),
    .s_axis_order_tuser(s_axis_order_tuser),
    .s_axis_order_tvalid(s_axis_order_tvalid),
    .hw_kill_switch(hw_kill_switch),
    .frame_open(1'b0),
    .frame_good(1'b0),
    .frame_bad(1'b0),
    .m_axis_tx_tdata(t1k_tdata),
    .m_axis_tx_tuser(t1k_tuser),
    .m_axis_tx_tvalid(t1k_tvalid),
    .m_axis_tx_tready(1'b1),
    .queue_drop(t1k_queue_drop)
  );

  // Core clock
  initial begin
    core_clk = 0;
    forever #(CORE_PERIOD_NS/2.0) core_clk = ~core_clk;
  end

  // Cycle counter, posedges since time 0, used by T10
  longint unsigned sim_cycle = 0;

  always @(posedge core_clk) begin
    sim_cycle++;
  end

  // Pipeline scoreboard. Each order's expectation is shifted down a 6 stage pipe, and the
  // outputs of dut and dut_bl are checked when it reaches the end.
  typedef struct {
    string name;         // test name, IDLE when no order
    logic  expected;     // dut passes it
    logic  expected_bl;  // dut_bl passes it
  } pipe_entry_t;

  pipe_entry_t check_pipe [0:6];

  always @(negedge core_clk) begin
    if (rst_n) begin
      // Shift the pipeline forward
      for (int i = 6; i > 0; i--) begin
        check_pipe[i] = check_pipe[i-1];
      end

      // Insert the expectation of this cycle
      check_pipe[0].name        = current_test_name;
      check_pipe[0].expected    = current_test_expected;
      check_pipe[0].expected_bl = current_bl_expected;

      // Check the tail of the pipe
      if (check_pipe[6].name != "IDLE") begin
        check(check_pipe[6].name, m_axis_tx_tvalid === check_pipe[6].expected,
              $sformatf("| Expected=%b, Got=%b", check_pipe[6].expected, m_axis_tx_tvalid));
        check($sformatf("%s (blacklist DUT)", check_pipe[6].name),
              bl_tx_tvalid === check_pipe[6].expected_bl,
              $sformatf("| Expected=%b, Got=%b", check_pipe[6].expected_bl, bl_tx_tvalid));
      end
    end else begin
      for (int i = 0; i < 7; i++) begin
        check_pipe[i].name        = "IDLE";
        check_pipe[i].expected    = 0;
        check_pipe[i].expected_bl = 0;
      end
    end
  end

  // Test driver tasks. Orders change on the negedge, so the DUT captures them on the posedge.

  // True if dut_bl lists the ticker
  function automatic bit is_blacklisted(input logic [63:0] ticker);
    return ticker inside {BL_TICKER_0, BL_TICKER_1, BL_TICKER_2, BL_TICKER_3,
                          BL_TICKER_4, BL_TICKER_5, BL_TICKER_6, BL_TICKER_7};
  endfunction

  // Sets the order inputs and the scoreboard expectation, without waiting
  task set_trade(
    input string       name,
    input logic [15:0] trade_stamp,
    input logic [63:0] ticker,
    input logic [31:0] qty,
    input logic [31:0] price,
    input logic        user,
    input logic        expect_pass
  );
    begin
      current_test_name     = name;
      current_test_expected = expect_pass;
      current_bl_expected   = expect_pass && !is_blacklisted(ticker);
      s_axis_order_tvalid <= 1'b1;
      s_axis_order_tuser  <= user;
      s_axis_order_tdata  <= {trade_stamp, ticker, qty, price};  // trade_t, so the stamp is bits [143:128]
    end
  endtask

  task drive_trade(
    input string       name,
    input logic [15:0] trade_stamp,
    input logic [63:0] ticker,
    input logic [31:0] qty,
    input logic [31:0] price,
    input logic        user,
    input logic        expect_pass
  );
    begin
      @(negedge core_clk);
      set_trade(name, trade_stamp, ticker, qty, price, user, expect_pass);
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

  // TX monitor. It models the TX generator, and tready is set by the tests. It samples at
  // posedge, so it sees the values the DUT had before the edge.
  int               monitor_cycle    = 0;   // posedge counter
  int               first_in_cycle   = -1;  // cycle of the first order input
  int               first_out_cycle  = -1;  // cycle the output first showed valid
  int               taken_count      = 0;   // orders taken (tvalid and tready)
  logic [15:0]      taken_stamp [$];        // their timestamps, in order
  int               queue_drop_count = 0;   // queue_drop pulses
  int               hold_failures    = 0;   // output changed while waiting for tready
  bit               prev_hold        = 0;   // the output had to hold in the last cycle
  logic [TRADE_W:0] prev_word;              // the output of the last cycle
  bit               saw_push_good    = 0;   // an order was pushed in a frame_good cycle
  bit               saw_push_bad     = 0;   // an order was pushed in a frame_bad cycle
  int               t32_count        = 0;   // orders out of dut_t32
  int               t1k_count        = 0;   // orders out of dut_t1k
  logic [15:0]      t32_last         = 0;   // timestamp of the last order out of dut_t32
  logic [15:0]      t1k_last         = 0;   // timestamp of the last order out of dut_t1k

  always @(posedge core_clk) begin
    if (!rst_n) begin
      prev_hold = 0;
    end else begin
      if (s_axis_order_tvalid && first_in_cycle < 0) begin
        first_in_cycle = monitor_cycle;
      end
      if (m_axis_tx_tvalid && first_out_cycle < 0) begin
        first_out_cycle = monitor_cycle;
      end
      if (m_axis_tx_tvalid && tready) begin
        taken_count++;
        taken_stamp.push_back(m_axis_tx_tdata[143:128]);
      end
      if (queue_drop) begin
        queue_drop_count++;
      end
      if (prev_hold && !(m_axis_tx_tvalid && {m_axis_tx_tuser, m_axis_tx_tdata} == prev_word)) begin
        hold_failures++;
      end
      prev_hold = m_axis_tx_tvalid && !tready && !dut.kill_switch_violation;
      prev_word = {m_axis_tx_tuser, m_axis_tx_tdata};
      if (dut.push && frame_good) begin
        saw_push_good = 1;
      end
      if (dut.push && frame_bad) begin
        saw_push_bad = 1;
      end
      if (t32_tvalid) begin
        t32_count++;
        t32_last = t32_tdata[143:128];
      end
      if (t1k_tvalid) begin
        t1k_count++;
        t1k_last = t1k_tdata[143:128];
      end
    end
    monitor_cycle++;
  end

  // Clears the monitor between tests
  task clear_monitor();
    begin
      taken_stamp.delete();
      taken_count      = 0;
      queue_drop_count = 0;
      hold_failures    = 0;
      first_in_cycle   = -1;
      first_out_cycle  = -1;
      saw_push_good    = 0;
      saw_push_bad     = 0;
      t32_count        = 0;
      t1k_count        = 0;
    end
  endtask

  // One order without a scoreboard entry. The stamp tags it in the TX monitor.
  task send(input logic [15:0] stamp);
    begin
      @(negedge core_clk);
      s_axis_order_tvalid <= 1'b1;
      s_axis_order_tuser  <= 1'b1;
      s_axis_order_tdata  <= {stamp, "IBM     ", 32'd100, 32'd100};
    end
  endtask

  // n orders back to back with stamps base, base+1, and so on
  task send_burst(input logic [15:0] base, input int n);
    begin
      for (int i = 0; i < n; i++) begin
        send(base + 16'(i));
      end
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

  // The frame ends. frame_open drops and the verdict pulses for one cycle.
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

  // True if exactly n orders were taken, with stamps base, base+1, and so on
  function automatic bit taken_in_order(input logic [15:0] base, input int n);
    bit ok = (taken_stamp.size() == n);
    for (int i = 0; i < n && i < taken_stamp.size(); i++) begin
      if (taken_stamp[i] != base + 16'(i)) begin
        ok = 0;
      end
    end
    return ok;
  endfunction

  longint unsigned refill_cycle [2];  // sim_cycle of two consecutive refill pulses

  initial begin
    // Initial values
    rst_n          = 0;
    frame_open     = 0;
    frame_good     = 0;
    frame_bad      = 0;
    tready         = 1;
    hw_kill_switch = 0;
    drive_idle();

    // Apply reset
    #20;
    rst_n = 1;
    #20;
    $display("--- Starting Pre-Trade Risk Gateway Tests ---");

    // T1. A valid order passes
    drive_trade("TEST 1: Valid Trade", 16'h1111, "AAPL    ", 32'd500, 32'd1000, 1'b1, 1'b1);
    drive_idle();
    repeat(6) @(posedge core_clk);

    // T2. A quantity above the limit is dropped
    drive_trade("TEST 2: Max Qty Violation (15k shares)", 16'h2222, "MSFT    ", 32'd15000, 32'd10, 1'b1, 1'b0);
    drive_idle();
    repeat(6) @(posedge core_clk);

    // T2b. The quantity limit itself passes and one share more is dropped
    drive_trade("TEST 2b: Quantity at MAX_QTY (Pass)", 16'h2B2B, "MSFT    ", MAX_QTY, 32'd10, 1'b1, 1'b1);
    drive_idle();
    repeat(6) @(posedge core_clk);
    drive_trade("TEST 2b: Quantity at MAX_QTY + 1 (Fail)", 16'h2B2C, "MSFT    ", MAX_QTY + 1, 32'd10, 1'b1, 1'b0);
    drive_idle();
    repeat(6) @(posedge core_clk);

    // T3. A value above the limit is dropped, 2000 x 1000 is 2 million
    drive_trade("TEST 3: Max Value Violation ($2M Order)", 16'h3333, "TSLA    ", 32'd2000, 32'd1000, 1'b0, 1'b0);
    drive_idle();
    repeat(6) @(posedge core_clk);

    // T4. An order that breaks both the quantity and the value limit is dropped
    drive_trade("TEST 4: Parallel Violations (Qty & Value)", 16'h4444, "META    ", 32'd15000, 32'd1000, 1'b1, 1'b0);
    drive_idle();
    repeat(6) @(posedge core_clk);

    // T5. Back-to-back orders each get their own verdict
    $display("--- Starting Back-to-Back Pipeline Test ---");
    drive_trade("TEST 5A: Pipe Burst (Valid)",     16'h500A, "MSFT    ", 32'd100, 32'd100, 1'b1, 1'b1);
    drive_trade("TEST 5B: Pipe Burst (Qty Fail)",  16'h500B, "MSFT    ", 32'd20000, 32'd10, 1'b1, 1'b0);
    drive_trade("TEST 5C: Pipe Burst (Val Fail)",  16'h500C, "MSFT    ", 32'd2000, 32'd1000, 1'b1, 1'b0);
    drive_trade("TEST 5D: Pipe Burst (Valid)",     16'h500D, "MSFT    ", 32'd100, 32'd100, 1'b1, 1'b1);
    drive_idle();
    repeat(8) @(posedge core_clk);

    // A reset refills the token bucket before T6
    do_reset();

    // T6. The 17th order in a row is dropped by the rate limiter
    $display("--- Starting Rate Limiter Token Burst ---");
    for (int i = 0; i < 16; i++) begin
      drive_trade($sformatf("TEST 6: Token Bucket Fill #%0d", i+1), 16'(16'h6000 + i), "NVDA    ", 32'd10, 32'd10, 1'b1, 1'b1);
    end
    drive_trade("TEST 6: Rate Limiter Exhausted (Fail)", 16'h60FF, "NVDA    ", 32'd10, 32'd10, 1'b1, 1'b0);
    drive_idle();
    repeat(10) @(posedge core_clk);

    // A reset refills the bucket, so only the kill switch can drop the T7 and T7b orders
    do_reset();

    // T7. The hardware kill switch drops orders
    @(negedge core_clk);
    hw_kill_switch = 1'b1;
    drive_trade("TEST 7: HW Kill Switch Latched (Fail)", 16'h7777, "AMD     ", 32'd100, 32'd100, 1'b1, 1'b0);
    drive_idle();
    repeat(6) @(posedge core_clk);

    // T7b. The kill switch latches. Releasing the input does not re-enable trading, only reset does.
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

    $display("--- Starting Order Queue Tests ---");

    // T8a. No frame open and tready high, the order leaves 6 cycles after the input
    do_reset();
    clear_monitor();
    check("TEST 8a: corrupt_drop_count is 0 after reset", dut.corrupt_drop_count == 0,
          $sformatf("(got %0d)", dut.corrupt_drop_count));
    send(16'h8A01);
    drive_idle();
    idle(12);
    check("TEST 8a: Order taken once", taken_count == 1 && taken_in_order(16'h8A01, 1),
          $sformatf("(taken %0d)", taken_count));
    check("TEST 8a: Latency is 6 cycles", first_out_cycle - first_in_cycle == 6,
          $sformatf("(got %0d)", first_out_cycle - first_in_cycle));

    // T8a2. With tready low the order waits with tvalid and data held, then it is taken
    do_reset();
    clear_monitor();
    tready = 1'b0;
    send(16'h8A02);
    drive_idle();
    idle(20);
    check("TEST 8a2: Order waits for tready", dut.m_axis_tx_tvalid && taken_count == 0,
          $sformatf("(tvalid %b taken %0d)", dut.m_axis_tx_tvalid, taken_count));
    check("TEST 8a2: tdata stable while waiting", hold_failures == 0 &&
          dut.m_axis_tx_tdata[143:128] == 16'h8A02, $sformatf("(hold_fail %0d)", hold_failures));
    @(negedge core_clk);
    tready = 1'b1;
    idle(4);
    check("TEST 8a2: Taken after tready", taken_count == 1 && taken_in_order(16'h8A02, 1) &&
          !dut.m_axis_tx_tvalid, $sformatf("(taken %0d)", taken_count));
    tready = 1'b1;

    // T8b. The TX is busy for 80 cycles, 3 orders queue up and leave in order
    do_reset();
    clear_monitor();
    tready = 1'b0;
    send_burst(16'h8B01, 3);
    idle(80);
    check("TEST 8b: Nothing taken while busy", taken_count == 0, $sformatf("(taken %0d)", taken_count));
    @(negedge core_clk);
    tready = 1'b1;
    idle(10);
    check("TEST 8b: 3 orders out in order, none lost", taken_in_order(16'h8B01, 3) &&
          queue_drop_count == 0 && hold_failures == 0,
          $sformatf("(taken %0d qdrop %0d)", taken_count, queue_drop_count));

    // T8c. A frame is open with 2 orders held, frame_good releases both in order
    do_reset();
    clear_monitor();
    frame_start();
    idle(2);
    send_burst(16'h8C01, 2);
    idle(15);
    check("TEST 8c: Held while the frame is open", taken_count == 0, $sformatf("(taken %0d)", taken_count));
    frame_end(1'b1);
    idle(10);
    check("TEST 8c: frame_good releases both in order", taken_in_order(16'h8C01, 2),
          $sformatf("(taken %0d)", taken_count));

    // T8d. A frame is open with 2 orders held, frame_bad drops both and refunds the tokens
    do_reset();
    clear_monitor();
    frame_start();
    idle(2);
    send_burst(16'h8D01, 2);
    idle(15);
    frame_end(1'b0);
    idle(10);
    check("TEST 8d: frame_bad drops both", taken_count == 0 && dut.wr_ptr == dut.confirmed_ptr,
          $sformatf("(taken %0d)", taken_count));
    check("TEST 8d: Both counted as corrupt drops", dut.corrupt_drop_count == 2 &&
          dut_bl.corrupt_drop_count == 2, $sformatf("(got %0d)", dut.corrupt_drop_count));

    // A late order of the bad frame, with no new frame_open, is dropped
    send(16'h8D10);
    drive_idle();
    idle(12);
    check("TEST 8d: Late order after frame_bad dropped", taken_count == 0 &&
          dut.corrupt_drop_count == 3, $sformatf("(taken %0d count %0d)", taken_count, dut.corrupt_drop_count));

    // The next frame is clean, so its order passes
    frame_start();
    frame_end(1'b1);
    send(16'h8D20);
    drive_idle();
    idle(12);
    check("TEST 8d: Order after next frame_open + frame_good passes",
          taken_in_order(16'h8D20, 1), $sformatf("(taken %0d)", taken_count));

    // 3 tokens were refunded and 1 spent, so 15 are left and 15 of 18 orders pass in a burst
    clear_monitor();
    send_burst(16'h8D40, 18);
    idle(14);
    check("TEST 8d: Refunds restored the bucket (exactly 15 of 18 pass)", taken_count == 15,
          $sformatf("(taken %0d)", taken_count));

    // T8e. A push in the verdict cycle is released by frame_good and dropped by frame_bad
    do_reset();
    clear_monitor();
    frame_start();
    idle(2);
    send(16'h8E01);
    drive_idle();
    repeat (3) @(negedge core_clk);
    frame_open = 1'b0;
    frame_good = 1'b1;  // the pulse lines up with the push
    @(negedge core_clk);
    frame_good = 1'b0;
    idle(10);
    check("TEST 8e: Push in the frame_good cycle is released",
          saw_push_good && taken_in_order(16'h8E01, 1),
          $sformatf("(push seen %b taken %0d)", saw_push_good, taken_count));
    do_reset();
    clear_monitor();
    frame_start();
    idle(2);
    send(16'h8E02);
    drive_idle();
    repeat (3) @(negedge core_clk);
    frame_open = 1'b0;
    frame_bad  = 1'b1;
    @(negedge core_clk);
    frame_bad = 1'b0;
    idle(10);
    check("TEST 8e: Push in the frame_bad cycle is dropped",
          saw_push_bad && taken_count == 0 && dut.corrupt_drop_count == 1,
          $sformatf("(push seen %b taken %0d)", saw_push_bad, taken_count));
    check("TEST 8e: Its token is refunded", int'(dut.token_bucket) == RATE_TOKENS,
          $sformatf("(got %0d)", dut.token_bucket));

    // T8f. The output register holds 1 and the queue 8, so with tready low the 10th order is the first dropped
    do_reset();
    clear_monitor();
    tready = 1'b0;
    send_burst(16'h8F01, 12);
    idle(12);
    check("TEST 8f: queue_drop pulses once per dropped order", queue_drop_count == 3,
          $sformatf("(got %0d)", queue_drop_count));
    check("TEST 8f: Dropped orders refunded", int'(dut.token_bucket) == RATE_TOKENS - 9,
          $sformatf("(got %0d)", dut.token_bucket));
    @(negedge core_clk);
    tready = 1'b1;
    idle(14);
    check("TEST 8f: The first 9 orders leave in order", taken_in_order(16'h8F01, 9),
          $sformatf("(taken %0d)", taken_count));
    check("TEST 8f: Overflow is not a corrupt drop", dut.corrupt_drop_count == 0,
          $sformatf("(got %0d)", dut.corrupt_drop_count));

    // T8g. Confirmed entries ahead of a bad frame's entries survive the flush
    do_reset();
    clear_monitor();
    tready = 1'b0;
    send_burst(16'h8001, 2);  // confirmed, 1 of them in the output register
    idle(10);                 // let them reach the queue first
    frame_start();
    idle(2);
    send_burst(16'h8011, 3);  // held
    idle(10);
    frame_end(1'b0);
    idle(6);
    check("TEST 8g: Only the confirmed entry is left in the queue",
          dut.wr_ptr - dut.rd_ptr == 1 && dut.corrupt_drop_count == 3,
          $sformatf("(occupancy %0d count %0d)", dut.wr_ptr - dut.rd_ptr, dut.corrupt_drop_count));
    @(negedge core_clk);
    tready = 1'b1;
    idle(10);
    check("TEST 8g: Confirmed orders leave, held ones do not", taken_in_order(16'h8001, 2),
          $sformatf("(taken %0d)", taken_count));
    check("TEST 8g: Flushed tokens refunded", int'(dut.token_bucket) == RATE_TOKENS - 2,
          $sformatf("(got %0d)", dut.token_bucket));

    // T8h. The kill switch empties the queue and nothing leaves afterwards
    do_reset();
    clear_monitor();
    tready = 1'b0;
    send_burst(16'h8801, 3);
    idle(10);
    frame_start();
    idle(2);
    send_burst(16'h8811, 2);
    idle(8);
    check("TEST 8h: Orders queued before the kill", dut.wr_ptr != 0 && dut.m_axis_tx_tvalid);
    @(negedge core_clk);
    hw_kill_switch = 1'b1;
    idle(4);
    check("TEST 8h: Kill clears queue and output",
          dut.rd_ptr == 0 && dut.confirmed_ptr == 0 && dut.wr_ptr == 0 && !dut.m_axis_tx_tvalid);
    @(negedge core_clk);
    tready = 1'b1;
    frame_end(1'b1);
    send(16'h8821);
    drive_idle();
    idle(14);
    check("TEST 8h: Nothing leaves after the kill", taken_count == 0,
          $sformatf("(taken %0d)", taken_count));
    @(negedge core_clk);
    hw_kill_switch = 1'b0;
    do_reset();
    check("TEST 8: Blacklist DUT saw no corrupt drops from the kill test",
          dut_bl.corrupt_drop_count == 0);

    // T8i. A drop for another reason is not counted as corrupt
    clear_monitor();
    drive_trade("TEST 8i: Max Qty Drop (Fail)", 16'h8B01, "IBM     ", 32'd20000, 32'd1, 1'b1, 1'b0);
    drive_idle();
    repeat(8) @(posedge core_clk);
    check("TEST 8i: Max-qty drop not counted as corrupt", dut.corrupt_drop_count == 0,
          $sformatf("(got %0d)", dut.corrupt_drop_count));

    // T9. dut_bl drops the blacklisted tickers and refunds their tokens. dut has no list.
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

    // A near miss differs from a list entry by one character
    drive_trade("TEST 9d: TSLB Near Miss (Both Pass)",   16'h9004, "TSLB    ", 32'd100, 32'd100, 1'b1, 1'b1);
    drive_idle();
    repeat(6) @(posedge core_clk);

    // Back to back, to check the cycle alignment of the 2 stage compare
    drive_trade("TEST 9e: Burst TSLA",                   16'h9005, "TSLA    ", 32'd100, 32'd100, 1'b1, 1'b1);
    drive_trade("TEST 9e: Burst MSFT",                   16'h9006, "MSFT    ", 32'd100, 32'd100, 1'b1, 1'b1);
    drive_trade("TEST 9e: Burst AMZN",                   16'h9007, "AMZN    ", 32'd100, 32'd100, 1'b1, 1'b1);
    drive_trade("TEST 9e: Burst NVDA",                   16'h9008, "NVDA    ", 32'd100, 32'd100, 1'b1, 1'b1);
    drive_trade("TEST 9e: Burst TSLA Qty Fail",          16'h9009, "TSLA    ", 32'd20000, 32'd1, 1'b1, 1'b0);
    drive_idle();
    repeat(8) @(posedge core_clk);

    // Of 9 orders dut used 8 tokens, because the max quantity drop is refunded.
    // dut_bl passed only MSFT twice, TSLB and NVDA, and the rest are refunded.
    check("TEST 9: dut token bucket (8 consumed)", int'(dut.token_bucket) == RATE_TOKENS - 8,
          $sformatf("(exp %0d got %0d)", RATE_TOKENS - 8, dut.token_bucket));
    check("TEST 9: dut_bl token bucket (blacklist drops refunded)", int'(dut_bl.token_bucket) == RATE_TOKENS - 4,
          $sformatf("(exp %0d got %0d)", RATE_TOKENS - 4, dut_bl.token_bucket));
    check("TEST 9: Blacklist drops not counted as corrupt", dut_bl.corrupt_drop_count == 0,
          $sformatf("(got %0d)", dut_bl.corrupt_drop_count));

    // T9f. Each of the other 6 entries of dut_bl drops its ticker and refunds the token
    drive_trade("TEST 9f: GOOG (dut Pass, dut_bl Fail)", 16'h9010, BL_TICKER_2, 32'd100, 32'd100, 1'b1, 1'b1);
    drive_trade("TEST 9f: NFLX (dut Pass, dut_bl Fail)", 16'h9011, BL_TICKER_3, 32'd100, 32'd100, 1'b1, 1'b1);
    drive_trade("TEST 9f: ORCL (dut Pass, dut_bl Fail)", 16'h9012, BL_TICKER_4, 32'd100, 32'd100, 1'b1, 1'b1);
    drive_trade("TEST 9f: INTC (dut Pass, dut_bl Fail)", 16'h9013, BL_TICKER_5, 32'd100, 32'd100, 1'b1, 1'b1);
    drive_trade("TEST 9f: QCOM (dut Pass, dut_bl Fail)", 16'h9014, BL_TICKER_6, 32'd100, 32'd100, 1'b1, 1'b1);
    drive_trade("TEST 9f: All-ones ticker (dut Pass, dut_bl Fail)", 16'h9015, BL_TICKER_7, 32'd100, 32'd100, 1'b1, 1'b1);
    drive_idle();
    repeat(8) @(posedge core_clk);
    check("TEST 9f: dut_bl refunded the 6 blacklist drops", int'(dut_bl.token_bucket) == RATE_TOKENS - 4,
          $sformatf("(exp %0d got %0d)", RATE_TOKENS - 4, dut_bl.token_bucket));

    // T10. Rate-limit refill timing at RATE_PERIOD
    $display("--- Starting Rate Limiter Refill Timing Test ---");
    do_reset();
    for (int i = 0; i < RATE_TOKENS; i++) begin
      drive_trade($sformatf("TEST 10: Drain #%0d", i+1), 16'(16'hA000 + i), "NVDA    ", 32'd10, 32'd10, 1'b1, 1'b1);
    end
    drive_idle();
    repeat(8) @(posedge core_clk);
    check("TEST 10: Bucket empty after drain", dut.token_bucket == 0,
          $sformatf("(got %0d)", dut.token_bucket));

    // A rate-limited order that also breaks another check is not refunded, because it never
    // took a token. The bucket stays at 0.
    drive_trade("TEST 10: Empty Bucket + Max Qty (Fail)", 16'hA0F0, "NVDA    ", 32'd20000, 32'd1, 1'b1, 1'b0);
    drive_idle();
    repeat(8) @(posedge core_clk);
    check("TEST 10: No refund for a rate-limited order", dut.token_bucket == 0,
          $sformatf("(got %0d)", dut.token_bucket));

    // The refill period is measured between two consecutive refill pulses
    @(posedge dut.refill_pulse);
    refill_cycle[0] = sim_cycle;
    @(posedge dut.refill_pulse);
    refill_cycle[1] = sim_cycle;
    check("TEST 10: Refill period equals RATE_PERIOD cycles",
          refill_cycle[1] - refill_cycle[0] == 64'(RATE_PERIOD),
          $sformatf("(exp %0d got %0d)", RATE_PERIOD, refill_cycle[1] - refill_cycle[0]));
    repeat(2) @(posedge core_clk);  // the second refill lands one edge later
    check("TEST 10: Two refills banked two tokens", dut.token_bucket == 2,
          $sformatf("(got %0d)", dut.token_bucket));
    drive_trade("TEST 10: Spend Refill Token 1", 16'hA101, "NVDA    ", 32'd10, 32'd10, 1'b1, 1'b1);
    drive_trade("TEST 10: Spend Refill Token 2", 16'hA102, "NVDA    ", 32'd10, 32'd10, 1'b1, 1'b1);
    drive_trade("TEST 10: Empty Again (Fail)",   16'hA103, "NVDA    ", 32'd10, 32'd10, 1'b1, 1'b0);
    drive_idle();

    // Stop where cycle_count is RATE_PERIOD-2. drive_trade waits one more negedge, so the
    // first order is sampled the cycle before refill_pulse and the second with it.
    do begin
      @(negedge core_clk);
    // verilator lint_off WIDTHEXPAND  // xsim stops the loop at the wrong cycle with any cast here
    end while (dut.cycle_count != RATE_PERIOD - 2);
    // verilator lint_on WIDTHEXPAND
    drive_trade("TEST 10: One Cycle Before Refill (Fail)", 16'hA201, "NVDA    ", 32'd10, 32'd10, 1'b1, 1'b0);
    drive_trade("TEST 10: Refill Cycle (Pass)",            16'hA202, "NVDA    ", 32'd10, 32'd10, 1'b1, 1'b1);
    drive_trade("TEST 10: One Cycle After Refill (Fail)",  16'hA203, "NVDA    ", 32'd10, 32'd10, 1'b1, 1'b0);
    drive_idle();
    repeat(8) @(posedge core_clk);

    // T11. Buckets of 32 and 1000 tokens pass exactly that many orders and refill one at a time
    $display("--- Starting Token Bucket Size Tests ---");
    do_reset();
    clear_monitor();
    send_burst(16'hB000, 40);
    idle(14);
    check("TEST 11: 32 tokens, exactly 32 of 40 back-to-back orders pass",
          t32_count == 32 && t32_last == 16'hB000 + 16'd31, $sformatf("(got %0d)", t32_count));
    check("TEST 11: 32 tokens, bucket empty", dut_t32.token_bucket == 0,
          $sformatf("(got %0d)", dut_t32.token_bucket));
    check("TEST 11: 1000 tokens, all 40 orders pass", t1k_count == 40, $sformatf("(got %0d)", t1k_count));
    @(posedge dut_t32.refill_pulse);
    idle(3);
    check("TEST 11: 32 tokens, one refill restores one token", dut_t32.token_bucket == 1,
          $sformatf("(got %0d)", dut_t32.token_bucket));
    clear_monitor();
    send_burst(16'hB100, 2);
    idle(14);
    check("TEST 11: 32 tokens, the refilled token passes one order", t32_count == 1,
          $sformatf("(got %0d)", t32_count));
    idle(36 * T32_PERIOD);
    check("TEST 11: 32 tokens, bucket saturates at 32", dut_t32.token_bucket == 32,
          $sformatf("(got %0d)", dut_t32.token_bucket));
    idle(2 * T32_PERIOD);
    check("TEST 11: 32 tokens, bucket stays at 32", dut_t32.token_bucket == 32,
          $sformatf("(got %0d)", dut_t32.token_bucket));
    do_reset();
    clear_monitor();
    send_burst(16'hC000, 1010);
    idle(14);
    check("TEST 11: 1000 tokens, exactly 1000 of 1010 orders pass",
          t1k_count == 1000 && t1k_last == 16'hC000 + 16'd999, $sformatf("(got %0d)", t1k_count));
    check("TEST 11: 1000 tokens, bucket empty", dut_t1k.token_bucket == 0,
          $sformatf("(got %0d)", dut_t1k.token_bucket));
    @(posedge dut_t1k.refill_pulse);
    idle(3);
    check("TEST 11: 1000 tokens, one refill restores one token", dut_t1k.token_bucket == 1,
          $sformatf("(got %0d)", dut_t1k.token_bucket));
    clear_monitor();
    send_burst(16'hC400, 2);
    idle(14);
    check("TEST 11: 1000 tokens, the refilled token passes one order", t1k_count == 1,
          $sformatf("(got %0d)", t1k_count));
    check("TEST 11: No unexpected queue drops", !t32_queue_drop && !t1k_queue_drop);

    // T12. Every bit of the fields reaches the output. A zero quantity passes the value limit
    // at any price. dut_t1k has no quantity cap, so it passes a full-width quantity.
    $display("--- Starting Field Width Tests ---");
    do_reset();
    drive_trade("TEST 12a: Zero Qty, Full Price (Pass)", 16'hD001, BL_TICKER_7, 32'd0, 32'hFFFF_FFFF, 1'b1, 1'b1);
    drive_idle();
    repeat(8) @(posedge core_clk);
    check("TEST 12a: dut passes all 144 bits unchanged",
          m_axis_tx_tdata === {16'hD001, BL_TICKER_7, 32'd0, 32'hFFFF_FFFF},
          $sformatf("(got %h)", m_axis_tx_tdata));
    drive_trade("TEST 12b: Full Qty, Zero Price (dut Fail, dut_t1k Pass)", 16'hD002, "BIGQ    ", 32'hFFFF_FFFF, 32'd0, 1'b1, 1'b0);
    drive_idle();
    repeat(8) @(posedge core_clk);
    check("TEST 12b: dut_t1k passes all 144 bits unchanged",
          t1k_tdata === {16'hD002, "BIGQ    ", 32'hFFFF_FFFF, 32'd0},
          $sformatf("(got %h)", t1k_tdata));

    // T13. An order rejected for rate takes no token. The bucket is empty and a frame_bad flush
    // is refunding 3 held orders in the very cycle the new order arrives.
    $display("--- Starting Rate Reject With Refund Test ---");
    do_reset();
    clear_monitor();
    tready = 1'b1;
    send_burst(16'hE001, 13);
    idle(10);
    frame_start();
    idle(2);
    send_burst(16'hE101, 3);  // held, they take the last 3 tokens
    idle(10);
    check("TEST 13: Bucket empty with 3 orders held", dut.token_bucket == 0 &&
          4'(dut.wr_ptr - dut.confirmed_ptr) == 3, $sformatf("(got %0d)", dut.token_bucket));
    @(negedge core_clk);
    frame_open = 1'b0;
    frame_bad  = 1'b1;
    @(negedge core_clk);
    frame_bad = 1'b0;
    s_axis_order_tvalid <= 1'b1;  // no scoreboard entry, the checks below cover this order
    s_axis_order_tuser  <= 1'b1;
    s_axis_order_tdata  <= {16'hE201, "IBM     ", 32'd100, 32'd100};
    check("TEST 13: Order meets bucket 0, refund_q 3, no fast add",
          dut.token_bucket == 0 && dut.refund_q == 3 && dut.tokens_fast == 0 && !dut.refill_pulse,
          $sformatf("(bucket %0d refund_q %0d)", dut.token_bucket, dut.refund_q));
    drive_idle();
    check("TEST 13: Order is rejected for rate", dut.rate_limit_violation[0] === 1'b1);
    idle(12);
    check("TEST 13: The rejected order does not leave", taken_count == 13, $sformatf("(taken %0d)", taken_count));
    check_int("TEST 13: Bucket holds all 3 refunded tokens", int'(dut.token_bucket), 3);
    do_reset();

    // Summary
    $display("\n=================================================");
    $display("              SIMULATION SUMMARY                 ");
    $display("=================================================");
    $display(" Tests Passed : %0d", checks - errors);
    $display(" Tests Failed : %0d", errors);
    $display("-------------------------------------------------");
    if (errors == 0 && checks > 0) begin
      $display(" >>>  FLAG: ALL TESTS PASSED SUCCESSFULLY!  <<<");
    end else begin
      $display(" >>>  FLAG: SOME TESTS FAILED. CHECK LOGS.  <<<");
    end
    $display("=================================================\n");

    // The line verif/run_tb.py reads
    $display("  tb_pre_trade_risk_gateway : %0d checks, %0d failures", checks, errors);
    $finish;
  end

  // Watchdog. A hung wait counts as a failure.
  initial begin
    #10ms;
    $display("  [FAIL] watchdog timeout");
    $display("  tb_pre_trade_risk_gateway : %0d checks, %0d failures", checks + 1, errors + 1);
    $finish;
  end
endmodule
