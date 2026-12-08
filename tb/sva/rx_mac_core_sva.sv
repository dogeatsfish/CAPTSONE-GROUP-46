//==============================================================================
// rx_mac_core_sva  -  assertions for rx_mac_core (bound, no RTL change)
//
//   a_err_after_tlast  rx_error only on the cycle right after a tlast beat
//                      (so never outside a frame, and never for filtered or
//                      runt frames, which have no tlast)
//   a_err_one_cycle    rx_error is a one-cycle pulse
//   a_tvalid_stream    m_axis_tvalid only in STREAM_PAYLOAD
//   a_tlast_tvalid     m_axis_tlast only with m_axis_tvalid
//
// See cdc_fifo_sva.sv for the [SVA-FAIL] / [SVA-COVER] conventions.
//==============================================================================
module rx_mac_core_sva (
  input logic rgmii_rx_clk,
  input logic rgmii_rst_n,
  input logic m_axis_tvalid,
  input logic m_axis_tlast,
  input logic rx_error,
  input logic in_stream      // state == STREAM_PAYLOAD
);

  default clocking cb @(posedge rgmii_rx_clk); endclocking

  a_err_after_tlast: assert property (disable iff (!rgmii_rst_n)
      rx_error |-> $past(m_axis_tvalid && m_axis_tlast))
    else $error("[SVA-FAIL] rx_mac_core.a_err_after_tlast: rx_error not one cycle after tlast");

  a_err_one_cycle: assert property (disable iff (!rgmii_rst_n)
      rx_error |=> !rx_error)
    else $error("[SVA-FAIL] rx_mac_core.a_err_one_cycle: rx_error high for two cycles");

  a_tvalid_stream: assert property (disable iff (!rgmii_rst_n)
      m_axis_tvalid |-> in_stream)
    else $error("[SVA-FAIL] rx_mac_core.a_tvalid_stream: tvalid outside STREAM_PAYLOAD");

  a_tlast_tvalid: assert property (disable iff (!rgmii_rst_n)
      m_axis_tlast |-> m_axis_tvalid)
    else $error("[SVA-FAIL] rx_mac_core.a_tlast_tvalid: tlast without tvalid");

  int unsigned c_frame = 0, c_rx_error = 0;
  always @(posedge rgmii_rx_clk) if (rgmii_rst_n) begin
    if (m_axis_tvalid && m_axis_tlast) c_frame++;
    if (rx_error)                      c_rx_error++;
  end
  final begin
    $display("[SVA-COVER] %m c_frame %0d", c_frame);
    $display("[SVA-COVER] %m c_rx_error %0d", c_rx_error);
  end

endmodule

bind rx_mac_core rx_mac_core_sva u_sva (.in_stream(state == STREAM_PAYLOAD), .*);
