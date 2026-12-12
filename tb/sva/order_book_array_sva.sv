//==============================================================================
// order_book_array_sva  -  assertions for order_book_array (bound)
//
//   a_axis_hold     AXI-stream hold: while s_axis_tvalid && !s_axis_tready, the
//                   next cycle tvalid is still high and tdata is unchanged.
//                   s_axis_tready is high only in IDLE, so the sender must hold
//                   an update until the book takes it (TODO.md "Replace loses
//                   the new order").
//   a_reduce_miss_quiet  a REDUCE that is rejected (no exact price) never
//                   pulses tob_updated and never reaches STORE.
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
  input logic                  s_axis_tready,
  input logic [BOOK_UPDATE_W-1:0] s_axis_tdata,
  input logic [NUM_ASSETS-1:0] book_busy,
  input logic [NUM_ASSETS-1:0] tob_updated,
  input logic                  in_idle,         // state == IDLE
  input logic                  in_store,        // state == STORE
  input logic                  in_dist,         // state == SEARCH_DIST
  input logic                  reduce_miss,     // REDUCE with no exact price
  input logic [ASSET_IDX_W-1:0] tgt_asset
);

  default clocking cb @(posedge core_clk); endclocking

  a_axis_hold: assert property (disable iff (!core_rst_n || core_rst_sync)
      (s_axis_tvalid && !s_axis_tready) |=> (s_axis_tvalid && $stable(s_axis_tdata)))
    else $error("[SVA-FAIL] order_book_array.a_axis_hold: tvalid dropped or tdata changed while tready was low");

  a_reduce_miss_quiet: assert property (disable iff (!core_rst_n || core_rst_sync)
      (in_dist && reduce_miss) |=> (in_idle && !(|tob_updated)) ##1 !(|tob_updated))
    else $error("[SVA-FAIL] order_book_array.a_reduce_miss_quiet: rejected REDUCE left IDLE-bound path or pulsed tob_updated");

  for (genvar a = 0; a < NUM_ASSETS; a++) begin : g_asset
    a_busy_bound: assert property (disable iff (!core_rst_n || core_rst_sync)
        $rose(book_busy[a]) |-> ##[1:8] !book_busy[a])
      else $error("[SVA-FAIL] order_book_array.a_busy_bound: book_busy[%0d] high for more than 8 cycles", a);

    a_tob_store: assert property (disable iff (!core_rst_n || core_rst_sync)
        tob_updated[a] |-> $past(in_store && tgt_asset == ASSET_IDX_W'(a)) && !book_busy[a])
      else $error("[SVA-FAIL] order_book_array.a_tob_store: tob_updated[%0d] not right after STORE", a);
  end

  int unsigned c_update = 0, c_busy = 0, c_tob_updated = 0;
  // Registered copy instead of $past: xsim needs an explicit clock for $past
  // outside a property, and Verilator rejects that form.
  logic [NUM_ASSETS-1:0] book_busy_q;
  always @(posedge core_clk) book_busy_q <= book_busy;
  always @(posedge core_clk) if (core_rst_n && !core_rst_sync) begin
    if (s_axis_tvalid)  c_update++;
    if (|(book_busy & ~book_busy_q)) c_busy++;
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
  .in_dist  (state == SEARCH_DIST),
  .reduce_miss (tgt_type == MSG_REDUCE && !hit_exact_central),
  .*
);
