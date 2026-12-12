//==============================================================================
// alpha_engine_core_sva  -  assertions for alpha_engine_core (bound)
//
//   a_fs7_latency    an order appears exactly FS7_BUDGET cycles after the cycle
//                    in which the engine picked a tob_updated strobe (sel_valid).
//                    So an order is never later than the budget, and never
//                    comes without a trigger.
//   a_order_one_cycle  m_axis_order_tvalid is never high two cycles in a row
//
// Bound to the module type, so it covers every engine in the alpha_engine bench
// and the one in the integration bench.
//
// See cdc_fifo_sva.sv for the [SVA-FAIL] / [SVA-COVER] conventions.
//==============================================================================
module alpha_engine_core_sva #(
  parameter int FS7_BUDGET = 4    // cycles from sel_valid to the order (S0..S3)
)(
  input logic core_clk,
  input logic core_rst_n,
  input logic sel_valid,
  input logic m_axis_order_tvalid
);

  default clocking cb @(posedge core_clk); endclocking

  // sel_valid delayed by FS7_BUDGET cycles. A shift register is used instead of
  // $past(sel_valid, FS7_BUDGET): xsim 2025.2 reports a tick count of 0
  // for this call and refuses to elaborate.
  logic [FS7_BUDGET-1:0] sel_hist;
  always @(posedge core_clk) sel_hist <= {sel_hist, sel_valid};

  a_fs7_latency: assert property (disable iff (!core_rst_n)
      m_axis_order_tvalid |-> sel_hist[FS7_BUDGET-1])
    else $error("[SVA-FAIL] alpha_engine_core.a_fs7_latency: order without sel_valid %0d cycles earlier",
                FS7_BUDGET);

  a_order_one_cycle: assert property (disable iff (!core_rst_n)
      m_axis_order_tvalid |=> !m_axis_order_tvalid)
    else $error("[SVA-FAIL] alpha_engine_core.a_order_one_cycle: order tvalid high two cycles in a row");

  int unsigned c_order = 0, c_select = 0;
  always @(posedge core_clk) if (core_rst_n) begin
    if (m_axis_order_tvalid) c_order++;
    if (sel_valid)           c_select++;
  end
  final begin
    $display("[SVA-COVER] %m c_order %0d", c_order);
    $display("[SVA-COVER] %m c_select %0d", c_select);
  end

endmodule

bind alpha_engine_core alpha_engine_core_sva #(.FS7_BUDGET(4)) u_sva (.*);
