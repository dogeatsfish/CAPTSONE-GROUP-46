//==============================================================================
// portfolio_state
//
// Keeps the cash and the position of every asset, from the trades the TX generator takes.
//
// The module watches the trades on their way to the transmitter and never stops them. It assumes
// each trade fills in full at its price. Trades change the cash, the net position, the cost basis
// (total_position_value), the realized profit and the average entry price. The alpha engine
// reads all of it at once on m_portfolio_state.
//
// The logic relies on one rule.
//   Trades for one asset are at least 38 cycles apart, so the last write-back and divide have
//   landed. The TX generator takes at most one trade per frame, which keeps them farther apart.
//
// A trade goes through a 4 cycle pipeline while the multipliers work. The p_ arrays carry it,
// indexed by stage 1 to 4. p4_pos belongs to stage 4, and p5_ names the multiplier outputs that
// stage 5 (the write-back) uses.
// Opening or adding to a position starts a divider for that asset. It computes the average entry
// price, one quotient bit per cycle, off the write-back path. The total value is 64 bits and the
// price is 32 bits, so a 64 by 32 bit divide is exact.
//
// Clock is core_clk. The state changes 5 cycles after a trade is seen. The average entry price of
// an opened position follows 33 cycles later.
// A trade for a ticker that asset_of does not know is dropped.
// See TODO.md, "Configurable markets and strategy".
//==============================================================================

module portfolio_state
  import ct_pkg::*;
