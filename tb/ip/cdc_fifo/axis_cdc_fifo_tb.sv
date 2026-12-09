//==============================================================================
// axis_cdc_fifo_tb  -  unit testbench for rtl/ip/cdc_fifo/axis_cdc_fifo.sv
//
// Exercises the FIFO in BOTH directions it is used in the design:
//   RX crossing:  125 MHz write -> 225 MHz read  (slow to fast)
//   TX crossing:  225 MHz write -> 125 MHz read  (fast to slow)
//
// Both instances run from the same stimulus. The fast->slow instance is the
// interesting one: the writer outruns the reader, so it MUST assert
// s_axis_tready low (back-pressure) and must not drop or duplicate a byte.
//
// Coverage:
//   T1 reset state: empty (no tvalid), ready to accept
//   T2 slow->fast : every byte crosses, in order, tlast preserved
//   T3 fast->slow : every byte crosses, in order, under real back-pressure
//   T4 back-pressure actually occurred on the fast->slow path
//   T5 reader stall: holding m_axis_tready low must not lose data
//   T6 FIFO reports full when the reader is parked
//
// The clock periods are deliberately non-integer multiples so the edges drift
// against each other -- a FIFO that only works with harmonically related clocks
// is not a CDC FIFO.
//==============================================================================

`timescale 1ns/1ps

module axis_cdc_fifo_tb
  import ct_pkg::*;
;

  localparam int ADDR_W    = 4;          // 16-entry FIFO
  localparam int DEPTH     = 1 << ADDR_W;
  localparam int AF_THRESH = 8;          // almost_full when < 8 entries free

  // RGMII clock 125 MHz = 8 ns; core clock 225 MHz = CORE_PERIOD_NS (4.444 ns).
  // 8 / 4.444 is not an integer, so the edges drift against each other.
  localparam real P_SLOW = 8.0;
  localparam real P_FAST = CORE_PERIOD_NS;

  //--------------------------------------------------------------------------
  // Clocks / reset
  //--------------------------------------------------------------------------
  logic clk_slow, clk_fast, rst_n;

  initial clk_slow = 1'b0;
  initial clk_fast = 1'b0;
  always #(P_SLOW/2.0) clk_slow = ~clk_slow;
  always #(P_FAST/2.0) clk_fast = ~clk_fast;

  //--------------------------------------------------------------------------
  // DUT A: slow -> fast (the RX crossing)
  //--------------------------------------------------------------------------
  logic [7:0] a_s_tdata;  logic a_s_tvalid, a_s_tlast, a_s_tready;
  logic [7:0] a_m_tdata;  logic a_m_tvalid, a_m_tlast, a_m_tready;

  axis_cdc_fifo #(.DATA_W(8), .ADDR_W(ADDR_W)) dut_rx (
    .s_axis_aclk(clk_slow), .s_axis_aresetn(rst_n),
    .s_axis_tdata(a_s_tdata), .s_axis_tvalid(a_s_tvalid),
    .s_axis_tlast(a_s_tlast), .s_axis_tready(a_s_tready),
    .m_axis_aclk(clk_fast), .m_axis_aresetn(rst_n),
    .m_axis_tdata(a_m_tdata), .m_axis_tvalid(a_m_tvalid),
    .m_axis_tlast(a_m_tlast), .m_axis_tready(a_m_tready)
  );

  //--------------------------------------------------------------------------
  // DUT B: fast -> slow (the TX crossing)
  //--------------------------------------------------------------------------
  logic [7:0] b_s_tdata;  logic b_s_tvalid, b_s_tlast, b_s_tready, b_almost_full;
  logic [7:0] b_m_tdata;  logic b_m_tvalid, b_m_tlast, b_m_tready;

  axis_cdc_fifo #(.DATA_W(8), .ADDR_W(ADDR_W), .ALMOST_FULL_THRESH(AF_THRESH)) dut_tx (
    .s_axis_aclk(clk_fast), .s_axis_aresetn(rst_n),
    .s_axis_tdata(b_s_tdata), .s_axis_tvalid(b_s_tvalid),
    .s_axis_tlast(b_s_tlast), .s_axis_tready(b_s_tready),
    .s_axis_almost_full(b_almost_full),
    .m_axis_aclk(clk_slow), .m_axis_aresetn(rst_n),
    .m_axis_tdata(b_m_tdata), .m_axis_tvalid(b_m_tvalid),
    .m_axis_tlast(b_m_tlast), .m_axis_tready(b_m_tready)
  );

  //--------------------------------------------------------------------------
  // Scoreboard
  //--------------------------------------------------------------------------
  int unsigned checks = 0, errors = 0;

  task automatic check_int(input string name, input int got, input int exp);
    checks++;
    if (got !== exp) begin
      errors++;
      $display("  [FAIL] %-40s got=%0d exp=%0d", name, got, exp);
    end
  endtask

  //--------------------------------------------------------------------------
  // Receivers: capture whatever comes out of each FIFO
  //--------------------------------------------------------------------------
  logic [7:0] a_rx [0:1023];  logic a_rx_last [0:1023];  int a_n;
  logic [7:0] b_rx [0:1023];  logic b_rx_last [0:1023];  int b_n;

  always @(posedge clk_fast) begin
    if (rst_n && a_m_tvalid && a_m_tready) begin
      a_rx[a_n]      = a_m_tdata;
      a_rx_last[a_n] = a_m_tlast;
      a_n            = a_n + 1;
    end
  end

  always @(posedge clk_slow) begin
    if (rst_n && b_m_tvalid && b_m_tready) begin
      b_rx[b_n]      = b_m_tdata;
      b_rx_last[b_n] = b_m_tlast;
      b_n            = b_n + 1;
    end
  end

  // Did the fast writer ever get back-pressured?
  int b_stall_cycles;
  always @(posedge clk_fast) begin
    if (rst_n && b_s_tvalid && !b_s_tready) b_stall_cycles = b_stall_cycles + 1;
  end

  // The wrapper must not hand the inner FIFO a write while it is full or a
  // read while it is empty. The inner FIFO hides it, so watch its enables.
  int wr_full_hits, rd_empty_hits;
  always @(posedge clk_slow) begin
    if (rst_n && dut_rx.u_fifo.wr_en && dut_rx.u_fifo.wr_full) wr_full_hits = wr_full_hits + 1;
  end
  always @(posedge clk_fast) begin
    if (rst_n && dut_rx.u_fifo.rd_en && dut_rx.u_fifo.rd_empty) rd_empty_hits = rd_empty_hits + 1;
  end

  //--------------------------------------------------------------------------
  // Writers (respect tready)
  //--------------------------------------------------------------------------
  // tvalid is held CONTINUOUSLY high and only advances on an accepted
  // handshake. Deasserting between beats would throttle the writer to the
  // reader's rate and the FIFO would never fill -- which would silently make
  // the back-pressure test vacuous.
  task automatic send_slow(input int n);
    int i;
    i = 0;
    @(negedge clk_slow);
    while (i < n) begin
      a_s_tdata  = 8'(i);
      a_s_tlast  = (i == n - 1);
      a_s_tvalid = 1'b1;
      @(posedge clk_slow);
      if (a_s_tready) i++;
      @(negedge clk_slow);
    end
    a_s_tvalid = 1'b0;
    a_s_tlast  = 1'b0;
  endtask

  task automatic send_fast(input int n);
    int i;
    i = 0;
    @(negedge clk_fast);
    while (i < n) begin
      b_s_tdata  = 8'(i);
      b_s_tlast  = (i == n - 1);
      b_s_tvalid = 1'b1;
      @(posedge clk_fast);
      if (b_s_tready) i++;
      @(negedge clk_fast);
    end
    b_s_tvalid = 1'b0;
    b_s_tlast  = 1'b0;
  endtask

  //--------------------------------------------------------------------------
  // Test sequence
  //--------------------------------------------------------------------------
  localparam int N = 64;                 // 4x the FIFO depth -> forces wrap

  initial begin
    a_s_tdata = '0; a_s_tvalid = 1'b0; a_s_tlast = 1'b0; a_m_tready = 1'b0;
    b_s_tdata = '0; b_s_tvalid = 1'b0; b_s_tlast = 1'b0; b_m_tready = 1'b0;
    a_n = 0; b_n = 0; b_stall_cycles = 0;
    wr_full_hits = 0; rd_empty_hits = 0;

    rst_n = 1'b0;
    repeat (10) @(posedge clk_slow);
    rst_n = 1'b1;
    repeat (4) @(posedge clk_slow);

    //------------------------------------------------------------------ T1
    $display("\n[T1] Reset state");
    check_int("rx fifo empty after reset", int'(a_m_tvalid), 0);
    check_int("tx fifo empty after reset", int'(b_m_tvalid), 0);
    check_int("rx fifo accepts writes",    int'(a_s_tready), 1);
    check_int("tx fifo accepts writes",    int'(b_s_tready), 1);

    //------------------------------------------------------------------ T2/T3
    // Open both readers and stream N bytes through each concurrently.
    $display("\n[T2/T3] Stream %0d bytes across both crossings", N);
    a_m_tready = 1'b1;
    b_m_tready = 1'b1;

    fork
      send_slow(N);
      send_fast(N);
    join

    // let the tail drain
    repeat (200) @(posedge clk_slow);

    check_int("slow->fast byte count", a_n, N);
    check_int("fast->slow byte count", b_n, N);

    begin
      int a_bad, b_bad, a_last_bad, b_last_bad;
      a_bad = 0; b_bad = 0; a_last_bad = 0; b_last_bad = 0;
      for (int i = 0; i < N; i++) begin
        if (a_rx[i] !== 8'(i)) a_bad++;
        if (b_rx[i] !== 8'(i)) b_bad++;
        if (a_rx_last[i] !== (i == N-1)) a_last_bad++;
        if (b_rx_last[i] !== (i == N-1)) b_last_bad++;
      end
      check_int("slow->fast data in order",  a_bad, 0);
      check_int("fast->slow data in order",  b_bad, 0);
      check_int("slow->fast tlast position", a_last_bad, 0);
      check_int("fast->slow tlast position", b_last_bad, 0);
    end

    //------------------------------------------------------------------ T4
    // The fast writer feeds a slow reader, so back-pressure MUST have happened;
    // otherwise the test proved nothing about the full flag.
    $display("\n[T4] Back-pressure genuinely exercised");
    check_int("fast->slow writer was stalled", (b_stall_cycles > 0) ? 1 : 0, 1);
    $display("       (writer stalled for %0d cycles)", b_stall_cycles);

    //------------------------------------------------------------------ T5/T6
    // Park the reader, fill past capacity, then drain and confirm nothing was
    // lost or duplicated.
    $display("\n[T5/T6] Reader parked: fill to full, then drain");
    a_n        = 0;
    a_m_tready = 1'b0;

    fork
      send_slow(DEPTH);           // exactly fills the FIFO
      begin
        // wait long enough for the full flag to propagate through the
        // synchronisers, then check it
        repeat (40) @(posedge clk_slow);
        check_int("fifo reports full with reader parked", int'(a_s_tready), 0);
      end
    join

    check_int("nothing emitted while reader parked", a_n, 0);

    a_m_tready = 1'b1;            // open the drain
    repeat (100) @(posedge clk_fast);
    check_int("all buffered bytes drained", a_n, DEPTH);

    begin
      int bad;
      bad = 0;
      for (int i = 0; i < DEPTH; i++) if (a_rx[i] !== 8'(i)) bad++;
      check_int("drained data intact", bad, 0);
    end

    //------------------------------------------------------------------ T7
    // Programmable almost_full (write-domain) on the fast->slow FIFO. The flag
    // must stay low until fewer than AF_THRESH entries are free, then assert.
    // This is the primitive the TX start gate (L1 fix) is built on.
    $display("\n[T7] almost_full threshold (fast->slow)");
    b_m_tready = 1'b1;
    repeat (40) @(posedge clk_slow);              // ensure the tx FIFO is empty
    check_int("almost_full low when empty", int'(b_almost_full), 0);

    // Park the reader and fill to exactly DEPTH-AF_THRESH entries: free ==
    // AF_THRESH, which is NOT yet almost_full (flag is 'free < AF_THRESH').
    b_m_tready = 1'b0;
    repeat (4) @(posedge clk_fast);               // let the parked read ptr settle
    send_fast(DEPTH - AF_THRESH);
    repeat (4) @(posedge clk_fast);
    check_int("almost_full low at threshold boundary", int'(b_almost_full), 0);

    // One more entry drops free below AF_THRESH -> almost_full asserts.
    send_fast(1);
    repeat (4) @(posedge clk_fast);
    check_int("almost_full high past threshold", int'(b_almost_full), 1);

    // Drain and confirm it clears.
    b_m_tready = 1'b1;
    repeat (60) @(posedge clk_slow);
    check_int("almost_full clears after drain", int'(b_almost_full), 0);

    //------------------------------------------------------------------ T8
    // Push while full, then pull while empty. Neither may reach the inner FIFO.
    $display("\n[T8] Write when full and read when empty are ignored");
    a_n        = 0;
    a_m_tready = 1'b0;
    send_slow(DEPTH);                             // fill, reader parked
    repeat (40) @(posedge clk_slow);              // full flag settles
    @(negedge clk_slow);
    a_s_tdata  = 8'hEE;
    a_s_tlast  = 1'b1;
    a_s_tvalid = 1'b1;                            // keep pushing while full
    repeat (8) @(posedge clk_slow);
    @(negedge clk_slow);
    a_s_tvalid = 1'b0;
    a_s_tlast  = 1'b0;
    check_int("write while full not passed on", wr_full_hits, 0);

    a_m_tready = 1'b1;                            // drain, then keep pulling
    repeat (100) @(posedge clk_fast);
    check_int("read while empty not passed on", rd_empty_hits, 0);
    check_int("only the DEPTH real bytes came out", a_n, DEPTH);

    //------------------------------------------------------------------ Summary
    $display("\n==================================================");
    $display("  axis_cdc_fifo_tb : %0d checks, %0d failures", checks, errors);
    $display("==================================================");
    if (errors == 0) begin
      $display("  RESULT: ALL TESTS PASSED");
      $finish;
    end else begin
      $display("  RESULT: TESTBENCH FAILED");
      $fatal(1, "%0d check(s) failed", errors);
    end
  end

  initial begin
    #500000;
    $display("  [FAIL] watchdog timeout");
    $fatal(1, "watchdog timeout");
  end

endmodule
