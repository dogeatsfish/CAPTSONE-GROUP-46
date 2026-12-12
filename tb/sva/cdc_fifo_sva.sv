//==============================================================================
// cdc_fifo_sva  -  assertions for cdc_fifo, bound into every instance
//
// Bound with `bind` (bottom of this file), so the RTL is untouched and synth.f
// never sees it. Covers both FIFOs of the chip (rx_fifo, tx_fifo) through
// axis_cdc_fifo, and the cdc_fifo bench.
//
//   a_no_wr_full   no write while full     (the write would be dropped)
//   a_no_rd_empty  no read while empty     (the read would return a stale word)
//   a_wgray_1bit   write Gray pointer changes by at most one bit per wr_clk
//   a_rgray_1bit   read Gray pointer changes by at most one bit per rd_clk
//
// Failures print "[SVA-FAIL]"; run_tb.py fails the bench on any of them.
// xsim 2025.2 ignores `cover property`, so each condition is also counted in
// a plain counter and printed as "[SVA-COVER] <scope> <name> <hits>" at the end
// of the run (see sim/README.md, SVA section).
//==============================================================================
module cdc_fifo_sva #(
  parameter int ADDR_W = 5
)(
  input logic              wr_clk,
  input logic              wr_rst_n,
  input logic              wr_en,
  input logic              wr_full,
  input logic              rd_clk,
  input logic              rd_rst_n,
  input logic              rd_en,
  input logic              rd_empty,
  input logic [ADDR_W:0]   wgray,
  input logic [ADDR_W:0]   rgray
);

  a_no_wr_full: assert property (@(posedge wr_clk) disable iff (!wr_rst_n)
      !(wr_en && wr_full))
    else $error("[SVA-FAIL] cdc_fifo.a_no_wr_full: wr_en while wr_full");

  a_no_rd_empty: assert property (@(posedge rd_clk) disable iff (!rd_rst_n)
      !(rd_en && rd_empty))
    else $error("[SVA-FAIL] cdc_fifo.a_no_rd_empty: rd_en while rd_empty");

  a_wgray_1bit: assert property (@(posedge wr_clk) disable iff (!wr_rst_n)
      $countones(wgray ^ $past(wgray)) <= 1)
    else $error("[SVA-FAIL] cdc_fifo.a_wgray_1bit: wgray changed by more than one bit");

  a_rgray_1bit: assert property (@(posedge rd_clk) disable iff (!rd_rst_n)
      $countones(rgray ^ $past(rgray)) <= 1)
    else $error("[SVA-FAIL] cdc_fifo.a_rgray_1bit: rgray changed by more than one bit");

  // Covers: the FIFO filled up, ran empty after data, and both pointers moved.
  int unsigned c_full = 0, c_empty = 0, c_wgray_step = 0, c_rgray_step = 0;
  // Registered copies instead of $past: xsim needs an explicit clock for $past
  // outside a property, and Verilator rejects that form.
  logic [ADDR_W:0] wgray_q, rgray_q;
  logic            rd_empty_q;
  always @(posedge wr_clk) wgray_q <= wgray;
  always @(posedge rd_clk) begin
    rgray_q    <= rgray;
    rd_empty_q <= rd_empty;
  end
  always @(posedge wr_clk) if (wr_rst_n) begin
    if (wr_full)            c_full++;
    if (wgray != wgray_q)   c_wgray_step++;
  end
  always @(posedge rd_clk) if (rd_rst_n) begin
    if (rd_empty && !rd_empty_q) c_empty++;
    if (rgray != rgray_q)        c_rgray_step++;
  end
  final begin
    $display("[SVA-COVER] %m c_full %0d", c_full);
    $display("[SVA-COVER] %m c_empty %0d", c_empty);
    $display("[SVA-COVER] %m c_wgray_step %0d", c_wgray_step);
    $display("[SVA-COVER] %m c_rgray_step %0d", c_rgray_step);
  end

endmodule

bind cdc_fifo cdc_fifo_sva #(.ADDR_W(ADDR_W)) u_sva (.*);
