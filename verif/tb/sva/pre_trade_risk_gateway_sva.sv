//==============================================================================
// pre_trade_risk_gateway_sva
//
// Assertions for pre_trade_risk_gateway, bound to it.
//
//   a_out_hold     tvalid, tdata and tuser hold until m_axis_tx_tready
//   a_q_order      rd_ptr <= confirmed_ptr <= wr_ptr, and at most 8 entries
//   a_no_out_kill  no output once the kill switch has been latched for a cycle
//   a_bucket_max   token_bucket never exceeds RATE_TOKENS
//
// See cdc_fifo_sva.sv for the [SVA-FAIL] and [SVA-COVER] conventions.
//==============================================================================

module pre_trade_risk_gateway_sva
  import ct_pkg::*;
#(
  parameter int RATE_TOKENS = 16,
  parameter int BUCKET_W    = $clog2(RATE_TOKENS + 1)  // width of token_bucket
)(
  input logic                core_clk,
  input logic                rst_n,
  input logic [TRADE_W-1:0]  s_axis_order_tdata,
  input logic                s_axis_order_tuser,
  input logic                s_axis_order_tvalid,
  input logic [TRADE_W-1:0]  m_axis_tx_tdata,
  input logic                m_axis_tx_tuser,
  input logic                m_axis_tx_tvalid,
  input logic                m_axis_tx_tready,
  input logic [BUCKET_W-1:0] token_bucket,
  input logic                refund_pulse,
  input logic [3:0]          rd_ptr,
  input logic [3:0]          confirmed_ptr,
  input logic [3:0]          wr_ptr,
  input logic                kill_switch_violation
);

  default clocking cb @(posedge core_clk); endclocking

  // Entries from rd_ptr to confirmed_ptr and to wr_ptr, by modulo subtract
  logic [3:0] confirmed_count;  // entries that may leave
  logic [3:0] entry_count;      // all entries
  assign confirmed_count = confirmed_ptr - rd_ptr;
  assign entry_count     = wr_ptr        - rd_ptr;

  a_out_hold: assert property (disable iff (!rst_n || kill_switch_violation)
      (m_axis_tx_tvalid && !m_axis_tx_tready) |=>
        m_axis_tx_tvalid && $stable(m_axis_tx_tdata) && $stable(m_axis_tx_tuser))
    else $error("[SVA-FAIL] pre_trade_risk_gateway.a_out_hold: output changed before tready");

  a_q_order: assert property (disable iff (!rst_n)
      entry_count <= 4'd8 && confirmed_count <= entry_count)
    else $error("[SVA-FAIL] pre_trade_risk_gateway.a_q_order: pointers rd %0d conf %0d wr %0d out of order",
                rd_ptr, confirmed_ptr, wr_ptr);

  // The kill latch clears the output one edge after it sets.
  // So the first latched cycle may still show the old tvalid.
  a_no_out_kill: assert property (disable iff (!rst_n)
      (kill_switch_violation && $past(kill_switch_violation)) |-> !m_axis_tx_tvalid)
    else $error("[SVA-FAIL] pre_trade_risk_gateway.a_no_out_kill: output valid while kill is latched");

  a_bucket_max: assert property (disable iff (!rst_n)
      token_bucket <= BUCKET_W'(RATE_TOKENS))
    else $error("[SVA-FAIL] pre_trade_risk_gateway.a_bucket_max: token_bucket %0d > RATE_TOKENS %0d",
                token_bucket, RATE_TOKENS);

  // A registered copy instead of $past. xsim needs an explicit clock for $past
  // outside a property, and Verilator rejects that form.
  logic [BUCKET_W-1:0] token_bucket_q;
  always @(posedge core_clk) token_bucket_q <= token_bucket;

  // Cover counters
  int unsigned c_order        = 0;
  int unsigned c_approved     = 0;
  int unsigned c_waiting      = 0;  // cycles spent waiting for tready
  int unsigned c_refund       = 0;
  int unsigned c_bucket_empty = 0;

  always @(posedge core_clk) if (rst_n) begin
    if (s_axis_order_tvalid) begin
      c_order++;
    end
    if (m_axis_tx_tvalid) begin
      c_approved++;
    end
    if (m_axis_tx_tvalid && !m_axis_tx_tready) begin
      c_waiting++;
    end
    if (refund_pulse) begin
      c_refund++;
    end
    if (token_bucket == '0 && token_bucket_q != '0) begin
      c_bucket_empty++;
    end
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
