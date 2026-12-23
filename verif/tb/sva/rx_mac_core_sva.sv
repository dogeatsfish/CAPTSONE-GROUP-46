//==============================================================================
// rx_mac_core_sva
//
// Assertions for rx_mac_core. It is bound to the module, so the RTL is unchanged.
//
// a_tuser_on_tlast  m_axis_tuser is high only on a tlast beat.
// a_tvalid_stream   m_axis_tvalid is high only in STREAM_PAYLOAD.
// a_tlast_tvalid    m_axis_tlast is high only with m_axis_tvalid.
//
// See cdc_fifo_sva.sv for the [SVA-FAIL] and [SVA-COVER] conventions.
//==============================================================================

module rx_mac_core_sva (
  input logic rgmii_rx_clk,
  input logic rgmii_rst_n,
  input logic m_axis_tvalid,
  input logic m_axis_tlast,
  input logic m_axis_tuser,
  input logic in_stream      // state == STREAM_PAYLOAD
);

  default clocking cb @(posedge rgmii_rx_clk); endclocking

  a_tuser_on_tlast: assert property (disable iff (!rgmii_rst_n)
      m_axis_tuser |-> (m_axis_tvalid && m_axis_tlast))
    else $error("[SVA-FAIL] rx_mac_core.a_tuser_on_tlast: tuser off the tlast beat");

  a_tvalid_stream: assert property (disable iff (!rgmii_rst_n)
      m_axis_tvalid |-> in_stream)
    else $error("[SVA-FAIL] rx_mac_core.a_tvalid_stream: tvalid outside STREAM_PAYLOAD");

  a_tlast_tvalid: assert property (disable iff (!rgmii_rst_n)
      m_axis_tlast |-> m_axis_tvalid)
    else $error("[SVA-FAIL] rx_mac_core.a_tlast_tvalid: tlast without tvalid");

  // Coverage, frames ended and frames ended bad
  int unsigned c_frame = 0;
  int unsigned c_bad   = 0;

  always @(posedge rgmii_rx_clk) begin
    if (rgmii_rst_n) begin
      if (m_axis_tvalid && m_axis_tlast) begin
        c_frame++;
      end
      if (m_axis_tuser) begin
        c_bad++;
      end
    end
  end

  final begin
    $display("[SVA-COVER] %m c_frame %0d", c_frame);
    $display("[SVA-COVER] %m c_bad %0d", c_bad);
  end

endmodule

bind rx_mac_core rx_mac_core_sva u_sva (.in_stream(state == STREAM_PAYLOAD), .*);
