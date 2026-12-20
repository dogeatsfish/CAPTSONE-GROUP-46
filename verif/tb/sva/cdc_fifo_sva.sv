//==============================================================================
// cdc_fifo_sva
//
// Assertions for cdc_fifo, bound into every instance.
//
// The bind at the bottom of this file leaves the RTL untouched, so synth.f never
// sees it. It covers both FIFOs of the chip (rx_fifo and tx_fifo) through
// axis_cdc_fifo, and the cdc_fifo bench.
//
//   a_no_wr_full   no write while full, the write would be dropped
//   a_no_rd_empty  no read while empty, the read would return a stale word
//   a_wgray_1bit   the write Gray pointer changes by at most one bit per wr_clk
//   a_rgray_1bit   the read Gray pointer changes by at most one bit per rd_clk
//
// A failure prints "[SVA-FAIL]" and run_tb.py fails the bench on it. xsim ignores
// cover property, so each cover condition is counted in a plain counter and
// printed as "[SVA-COVER] <scope> <name> <hits>" at the end of the run.
// See verif/README.md, SVA section.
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

  // Cover counters. The FIFO filled, ran empty after data, and both pointers moved.
  int unsigned c_full       = 0;
  int unsigned c_empty      = 0;
  int unsigned c_wgray_step = 0;
  int unsigned c_rgray_step = 0;

  // Registered copies, used instead of $past. xsim needs an explicit clock for $past outside a
  // property, and Verilator rejects that form.
  logic [ADDR_W:0] wgray_q;
  logic [ADDR_W:0] rgray_q;
  logic            rd_empty_q;

  always @(posedge wr_clk) begin
    wgray_q <= wgray;
  end

  always @(posedge rd_clk) begin
    rgray_q    <= rgray;
    rd_empty_q <= rd_empty;
  end

  always @(posedge wr_clk) begin
    if (wr_rst_n) begin
      if (wr_full) begin
        c_full++;
      end
      if (wgray != wgray_q) begin
        c_wgray_step++;
      end
    end
  end

  always @(posedge rd_clk) begin
    if (rd_rst_n) begin
      if (rd_empty && !rd_empty_q) begin
        c_empty++;
      end
      if (rgray != rgray_q) begin
        c_rgray_step++;
      end
    end
  end

  final begin
    $display("[SVA-COVER] %m c_full %0d", c_full);
    $display("[SVA-COVER] %m c_empty %0d", c_empty);
    $display("[SVA-COVER] %m c_wgray_step %0d", c_wgray_step);
    $display("[SVA-COVER] %m c_rgray_step %0d", c_rgray_step);
  end

endmodule

bind cdc_fifo cdc_fifo_sva #(.ADDR_W(ADDR_W)) u_sva (.*);
