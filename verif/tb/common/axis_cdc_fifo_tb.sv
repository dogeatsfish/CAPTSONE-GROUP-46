//==============================================================================
// axis_cdc_fifo_tb
//
// Tests axis_cdc_fifo in both directions it is used in the design.
//
// The RX crossing runs 125 MHz write to 225 MHz read (slow to fast). The TX crossing
// runs 225 MHz write to 125 MHz read (fast to slow). The two periods are not an
// integer multiple of each other, so the edges drift against each other.
//
// Writers send counting bytes with tlast on the last one, the same stream to both
// FIFOs in T2 and T3. Receivers capture every beat that leaves each FIFO, and the
// bench compares the captured bytes with the counting pattern. The fast to slow
// writer outruns its reader, so that FIFO must drive s_axis_tready low and must not
// drop or repeat a byte.
//
// Tests
//   T1  reset state, empty and ready to accept
//   T2  slow to fast, every byte crosses in order with tlast kept
//   T3  fast to slow, the same, under real back-pressure
//   T4  back-pressure did happen on the fast to slow path
//   T5  a parked reader (m_axis_tready low) loses no data
//   T6  the FIFO reports full when the reader is parked
//   T7  almost_full is low with AF_THRESH entries free, high with fewer, low after a drain
//   T8  a write while full and a read while empty never reach the inner FIFO
//
// Runs for a few microseconds of simulated time. A watchdog stops it at 500 us.
// See TODO.md, "Speed up the chip".
//==============================================================================

