//==============================================================================
// order_book_array_sva  -  assertions for order_book_array (bound)
//
//   a_tvalid_idle   s_axis_tvalid only while the FSM is in IDLE. s_axis_tready
//                   is tied high, so an update arriving in any other state is
//                   lost. This is TODO.md "Replace loses the new order": a Replace makes the parser
//                   emit DELETE and ADD on consecutive cycles and the ADD is
//                   dropped. It only fires with +REPLACE_PCT in integration_crv.
//   a_busy_bound    book_busy[a] falls within 8 cycles of rising
//   a_tob_store     tob_updated[a] only in the cycle after STORE for asset a,
//                   and never while book a is busy
//
// See cdc_fifo_sva.sv for the [SVA-FAIL] / [SVA-COVER] conventions.
//==============================================================================
module order_book_array_sva
  import ct_pkg::*;
(
  input logic                  core_clk,
  input logic                  core_rst_n,
  input logic                  core_rst_sync,   // registered ~core_rst_n (sync reset)
  input logic                  s_axis_tvalid,
  input logic [NUM_ASSETS-1:0] book_busy,
  input logic [NUM_ASSETS-1:0] tob_updated,
  input logic                  in_idle,         // state == IDLE
  input logic                  in_store,        // state == STORE
  input logic [ASSET_IDX_W-1:0] tgt_asset
);

  default clocking cb @(posedge core_clk); endclocking

  a_tvalid_idle: assert property (disable iff (!core_rst_n || core_rst_sync)
      s_axis_tvalid |-> in_idle)
    else $error("[SVA-FAIL] order_book_array.a_tvalid_idle: update presented outside IDLE (lost; see TODO.md: Replace loses the new order)");

  for (genvar a = 0; a < NUM_ASSETS; a++) begin : g_asset
    a_busy_bound: assert property (disable iff (!core_rst_n || core_rst_sync)
        $rose(book_busy[a]) |-> ##[1:8] !book_busy[a])
      else $error("[SVA-FAIL] order_book_array.a_busy_bound: book_busy[%0d] high for more than 8 cycles", a);

    a_tob_store: assert property (disable iff (!core_rst_n || core_rst_sync)
        tob_updated[a] |-> $past(in_store && tgt_asset == ASSET_IDX_W'(a)) && !book_busy[a])
      else $error("[SVA-FAIL] order_book_array.a_tob_store: tob_updated[%0d] not right after STORE", a);
  end

  int unsigned c_update = 0, c_busy = 0, c_tob_updated = 0;
  always @(posedge core_clk) if (core_rst_n && !core_rst_sync) begin
    if (s_axis_tvalid)  c_update++;
    if (|(book_busy & ~$past(book_busy, 1, 1, @(posedge core_clk)))) c_busy++;
    if (|tob_updated)   c_tob_updated++;
  end
  final begin
    $display("[SVA-COVER] %m c_update %0d", c_update);
    $display("[SVA-COVER] %m c_busy %0d", c_busy);
    $display("[SVA-COVER] %m c_tob_updated %0d", c_tob_updated);
  end

endmodule

bind order_book_array order_book_array_sva u_sva (
  .in_idle  (state == IDLE),
  .in_store (state == STORE),
  .*
);
