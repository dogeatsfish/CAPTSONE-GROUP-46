//==============================================================================
// cut_through_parser_sva  -  assertions for cut_through_parser (bound)
//
//   a_msg_gap          at least 21 cycles between msg_done pulses (shortest
//                      ITCH message, Delete 19 B + 2 B MoldUDP64 length). The
//                      resolve FSM relies on it.
//   a_resolve_idle     the resolve FSM is back in R_IDLE whenever msg_done
//                      fires, so no completed message is skipped
//   a_perr_after_tlast parser_error only two cycles after a tlast beat
//   a_perr_one_cycle   parser_error is a one-cycle pulse
//
// See cdc_fifo_sva.sv for the [SVA-FAIL] / [SVA-COVER] conventions.
//==============================================================================
module cut_through_parser_sva (
  input logic core_clk,
  input logic core_rst_n,
  input logic s_axis_tvalid,
  input logic s_axis_tlast,
  input logic msg_done,
  input logic res_idle,      // res_state == R_IDLE
  input logic parser_error,
  input logic m_axis_tvalid
);

  default clocking cb @(posedge core_clk); endclocking

  a_msg_gap: assert property (disable iff (!core_rst_n)
      msg_done |=> !msg_done [*20])
    else $error("[SVA-FAIL] cut_through_parser.a_msg_gap: msg_done pulses less than 21 cycles apart");

  a_resolve_idle: assert property (disable iff (!core_rst_n)
      msg_done |-> res_idle)
    else $error("[SVA-FAIL] cut_through_parser.a_resolve_idle: msg_done while the resolve FSM is busy");

  a_perr_after_tlast: assert property (disable iff (!core_rst_n)
      parser_error |-> $past(s_axis_tvalid && s_axis_tlast, 2))
    else $error("[SVA-FAIL] cut_through_parser.a_perr_after_tlast: parser_error not 2 cycles after tlast");

  a_perr_one_cycle: assert property (disable iff (!core_rst_n)
      parser_error |=> !parser_error)
    else $error("[SVA-FAIL] cut_through_parser.a_perr_one_cycle: parser_error high for two cycles");

  int unsigned c_msg_done = 0, c_parser_error = 0, c_update = 0;
  always @(posedge core_clk) if (core_rst_n) begin
    if (msg_done)      c_msg_done++;
    if (parser_error)  c_parser_error++;
    if (m_axis_tvalid) c_update++;
  end
  final begin
    $display("[SVA-COVER] %m c_msg_done %0d", c_msg_done);
    $display("[SVA-COVER] %m c_parser_error %0d", c_parser_error);
    $display("[SVA-COVER] %m c_update %0d", c_update);
  end

endmodule

bind cut_through_parser cut_through_parser_sva u_sva (.res_idle(res_state == R_IDLE), .*);
