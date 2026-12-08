//==============================================================================
// pre_trade_risk_gateway_sva  -  assertions for pre_trade_risk_gateway (bound)
//
//   a_out_latency  m_axis_tx_tvalid only 5 cycles after s_axis_order_tvalid
//   a_out_data     an approved order leaves with the tdata/tuser it came in with
//   a_bucket_max   token_bucket never exceeds RATE_TOKENS
//
// See cdc_fifo_sva.sv for the [SVA-FAIL] / [SVA-COVER] conventions.
//==============================================================================
module pre_trade_risk_gateway_sva
  import ct_pkg::*;
#(
  parameter int RATE_TOKENS = 16,
  parameter int TB_W        = $clog2(RATE_TOKENS) + 1   // token_bucket width in the RTL
)(
  input logic               core_clk,
  input logic               rst_n,
  input logic [TRADE_W-1:0] s_axis_order_tdata,
  input logic               s_axis_order_tuser,
  input logic               s_axis_order_tvalid,
  input logic [TRADE_W-1:0] m_axis_tx_tdata,
  input logic               m_axis_tx_tuser,
  input logic               m_axis_tx_tvalid,
  input logic [TB_W-1:0]    token_bucket,
  input logic               refund_pulse
);

  default clocking cb @(posedge core_clk); endclocking

  a_out_latency: assert property (disable iff (!rst_n)
      m_axis_tx_tvalid |-> $past(s_axis_order_tvalid, 5))
    else $error("[SVA-FAIL] pre_trade_risk_gateway.a_out_latency: approved order not 5 cycles after its input");

  a_out_data: assert property (disable iff (!rst_n)
      m_axis_tx_tvalid |-> m_axis_tx_tdata == $past(s_axis_order_tdata, 5) &&
                           m_axis_tx_tuser == $past(s_axis_order_tuser, 5))
    else $error("[SVA-FAIL] pre_trade_risk_gateway.a_out_data: approved order data differs from its input");

  a_bucket_max: assert property (disable iff (!rst_n)
      token_bucket <= TB_W'(RATE_TOKENS))
    else $error("[SVA-FAIL] pre_trade_risk_gateway.a_bucket_max: token_bucket %0d > RATE_TOKENS %0d",
                token_bucket, RATE_TOKENS);

  int unsigned c_order = 0, c_approved = 0, c_dropped = 0, c_refund = 0, c_bucket_empty = 0;
  always @(posedge core_clk) if (rst_n) begin
    if (s_axis_order_tvalid) c_order++;
    if (m_axis_tx_tvalid)    c_approved++;
    if ($past(s_axis_order_tvalid, 5, 1, @(posedge core_clk)) && !m_axis_tx_tvalid) c_dropped++;
    if (refund_pulse)        c_refund++;
    if (token_bucket == '0 && $past(token_bucket, 1, 1, @(posedge core_clk)) != '0) c_bucket_empty++;
  end
  final begin
    $display("[SVA-COVER] %m c_order %0d", c_order);
    $display("[SVA-COVER] %m c_approved %0d", c_approved);
    $display("[SVA-COVER] %m c_dropped %0d", c_dropped);
    $display("[SVA-COVER] %m c_refund %0d", c_refund);
    $display("[SVA-COVER] %m c_bucket_empty %0d", c_bucket_empty);
  end

endmodule

bind pre_trade_risk_gateway pre_trade_risk_gateway_sva #(.RATE_TOKENS(RATE_TOKENS)) u_sva (.*);
