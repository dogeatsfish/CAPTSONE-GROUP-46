//==============================================================================
// order_book_array_sva
//
// Assertions for order_book_array, bound into it.
//
// The bind at the bottom of this file leaves the RTL untouched. The checker
// connects by name to the book's signals and to three state decodes.
//
// s_axis_tready is high only in IDLE, so the sender must hold an update until
// the book takes it.
//
// Clock is core_clk. Nothing is checked or counted while core_rst_n is low or
// rst_q is high.
// See cdc_fifo_sva.sv for the [SVA-FAIL] and [SVA-COVER] conventions.
//==============================================================================

module order_book_array_sva
  import ct_pkg::*;
(
  input logic                     core_clk,
  input logic                     core_rst_n,
  input logic                     rst_q,           // the book's registered ~core_rst_n

  // Ports of the book
  input logic                     s_axis_tvalid,
  input logic                     s_axis_tready,
  input logic [BOOK_UPDATE_W-1:0] s_axis_tdata,
  input logic [NUM_ASSETS-1:0]    book_busy,
  input logic [NUM_ASSETS-1:0]    tob_updated,

  // Signals inside the book
  input logic                     in_idle,         // state == IDLE
  input logic                     in_store,        // state == STORE
  input logic                     in_decode,       // state == DECODE
  input logic                     is_miss,         // REDUCE at a price not on the side
  input logic [ASSET_IDX_W-1:0]   update_asset_q
);

  default clocking cb @(posedge core_clk); endclocking

  // Valid stays high and the data stays put until the book is ready
  a_axis_hold: assert property (disable iff (!core_rst_n || rst_q)
      (s_axis_tvalid && !s_axis_tready) |=> (s_axis_tvalid && $stable(s_axis_tdata)))
    else $error("[SVA-FAIL] order_book_array.a_axis_hold: tvalid dropped or tdata changed while tready was low");

  // A rejected REDUCE goes back to IDLE and never pulses tob_updated
  a_reduce_miss_quiet: assert property (disable iff (!core_rst_n || rst_q)
      (in_decode && is_miss) |=> (in_idle && !(|tob_updated)) ##1 !(|tob_updated))
    else $error("[SVA-FAIL] order_book_array.a_reduce_miss_quiet: rejected REDUCE left IDLE-bound path or pulsed tob_updated");

  // Per asset checks
  for (genvar a = 0; a < NUM_ASSETS; a++) begin : g_asset
    // book_busy falls within 8 cycles of rising
    a_busy_bound: assert property (disable iff (!core_rst_n || rst_q)
        $rose(book_busy[a]) |-> ##[1:8] !book_busy[a])
      else $error("[SVA-FAIL] order_book_array.a_busy_bound: book_busy[%0d] high for more than 8 cycles", a);

    // tob_updated only in the cycle after STORE for this asset, and never while it is busy
    a_tob_store: assert property (disable iff (!core_rst_n || rst_q)
        tob_updated[a] |-> $past(in_store && update_asset_q == ASSET_IDX_W'(a)) && !book_busy[a])
      else $error("[SVA-FAIL] order_book_array.a_tob_store: tob_updated[%0d] not right after STORE", a);
  end

  // Cover counters, printed at the end of the run
  int unsigned c_update      = 0;  // cycles with s_axis_tvalid high
  int unsigned c_busy        = 0;  // times a book became busy
  int unsigned c_tob_updated = 0;  // cycles with a top of book change

  // Registered copy instead of $past. xsim needs an explicit clock for $past
  // outside a property, and Verilator rejects that form.
  logic [NUM_ASSETS-1:0] book_busy_q;  // book_busy one cycle ago

  always @(posedge core_clk) begin
    book_busy_q <= book_busy;
  end

  always @(posedge core_clk) begin
    if (core_rst_n && !rst_q) begin
      if (s_axis_tvalid) begin
        c_update++;
      end
      if (|(book_busy & ~book_busy_q)) begin
        c_busy++;
      end
      if (|tob_updated) begin
        c_tob_updated++;
      end
    end
  end

  final begin
    $display("[SVA-COVER] %m c_update %0d", c_update);
    $display("[SVA-COVER] %m c_busy %0d", c_busy);
    $display("[SVA-COVER] %m c_tob_updated %0d", c_tob_updated);
  end

endmodule

bind order_book_array order_book_array_sva u_sva (
  .in_idle   (state == IDLE),
  .in_store  (state == STORE),
  .in_decode (state == DECODE),
  .*
);