`timescale 1ns/1ps

module axis_cdc_fifo_tb
  import ct_pkg::*;
  import ct_tb_pkg::*;
;

  localparam int ADDR_W    = 4;
  localparam int DEPTH     = 1 << ADDR_W;
  localparam int AF_THRESH = 8;   // almost_full when fewer than this many entries are free
  localparam int NUM_BYTES = 64;  // several times DEPTH, so the pointers wrap

  localparam real SLOW_PERIOD_NS = 8.0;             // RGMII clock, 125 MHz
  localparam real FAST_PERIOD_NS = CORE_PERIOD_NS;  // core clock, 225 MHz

  // Clocks and reset
  logic clk_slow;
  logic clk_fast;
  logic rst_n;

  initial clk_slow = 1'b0;
  initial clk_fast = 1'b0;
  always #(SLOW_PERIOD_NS/2.0) clk_slow = ~clk_slow;
  always #(FAST_PERIOD_NS/2.0) clk_fast = ~clk_fast;

  // RX crossing, slow to fast
  logic [7:0] rx_s_tdata;
  logic       rx_s_tvalid;
  logic       rx_s_tlast;
  logic       rx_s_tready;
  logic [7:0] rx_m_tdata;
  logic       rx_m_tvalid;
  logic       rx_m_tlast;
  logic       rx_m_tready;

  axis_cdc_fifo #(.DATA_W(8), .ADDR_W(ADDR_W)) dut_rx (
    .s_axis_aclk(clk_slow), .s_axis_aresetn(rst_n),
    .s_axis_tdata(rx_s_tdata), .s_axis_tvalid(rx_s_tvalid),
    .s_axis_tlast(rx_s_tlast), .s_axis_tready(rx_s_tready),
    .m_axis_aclk(clk_fast), .m_axis_aresetn(rst_n),
    .m_axis_tdata(rx_m_tdata), .m_axis_tvalid(rx_m_tvalid),
    .m_axis_tlast(rx_m_tlast), .m_axis_tready(rx_m_tready),
    .s_axis_almost_full ()
  );

  // TX crossing, fast to slow
  logic [7:0] tx_s_tdata;
  logic       tx_s_tvalid;
  logic       tx_s_tlast;
  logic       tx_s_tready;
  logic       tx_almost_full;
  logic [7:0] tx_m_tdata;
  logic       tx_m_tvalid;
  logic       tx_m_tlast;
  logic       tx_m_tready;

  axis_cdc_fifo #(.DATA_W(8), .ADDR_W(ADDR_W), .ALMOST_FULL_THRESH(AF_THRESH)) dut_tx (
    .s_axis_aclk(clk_fast), .s_axis_aresetn(rst_n),
    .s_axis_tdata(tx_s_tdata), .s_axis_tvalid(tx_s_tvalid),
    .s_axis_tlast(tx_s_tlast), .s_axis_tready(tx_s_tready),
    .s_axis_almost_full(tx_almost_full),
    .m_axis_aclk(clk_slow), .m_axis_aresetn(rst_n),
    .m_axis_tdata(tx_m_tdata), .m_axis_tvalid(tx_m_tvalid),
    .m_axis_tlast(tx_m_tlast), .m_axis_tready(tx_m_tready)
  );

  // Receivers capture every beat that leaves each FIFO
  logic [7:0] rx_data [0:1023];
  logic       rx_last [0:1023];
  int         rx_count;
  logic [7:0] tx_data [0:1023];
  logic       tx_last [0:1023];
  int         tx_count;

  always @(posedge clk_fast) begin
    if (rst_n && rx_m_tvalid && rx_m_tready) begin
      rx_data[rx_count] = rx_m_tdata;
      rx_last[rx_count] = rx_m_tlast;
      rx_count          = rx_count + 1;
    end
  end

  always @(posedge clk_slow) begin
    if (rst_n && tx_m_tvalid && tx_m_tready) begin
      tx_data[tx_count] = tx_m_tdata;
      tx_last[tx_count] = tx_m_tlast;
      tx_count          = tx_count + 1;
    end
  end

  // Cycles the fast writer was held off by tready
  int tx_stall_cycles;

  always @(posedge clk_fast) begin
    if (rst_n && tx_s_tvalid && !tx_s_tready) begin
      tx_stall_cycles = tx_stall_cycles + 1;
    end
  end

  // The wrapper must not give the inner FIFO a write while full or a read while empty.
  // The inner FIFO would ignore it, so the bench watches the enables of dut_rx.
  int wr_full_hits;
  int rd_empty_hits;

  always @(posedge clk_slow) begin
    if (rst_n && dut_rx.u_fifo.wr_en && dut_rx.u_fifo.wr_full) begin
      wr_full_hits = wr_full_hits + 1;
    end
  end

  always @(posedge clk_fast) begin
    if (rst_n && dut_rx.u_fifo.rd_en && dut_rx.u_fifo.rd_empty) begin
      rd_empty_hits = rd_empty_hits + 1;
    end
  end

  // Writers send counting bytes and go to the next one only after an accepted beat.
  // tvalid stays high between beats, so the fast writer outruns its reader in T3.
  task automatic send_slow(input int n);
    int i;
    i = 0;
    @(negedge clk_slow);
    while (i < n) begin
      rx_s_tdata  = 8'(i);
      rx_s_tlast  = (i == n - 1);
      rx_s_tvalid = 1'b1;
      @(posedge clk_slow);
      if (rx_s_tready) begin
        i++;
      end
      @(negedge clk_slow);
    end
    rx_s_tvalid = 1'b0;
    rx_s_tlast  = 1'b0;
  endtask

  task automatic send_fast(input int n);
    int i;
    i = 0;
    @(negedge clk_fast);
    while (i < n) begin
      tx_s_tdata  = 8'(i);
      tx_s_tlast  = (i == n - 1);
      tx_s_tvalid = 1'b1;
      @(posedge clk_fast);
      if (tx_s_tready) begin
        i++;
      end
      @(negedge clk_fast);
    end
    tx_s_tvalid = 1'b0;
    tx_s_tlast  = 1'b0;
  endtask

  // Test sequence
  initial begin
    rx_s_tdata      = '0;
    rx_s_tvalid     = 1'b0;
    rx_s_tlast      = 1'b0;
    rx_m_tready     = 1'b0;
    tx_s_tdata      = '0;
    tx_s_tvalid     = 1'b0;
    tx_s_tlast      = 1'b0;
    tx_m_tready     = 1'b0;
    rx_count        = 0;
    tx_count        = 0;
    tx_stall_cycles = 0;
    wr_full_hits    = 0;
    rd_empty_hits   = 0;

    rst_n = 1'b0;
    repeat (10) @(posedge clk_slow);
    rst_n = 1'b1;
    repeat (4) @(posedge clk_slow);

    // T1. Both FIFOs are empty and ready after reset
    $display("\n[T1] Reset state");
    check_int("rx fifo empty after reset", int'(rx_m_tvalid), 0);
    check_int("tx fifo empty after reset", int'(tx_m_tvalid), 0);
    check_int("rx fifo accepts writes",    int'(rx_s_tready), 1);
    check_int("tx fifo accepts writes",    int'(tx_s_tready), 1);

    // T2 and T3. Both readers open, and the same stream goes through each crossing
    $display("\n[T2/T3] Stream %0d bytes across both crossings", NUM_BYTES);
    rx_m_tready = 1'b1;
    tx_m_tready = 1'b1;

    fork
      send_slow(NUM_BYTES);
      send_fast(NUM_BYTES);
    join

    repeat (200) @(posedge clk_slow);  // let the tail drain

    check_int("slow->fast byte count", rx_count, NUM_BYTES);
    check_int("fast->slow byte count", tx_count, NUM_BYTES);

    begin
      int rx_bad;
      int tx_bad;
      int rx_last_bad;
      int tx_last_bad;
      rx_bad      = 0;
      tx_bad      = 0;
      rx_last_bad = 0;
      tx_last_bad = 0;
      for (int i = 0; i < NUM_BYTES; i++) begin
        if (rx_data[i] !== 8'(i)) begin
          rx_bad++;
        end
        if (tx_data[i] !== 8'(i)) begin
          tx_bad++;
        end
        if (rx_last[i] !== (i == NUM_BYTES-1)) begin
          rx_last_bad++;
        end
        if (tx_last[i] !== (i == NUM_BYTES-1)) begin
          tx_last_bad++;
        end
      end
      check_int("slow->fast data in order",  rx_bad, 0);
      check_int("fast->slow data in order",  tx_bad, 0);
      check_int("slow->fast tlast position", rx_last_bad, 0);
      check_int("fast->slow tlast position", tx_last_bad, 0);
    end

    // T4. The fast writer feeds a slow reader, so it must have been held off.
    // Otherwise the full flag was never tested.
    $display("\n[T4] Back-pressure genuinely exercised");
    check_int("fast->slow writer was stalled", (tx_stall_cycles > 0) ? 1 : 0, 1);
    $display("       (writer stalled for %0d cycles)", tx_stall_cycles);

    // T5 and T6. Park the reader and fill the FIFO, which must report full.
    // Then drain it and check that nothing was lost or repeated.
    $display("\n[T5/T6] Reader parked: fill to full, then drain");
    rx_count    = 0;
    rx_m_tready = 1'b0;

    fork
      send_slow(DEPTH);  // exactly fills the FIFO
      begin
        repeat (40) @(posedge clk_slow);  // wait until the writer has filled the FIFO
        check_int("fifo reports full with reader parked", int'(rx_s_tready), 0);
      end
    join

    check_int("nothing emitted while reader parked", rx_count, 0);

    rx_m_tready = 1'b1;  // open the drain
    repeat (100) @(posedge clk_fast);
    check_int("all buffered bytes drained", rx_count, DEPTH);

    begin
      int bad;
      bad = 0;
      for (int i = 0; i < DEPTH; i++) begin
        if (rx_data[i] !== 8'(i)) begin
          bad++;
        end
      end
      check_int("drained data intact", bad, 0);
    end

    // T7. almost_full is low until fewer than AF_THRESH entries are free, then high.
    // The TX generator starts a frame only when this flag is low.
    $display("\n[T7] almost_full threshold (fast->slow)");
    tx_m_tready = 1'b1;
    repeat (40) @(posedge clk_slow);  // make sure the TX FIFO is empty
    check_int("almost_full low when empty", int'(tx_almost_full), 0);

    // Park the reader, then fill until exactly AF_THRESH entries are free. The flag stays low.
    tx_m_tready = 1'b0;
    repeat (4) @(posedge clk_fast);  // the parked read pointer settles
    send_fast(DEPTH - AF_THRESH);
    repeat (4) @(posedge clk_fast);
    check_int("almost_full low at threshold boundary", int'(tx_almost_full), 0);

    // One more entry leaves fewer than AF_THRESH free
    send_fast(1);
    repeat (4) @(posedge clk_fast);
    check_int("almost_full high past threshold", int'(tx_almost_full), 1);

    // Drain, and the flag clears
    tx_m_tready = 1'b1;
    repeat (60) @(posedge clk_slow);
    check_int("almost_full clears after drain", int'(tx_almost_full), 0);

    // T8. Push while full, then pull while empty. Neither may reach the inner FIFO.
    $display("\n[T8] Write when full and read when empty are ignored");
    rx_count    = 0;
    rx_m_tready = 1'b0;
    send_slow(DEPTH);                 // fill with the reader parked
    repeat (40) @(posedge clk_slow);  // margin only, the FIFO is full once send_slow returns
    @(negedge clk_slow);
    rx_s_tdata  = 8'hEE;
    rx_s_tlast  = 1'b1;
    rx_s_tvalid = 1'b1;               // keep pushing while full
    repeat (8) @(posedge clk_slow);
    @(negedge clk_slow);
    rx_s_tvalid = 1'b0;
    rx_s_tlast  = 1'b0;
    check_int("write while full not passed on", wr_full_hits, 0);

    rx_m_tready = 1'b1;  // drain, then keep pulling
    repeat (100) @(posedge clk_fast);
    check_int("read while empty not passed on", rd_empty_hits, 0);
    check_int("only the DEPTH real bytes came out", rx_count, DEPTH);

    // Summary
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

  // Watchdog
  initial begin
    #500000;
    $display("  [FAIL] watchdog timeout");
    $fatal(1, "watchdog timeout");
  end

endmodule
