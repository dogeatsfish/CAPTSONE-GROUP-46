//==============================================================================
// outbound_tx_generator_sva
//
// Assertions for outbound_tx_generator, bound to it.
//
//   a_busy_tready   s_axis_trade_tready stays low for FRAME_BYTES cycles after an accept
//   a_frame         an accept gives FRAME_BYTES beats of tvalid in a row, tlast on the last only
//   a_tlast_tvalid  m_axis_tlast only with m_axis_tvalid
//   a_frame_start   every frame starts from an accepted trade
//
// The first beat comes two cycles after the accept, one of them for the output register.
// See cdc_fifo_sva.sv for the [SVA-FAIL] and [SVA-COVER] conventions.
//==============================================================================

module outbound_tx_generator_sva #(
  parameter int FRAME_BYTES = 77  // IPv4 header, UDP header, Enter Order and latency trailer
)(
  input logic core_clk,
  input logic core_rst_n,
  input logic s_axis_trade_tvalid,
  input logic s_axis_trade_tready,
  input logic m_axis_tvalid,
  input logic m_axis_tlast
);

  default clocking cb @(posedge core_clk); endclocking

  logic accept;  // a trade is taken this cycle
  assign accept = s_axis_trade_tvalid && s_axis_trade_tready;

  a_busy_tready: assert property (disable iff (!core_rst_n)
      accept |=> !s_axis_trade_tready [*FRAME_BYTES])
    else $error("[SVA-FAIL] outbound_tx_generator.a_busy_tready: tready high while a frame is being generated");

  a_frame: assert property (disable iff (!core_rst_n)
      accept |=> ##1 (m_axis_tvalid && !m_axis_tlast) [*FRAME_BYTES-1]
                 ##1 (m_axis_tvalid &&  m_axis_tlast))
    else $error("[SVA-FAIL] outbound_tx_generator.a_frame: frame is not %0d bytes with one tlast", FRAME_BYTES);

  a_tlast_tvalid: assert property (disable iff (!core_rst_n)
      m_axis_tlast |-> m_axis_tvalid)
    else $error("[SVA-FAIL] outbound_tx_generator.a_tlast_tvalid: tlast without tvalid");

  a_frame_start: assert property (disable iff (!core_rst_n)
      $rose(m_axis_tvalid) |-> $past(accept, 2))
    else $error("[SVA-FAIL] outbound_tx_generator.a_frame_start: frame without an accepted trade");

  // Cover counters, printed at the end of the run
  int unsigned c_accept   = 0;  // trades accepted
  int unsigned c_frame    = 0;  // frames finished
  int unsigned c_held_off = 0;  // cycles a trade waited because the generator was not ready

  always @(posedge core_clk) begin
    if (core_rst_n) begin
      if (accept) begin
        c_accept++;
      end
      if (m_axis_tvalid && m_axis_tlast) begin
        c_frame++;
      end
      if (s_axis_trade_tvalid && !s_axis_trade_tready) begin
        c_held_off++;
      end
    end
  end

  final begin
    $display("[SVA-COVER] %m c_accept %0d", c_accept);
    $display("[SVA-COVER] %m c_frame %0d", c_frame);
    $display("[SVA-COVER] %m c_held_off %0d", c_held_off);
  end

endmodule

bind outbound_tx_generator outbound_tx_generator_sva u_sva (.*);
