//==============================================================================
// pre_trade_risk_gateway_sva  -  assertions for pre_trade_risk_gateway (bound)
//
//   a_out_hold     tvalid/tdata/tuser hold until m_axis_tx_tready
//   a_q_order      rd_ptr <= conf_ptr <= wr_ptr, occupancy <= 8
//   a_no_out_kill  no output once the kill switch has been latched for a cycle
//   a_bucket_max   token_bucket never exceeds RATE_TOKENS
//
// See cdc_fifo_sva.sv for the [SVA-FAIL] / [SVA-COVER] conventions.
//==============================================================================
module pre_trade_risk_gateway_sva
  import ct_pkg::*;
#(
  parameter int RATE_TOKENS = 16,
  parameter int TB_W        = $clog2(RATE_TOKENS + 1)   // token_bucket width in the RTL
)(
  input logic               core_clk,
  input logic               rst_n,
  input logic [TRADE_W-1:0] s_axis_order_tdata,
  input logic               s_axis_order_tuser,
  input logic               s_axis_order_tvalid,
  input logic [TRADE_W-1:0] m_axis_tx_tdata,
  input logic               m_axis_tx_tuser,
  input logic               m_axis_tx_tvalid,
  input logic               m_axis_tx_tready,
  input logic [TB_W-1:0]    token_bucket,
  input logic               refund_pulse,
  input logic [3:0]         rd_ptr,
  input logic [3:0]         conf_ptr,
  input logic [3:0]         wr_ptr,
  input logic               viol_kill_switch
);

  default clocking cb @(posedge core_clk); endclocking

  // Counts from rd_ptr (4-bit modulo subtract).
  logic [3:0] conf_n, wr_n;
  assign conf_n = conf_ptr - rd_ptr;
  assign wr_n   = wr_ptr   - rd_ptr;

  a_out_hold: assert property (disable iff (!rst_n || viol_kill_switch)
      (m_axis_tx_tvalid && !m_axis_tx_tready) |=>
        m_axis_tx_tvalid && $stable(m_axis_tx_tdata) && $stable(m_axis_tx_tuser))
    else $error("[SVA-FAIL] pre_trade_risk_gateway.a_out_hold: output changed before tready");

  a_q_order: assert property (disable iff (!rst_n)
      wr_n <= 4'd8 && conf_n <= wr_n)
    else $error("[SVA-FAIL] pre_trade_risk_gateway.a_q_order: pointers rd %0d conf %0d wr %0d out of order",
                rd_ptr, conf_ptr, wr_ptr);

  // The kill latch clears the output one edge after it sets, so the first
  // latched cycle may still show the old tvalid.
  a_no_out_kill: assert property (disable iff (!rst_n)
      (viol_kill_switch && $past(viol_kill_switch)) |-> !m_axis_tx_tvalid)
    else $error("[SVA-FAIL] pre_trade_risk_gateway.a_no_out_kill: output valid while kill is latched");

  a_bucket_max: assert property (disable iff (!rst_n)
      token_bucket <= TB_W'(RATE_TOKENS))
    else $error("[SVA-FAIL] pre_trade_risk_gateway.a_bucket_max: token_bucket %0d > RATE_TOKENS %0d",
                token_bucket, RATE_TOKENS);

  int unsigned c_order = 0, c_approved = 0, c_waiting = 0, c_refund = 0, c_bucket_empty = 0;
  // Registered copy instead of $past: xsim needs an explicit clock for $past
  // outside a property, and Verilator rejects that form.
  logic [TB_W-1:0] token_bucket_q;
  always @(posedge core_clk) token_bucket_q <= token_bucket;
  always @(posedge core_clk) if (rst_n) begin
    if (s_axis_order_tvalid) c_order++;
    if (m_axis_tx_tvalid)    c_approved++;
    if (m_axis_tx_tvalid && !m_axis_tx_tready) c_waiting++;   // cycles spent waiting for tready
    if (refund_pulse)        c_refund++;
    if (token_bucket == '0 && token_bucket_q != '0) c_bucket_empty++;
  end
  final begin
    $display("[SVA-COVER] %m c_order %0d", c_order);
    $display("[SVA-COVER] %m c_approved %0d", c_approved);
    $display("[SVA-COVER] %m c_waiting %0d", c_waiting);
    $display("[SVA-COVER] %m c_refund %0d", c_refund);
    $display("[SVA-COVER] %m c_bucket_empty %0d", c_bucket_empty);
  end

endmodule

bind pre_trade_risk_gateway pre_trade_risk_gateway_sva #(.RATE_TOKENS(RATE_TOKENS)) u_sva (.*);
