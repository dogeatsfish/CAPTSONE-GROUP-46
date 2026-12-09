//==============================================================================
// cut_through_parser_sva  -  assertions for cut_through_parser (bound)
//
//   a_msg_gap          at least 21 cycles between msg_done pulses (shortest
//                      ITCH message, Delete 19 B + 2 B MoldUDP64 length). The
//                      resolve FSM relies on it.
//   a_resolve_idle     the resolve FSM is back in R_IDLE whenever msg_done
//                      fires, so no completed message is skipped
//   a_axi_hold         m_axis_tvalid stays high and m_axis_tdata stays stable
//                      until m_axis_tready (AXI4-Stream)
//   a_msg_done_out_free  when msg_done is high the output register is empty or
//                      being taken this cycle, so an Add (loaded the next edge)
//                      never overwrites an update the book has not accepted
//   a_verdict_excl     frame_good and frame_bad are never high together
//   a_verdict_open     a pulse only if frame_open was high the cycle before
//   a_verdict_open_low frame_open is low in a pulse cycle
//   a_verdict_idle     no pulse while the output register holds an update
//   a_open_no_pending  frame_open never rises while a verdict is still pending
//                      (the previous frame's pulse always comes first)
//   a_csum_len_lo      csum_len_lo == (pkt_idx == 25) in every cycle
//   a_csum_on          csum_on == (pkt_idx >= 12) in every cycle
//
// See cdc_fifo_sva.sv for the [SVA-FAIL] / [SVA-COVER] conventions.
//==============================================================================
module cut_through_parser_sva
  import ct_pkg::*;
(
  input logic core_clk,
  input logic core_rst_n,
  input logic s_axis_tvalid,
  input logic s_axis_tlast,
  input logic msg_done,
  input logic res_idle,      // res_state == R_IDLE
  input logic frame_open,
  input logic frame_good,
  input logic frame_bad,
  input logic v_pend,        // verdict known, waiting for the last update
  input logic [15:0] pkt_idx,
  input logic csum_len_lo,   // registered pkt_idx == 25 (UDP length low byte)
  input logic csum_on,       // registered pkt_idx >= 12 (checksum start)
  input logic m_axis_tvalid,
  input logic m_axis_tready,
  input logic [BOOK_UPDATE_W-1:0] m_axis_tdata
);

  default clocking cb @(posedge core_clk); endclocking

  a_msg_gap: assert property (disable iff (!core_rst_n)
      msg_done |=> !msg_done [*20])
    else $error("[SVA-FAIL] cut_through_parser.a_msg_gap: msg_done pulses less than 21 cycles apart");

  a_resolve_idle: assert property (disable iff (!core_rst_n)
      msg_done |-> res_idle)
    else $error("[SVA-FAIL] cut_through_parser.a_resolve_idle: msg_done while the resolve FSM is busy");

  a_axi_hold: assert property (disable iff (!core_rst_n)
      (m_axis_tvalid && !m_axis_tready) |=> (m_axis_tvalid && $stable(m_axis_tdata)))
    else $error("[SVA-FAIL] cut_through_parser.a_axi_hold: tvalid dropped or tdata changed before tready");

  a_msg_done_out_free: assert property (disable iff (!core_rst_n)
      msg_done |-> (!m_axis_tvalid || m_axis_tready))
    else $error("[SVA-FAIL] cut_through_parser.a_msg_done_out_free: msg_done while the output register is still occupied");

  a_verdict_excl: assert property (disable iff (!core_rst_n)
      !(frame_good && frame_bad))
    else $error("[SVA-FAIL] cut_through_parser.a_verdict_excl: frame_good and frame_bad together");

  a_verdict_open: assert property (disable iff (!core_rst_n)
      (frame_good || frame_bad) |-> $past(frame_open))
    else $error("[SVA-FAIL] cut_through_parser.a_verdict_open: verdict pulse without an open frame");

  a_verdict_open_low: assert property (disable iff (!core_rst_n)
      (frame_good || frame_bad) |-> !frame_open)
    else $error("[SVA-FAIL] cut_through_parser.a_verdict_open_low: frame_open high in a verdict cycle");

  // The pulse is registered on the edge it is decided, so the output register
  // must have been empty the cycle before.
  a_verdict_idle: assert property (disable iff (!core_rst_n)
      (frame_good || frame_bad) |-> !$past(m_axis_tvalid))
    else $error("[SVA-FAIL] cut_through_parser.a_verdict_idle: verdict pulse while an update was still in the output register");

  a_open_no_pending: assert property (disable iff (!core_rst_n)
      $rose(frame_open) |-> !v_pend)
    else $error("[SVA-FAIL] cut_through_parser.a_open_no_pending: frame_open rose while the previous verdict is pending");

  a_csum_len_lo: assert property (disable iff (!core_rst_n)
      csum_len_lo == (pkt_idx == 16'd25))
    else $error("[SVA-FAIL] cut_through_parser.a_csum_len_lo: csum_len_lo differs from pkt_idx == 25");

  a_csum_on: assert property (disable iff (!core_rst_n)
      csum_on == (pkt_idx >= 16'd12))
    else $error("[SVA-FAIL] cut_through_parser.a_csum_on: csum_on differs from pkt_idx >= 12");

  int unsigned c_msg_done = 0, c_good = 0, c_bad = 0, c_update = 0;
  always @(posedge core_clk) if (core_rst_n) begin
    if (msg_done)      c_msg_done++;
    if (frame_good)    c_good++;
    if (frame_bad)     c_bad++;
    if (m_axis_tvalid && m_axis_tready) c_update++;   // accepted updates
  end
  final begin
    $display("[SVA-COVER] %m c_msg_done %0d", c_msg_done);
    $display("[SVA-COVER] %m c_frame_good %0d", c_good);
    $display("[SVA-COVER] %m c_frame_bad %0d", c_bad);
    $display("[SVA-COVER] %m c_update %0d", c_update);
  end

endmodule

bind cut_through_parser cut_through_parser_sva u_sva (.res_idle(res_state == R_IDLE), .*);