#(
  parameter logic [63:0] PORTFOLIO_INITIAL_CASH = INITIAL_CASH
)
(
  input  logic                    core_clk,
  input  logic                    rst_n,

  // Snooped AXI-Stream from the risk gateway
  input  logic [TRADE_W-1:0]      s_axis_tx_tdata,
  input  logic                    s_axis_tx_tuser,   // direction, DIR_BUY or DIR_SELL
  input  logic                    s_axis_tx_tvalid,

  // Portfolio state
  output portfolio_state_t        m_portfolio_state
);

  // Divider of one asset
  typedef enum logic [1:0] {
    IDLE,    // no divide running
    DIVIDE   // one quotient bit per cycle until div_bits_left is 0
  } div_state_e;

  // Divider size
  localparam int DIV_BITS = 32;  // quotient bits, one per cycle, the numerator's low half

  trade_t trade_in;  // s_axis_tx_tdata as a struct
  assign trade_in = trade_t'(s_axis_tx_tdata);

  logic is_buy;  // trade direction
  assign is_buy = s_axis_tx_tuser;

  function automatic logic [ASSET_IDX_W-1:0] asset_of(input logic [TICKER_W-1:0] ticker_bytes);
    case (ticker_bytes)
      // A hit case arm with a return shows as unhit, as the tool counts it after the return
      // verilator coverage_off
      "AAPL    ": return 3'd0;
      "MSFT    ": return 3'd1;
      "AMZN    ": return 3'd2;
      "GOOG    ": return 3'd3;
      "TSLA    ": return 3'd4;
      default:    return 3'd7;  // unknown ticker
      // verilator coverage_on
    endcase
  endfunction

  logic [ASSET_IDX_W-1:0] trade_asset;  // asset of the trade on the input
  assign trade_asset = asset_of(trade_in.ticker);

  logic valid_trade;  // a trade for a known asset
  assign valid_trade = s_axis_tx_tvalid && (32'(trade_asset) < NUM_ASSETS);

  // The position of every asset, and the cash.
  // Keep this order. With cash first, xsim crashes at time 0.
  asset_state_t [NUM_ASSETS-1:0] assets;
  logic signed [63:0]            cash;

  // The trade, carried down the pipeline with its valid bit
  logic                   p_valid    [1:4];
  logic                   p_is_buy   [1:4];
  logic [ASSET_IDX_W-1:0] p_asset    [1:4];
  logic [PRICE_W-1:0]     p_price    [1:4];
  logic [QTY_W-1:0]       p_quantity [1:4];

  logic signed [31:0] p4_pos;  // net position of the stage 4 trade's asset, read a cycle early

  // The multiplier outputs for the trade in stage 4
  logic signed [63:0] p5_trade_val;   // price times quantity
  logic signed [63:0] p5_cost_basis;  // average entry price times quantity
  logic signed [63:0] p5_pnl_val;     // price minus average entry price, times quantity

  logic signed [31:0] avg_entry_in;  // average entry price of the input trade's asset
  assign avg_entry_in = assets[trade_asset].avg_entry_price;

  pipelined_mult_32x32 u_mult_trade_val (
    .clk(core_clk),
    .a(signed'(trade_in.price)),
    .b(signed'(trade_in.quantity)),
    .p(p5_trade_val)
  );

  pipelined_mult_32x32 u_mult_cost_basis (
    .clk(core_clk),
    .a(signed'(avg_entry_in)),
    .b(signed'(trade_in.quantity)),
    .p(p5_cost_basis)
  );

  pipelined_mult_32x32 u_mult_pnl (
    .clk(core_clk),
    .a(signed'(trade_in.price) - signed'(avg_entry_in)),
    .b(signed'(trade_in.quantity)),
    .p(p5_pnl_val)
  );

  // Divider of each asset, computing the average entry price
  div_state_e [NUM_ASSETS-1:0] div_state;
  logic [63:0]                 div_numerator   [NUM_ASSETS];
  logic [31:0]                 div_denominator [NUM_ASSETS];
  logic [31:0]                 div_quotient    [NUM_ASSETS];
  logic [63:0]                 div_remainder   [NUM_ASSETS];
  logic [5:0]                  div_bits_left   [NUM_ASSETS];  // quotient bits still to compute

  // Control and the state. The datapath registers further down have no reset.
  always_ff @(posedge core_clk or negedge rst_n) begin
    if (!rst_n) begin
      cash <= PORTFOLIO_INITIAL_CASH;
      for (int idx = 1; idx <= 4; idx++) begin
        p_valid[idx] <= 1'b0;
      end
      for (int idx = 0; idx < NUM_ASSETS; idx++) begin
        assets[idx].net_position         <= '0;
        assets[idx].total_position_value <= '0;
        assets[idx].target_position      <= '0;
        assets[idx].realized_pnl         <= '0;
        assets[idx].avg_entry_price      <= '0;
        div_state[idx]                   <= IDLE;
      end
    end else begin
      // A divider that has run out of bits writes its result. The shift and subtract is below.
      for (int idx = 0; idx < NUM_ASSETS; idx++) begin
        if (div_state[idx] == DIVIDE && div_bits_left[idx] == 0) begin
          assets[idx].avg_entry_price <= div_quotient[idx];
          div_state[idx]              <= IDLE;
        end
      end

      // Valid bit of the pipeline. The trade fields are in the block without reset.
      p_valid[1] <= valid_trade;
      for (int idx = 2; idx <= 4; idx++) begin
        p_valid[idx] <= p_valid[idx-1];
      end

      // Stage 5, the write-back. It overrides the divider of its asset on the same edge.
      if (p_valid[4]) begin
        if (p_is_buy[4]) begin
          cash                            <= cash - p5_trade_val;
          assets[p_asset[4]].net_position <= p4_pos + signed'(p_quantity[4]);

          if (p4_pos < 0) begin
            // Closing a short
            if (p4_pos >= -signed'(p_quantity[4])) begin
              // Flipped to long or flat. closed_qty is zero extended, so a wrapped 2^31 is positive.
              automatic logic signed [31:0] closed_qty    = -p4_pos;
              automatic logic signed [31:0] remaining     = p4_pos + signed'(p_quantity[4]);
              automatic logic        [31:0] avg_entry     = assets[p_asset[4]].avg_entry_price;
              automatic logic        [63:0] closed_qty_64 = 64'($unsigned(closed_qty));
              automatic logic        [63:0] price_gain    = 64'(avg_entry) - 64'(p_price[4]);
              automatic logic signed [63:0] closed_profit = signed'(closed_qty_64 * price_gain);

              assets[p_asset[4]].realized_pnl         <= assets[p_asset[4]].realized_pnl + closed_profit;
              assets[p_asset[4]].total_position_value <= 64'(remaining) * signed'(p_price[4]);
              assets[p_asset[4]].avg_entry_price      <= remaining > 0 ? p_price[4] : '0;
              div_state[p_asset[4]]                   <= IDLE;
            end else begin
              // Still short
              assets[p_asset[4]].realized_pnl         <= assets[p_asset[4]].realized_pnl - p5_pnl_val;
              assets[p_asset[4]].total_position_value <= assets[p_asset[4]].total_position_value - p5_cost_basis;
            end
          end else begin
            // Opening or adding to a long. The divider operands load in the block without reset.
            assets[p_asset[4]].total_position_value <= assets[p_asset[4]].total_position_value + p5_trade_val;
            div_state[p_asset[4]]                   <= DIVIDE;
          end
        end else begin
          // Sell
          cash                            <= cash + p5_trade_val;
          assets[p_asset[4]].net_position <= p4_pos - signed'(p_quantity[4]);

          if (p4_pos > 0) begin
            // Closing a long
            if (p4_pos <= signed'(p_quantity[4])) begin
              // Flipped to short or flat. closed_qty is zero extended.
              automatic logic signed [31:0] closed_qty    = p4_pos;
              automatic logic signed [31:0] remaining     = signed'(p_quantity[4]) - p4_pos;
              automatic logic        [31:0] avg_entry     = assets[p_asset[4]].avg_entry_price;
              automatic logic        [63:0] closed_qty_64 = 64'($unsigned(closed_qty));
              automatic logic        [63:0] price_gain    = 64'(p_price[4]) - 64'(avg_entry);
              automatic logic signed [63:0] closed_profit = signed'(closed_qty_64 * price_gain);

              assets[p_asset[4]].realized_pnl         <= assets[p_asset[4]].realized_pnl + closed_profit;
              assets[p_asset[4]].total_position_value <= 64'(remaining) * signed'(p_price[4]);
              assets[p_asset[4]].avg_entry_price      <= remaining > 0 ? p_price[4] : '0;
              div_state[p_asset[4]]                   <= IDLE;
            end else begin
              // Still long
              assets[p_asset[4]].realized_pnl         <= assets[p_asset[4]].realized_pnl + p5_pnl_val;
              assets[p_asset[4]].total_position_value <= assets[p_asset[4]].total_position_value - p5_cost_basis;
            end
          end else begin
            // Opening or adding to a short. The divider operands load in the block without reset.
            assets[p_asset[4]].total_position_value <= assets[p_asset[4]].total_position_value + p5_trade_val;
            div_state[p_asset[4]]                   <= DIVIDE;
          end
        end
      end
    end
  end

  // Datapath registers with no reset. Each is read only after a write, when p_valid[4] is set
  // or in DIVIDE. In the reset block, synthesis would build them to hold during reset.
  always_ff @(posedge core_clk) begin
    // Divider step, shift and subtract, one quotient bit per cycle
    for (int idx = 0; idx < NUM_ASSETS; idx++) begin
      if (div_state[idx] == DIVIDE && div_bits_left[idx] != 0) begin
        automatic logic [63:0] next_remainder;
        next_remainder = (div_remainder[idx] << 1) | {63'd0, div_numerator[idx][div_bits_left[idx]-1]};

        if (next_remainder >= {32'd0, div_denominator[idx]}) begin
          div_remainder[idx]                      <= next_remainder - {32'd0, div_denominator[idx]};
          div_quotient[idx][div_bits_left[idx]-1] <= 1'b1;
        end else begin
          div_remainder[idx]                      <= next_remainder;
          div_quotient[idx][div_bits_left[idx]-1] <= 1'b0;
        end
        div_bits_left[idx] <= div_bits_left[idx] - 1;
      end
    end

    // Trade fields down the pipeline, qualified by p_valid
    p_price[1]    <= trade_in.price;
    p_quantity[1] <= trade_in.quantity;
    p_is_buy[1]   <= is_buy;
    p_asset[1]    <= trade_asset;
    for (int idx = 2; idx <= 4; idx++) begin
      p_price[idx]    <= p_price[idx-1];
      p_quantity[idx] <= p_quantity[idx-1];
      p_is_buy[idx]   <= p_is_buy[idx-1];
      p_asset[idx]    <= p_asset[idx-1];
    end

    // Net position read one stage early, so the asset mux ends in this register and
    // stage 5 only adds and compares. It needs trades for one asset at least 2 cycles apart.
    p4_pos <= assets[p_asset[3]].net_position;

    // Stage 5 loads the divider when a position opens or grows. It overrides that asset's
    // divider step above on the same edge. The reset block sets the divider state.
    // The upper half of the numerator preloads the remainder, so a total of 2^32 or more divides
    // exactly when the average price fits 32 bits.
    if (p_valid[4]) begin
      if (p_is_buy[4]) begin
        if (!(p4_pos < 0)) begin  // opening or adding to a long
          automatic logic [63:0] new_total = unsigned'(assets[p_asset[4]].total_position_value + p5_trade_val);

          div_numerator[p_asset[4]]   <= new_total;
          div_denominator[p_asset[4]] <= (p4_pos + signed'(p_quantity[4]));
          div_quotient[p_asset[4]]    <= '0;
          div_remainder[p_asset[4]]   <= {32'd0, new_total[63:32]};
          div_bits_left[p_asset[4]]   <= 6'(DIV_BITS);
        end
      end else begin
        if (!(p4_pos > 0)) begin  // opening or adding to a short
          automatic logic [63:0] new_total = unsigned'(assets[p_asset[4]].total_position_value + p5_trade_val);

          div_numerator[p_asset[4]]   <= new_total;
          div_denominator[p_asset[4]] <= (-p4_pos + signed'(p_quantity[4]));
          div_quotient[p_asset[4]]    <= '0;
          div_remainder[p_asset[4]]   <= {32'd0, new_total[63:32]};
          div_bits_left[p_asset[4]]   <= 6'(DIV_BITS);
        end
      end
    end
  end

  // Outputs
  assign m_portfolio_state.assets         = assets;
  assign m_portfolio_state.available_cash = cash;

endmodule

// pipelined_mult_32x32 is a signed 32 by 32 bit multiplier from four DSP multiplies, used above.
// The full 64 bit product appears 4 cycles after the operands.
module pipelined_mult_32x32 (
  input  logic               clk,
  input  logic signed [31:0] a,
  input  logic signed [31:0] b,
  output logic signed [63:0] p
);

  // Partial product shifts, bits
  localparam int PRODUCT_MID_SHIFT = 16;  // the two middle partial products
  localparam int PRODUCT_TOP_SHIFT = 32;  // the top partial product

  // Operand halves
  logic signed [17:0] a_lo_q;  // low half, zero extended to positive
  logic signed [17:0] b_lo_q;
  logic signed [17:0] a_hi_q;  // high half, sign extended
  logic signed [17:0] b_hi_q;

  always_ff @(posedge clk) begin
    a_lo_q <= signed'({2'b00, a[15:0]});
    b_lo_q <= signed'({2'b00, b[15:0]});
    a_hi_q <= 18'(signed'(a[31:16]));
    b_hi_q <= 18'(signed'(b[31:16]));
  end

  // Partial products, forced into DSP48E1 blocks
  (* use_dsp = "yes" *) logic signed [35:0] product_lo_lo_q;
  (* use_dsp = "yes" *) logic signed [35:0] product_hi_lo_q;
  (* use_dsp = "yes" *) logic signed [35:0] product_lo_hi_q;
  (* use_dsp = "yes" *) logic signed [35:0] product_hi_hi_q;

  always_ff @(posedge clk) begin
    product_lo_lo_q <= a_lo_q * b_lo_q;
    product_hi_lo_q <= a_hi_q * b_lo_q;
    product_lo_hi_q <= a_lo_q * b_hi_q;
    product_hi_hi_q <= a_hi_q * b_hi_q;
  end

  // Sum of the partial products, in two stages
  logic signed [63:0] partial_sum_q;            // the three products below the top
  logic signed [63:0] product_hi_hi_shifted_q;  // the top product, shifted into place
  logic signed [63:0] result_q;

  always_ff @(posedge clk) begin
    partial_sum_q           <= 64'(product_lo_lo_q) + (64'(product_hi_lo_q) <<< PRODUCT_MID_SHIFT) +
                               (64'(product_lo_hi_q) <<< PRODUCT_MID_SHIFT);
    product_hi_hi_shifted_q <= 64'(product_hi_hi_q) <<< PRODUCT_TOP_SHIFT;
    result_q                <= partial_sum_q + product_hi_hi_shifted_q;
  end

  assign p = result_q;

endmodule
