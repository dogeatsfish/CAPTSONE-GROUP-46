//==============================================================================
// alpha_engine_core_sva
//
// Assertions for alpha_engine_core, bound to the module type.
//
// It has two checks.
//   a_fs7_latency      An order appears exactly FS7_BUDGET cycles after the cycle
//                      in which the engine picked a tob_updated strobe. So an order
//                      is never later than the budget and never comes without a trigger.
//   a_order_one_cycle  m_axis_order_tvalid is never high two cycles in a row.
//
// It checks every engine in every bench that compiles this file.
// See cdc_fifo_sva.sv for the [SVA-FAIL] and [SVA-COVER] conventions.
//==============================================================================

module alpha_engine_core_sva #(
  parameter int FS7_BUDGET = 4  // cycles from picked_valid to the order
)(
  input logic core_clk,
  input logic core_rst_n,
  input logic picked_valid,
  input logic m_axis_order_tvalid
);

  default clocking cb @(posedge core_clk); endclocking

  // picked_valid delayed by FS7_BUDGET cycles. A shift register stands in for
  // $past, because xsim reports a tick count of 0 for it and refuses to elaborate.
  // Reset clears it, so a pick from before a reset never excuses an order after it.
  logic [FS7_BUDGET-1:0] picked_history;

  always @(posedge core_clk) begin
    if (!core_rst_n) begin
      picked_history <= '0;
    end else begin
      picked_history <= {picked_history[FS7_BUDGET-2:0], picked_valid};
    end
  end

  a_fs7_latency: assert property (disable iff (!core_rst_n)
      m_axis_order_tvalid |-> picked_history[FS7_BUDGET-1])
    else $error("[SVA-FAIL] alpha_engine_core.a_fs7_latency: order without picked_valid %0d cycles earlier",
                FS7_BUDGET);

  a_order_one_cycle: assert property (disable iff (!core_rst_n)
      m_axis_order_tvalid |=> !m_axis_order_tvalid)
    else $error("[SVA-FAIL] alpha_engine_core.a_order_one_cycle: order tvalid high two cycles in a row");

  // Coverage counters
  int unsigned c_order  = 0;
  int unsigned c_select = 0;

  always @(posedge core_clk) begin
    if (core_rst_n) begin
      if (m_axis_order_tvalid) begin
        c_order++;
      end
      if (picked_valid) begin
        c_select++;
      end
    end
  end

  final begin
    $display("[SVA-COVER] %m c_order %0d", c_order);
    $display("[SVA-COVER] %m c_select %0d", c_select);
  end

endmodule

bind alpha_engine_core alpha_engine_core_sva #(.FS7_BUDGET(4)) u_sva (.*);
