//==============================================================================
// pre_trade_risk_gateway
//
// Stops an order that breaks a risk limit, between the alpha engine and the TX generator.
//
// The checks (max quantity, max order value, blacklist, rate limit, kill switch) run in
// parallel and report at stage [3], three edges after the input register [0]. A passing
// order goes into an order queue and out on m_axis_tx_*.
//
// Order queue. The parser forwards updates before the frame checksum is known, so the queue
// holds orders while a frame is open. frame_good frees them, frame_bad drops them and later
// ones of that frame. rd_ptr <= confirmed_ptr <= wr_ptr always. A full queue pulses queue_drop.
//
// Rate limit. A token bucket gives one token per RATE_PERIOD and each order takes one. A
// dropped order gives its token back, unless the rate limit dropped it or the kill switch
// cleared it from the queue. A check refund reaches the bucket at once. Queue refunds are
// registered and arrive a cycle later, so no pointer subtract sits before the bucket adder.
//
// Blacklist. BLACKLIST_N entries (ASCII, space padded to 8 bytes like trade_t.ticker) are
// fixed at bitstream generation. hw_kill_switch latches until rst_n. It clears the queue and
// the output register.
//
// Clock is core_clk. With the queue empty, no frame open and the TX generator ready, an
// approved order is on m_axis_tx_* 6 cycles after s_axis_order_tvalid.
// See TODO.md, "PCIe register file and OUCH ingress".
//==============================================================================

module pre_trade_risk_gateway
  import ct_pkg::*;
#(
  parameter int          MAX_QTY       = 32'd10_000,                  // max shares per order
  parameter int          MAX_ORDER_VAL = 32'd1_000_000,               // max price * qty
  parameter int          RATE_TOKENS   = 16,                          // token bucket depth
  parameter int          RATE_PERIOD   = ct_pkg::CORE_CLK_HZ / 1000,  // cycles per refill, 1 ms
  parameter int          BLACKLIST_N   = 0,                           // entries in use, 0 to 8
  parameter logic [63:0] BLACKLIST [8] = '{default: 64'h0}            // ASCII tickers
)
(
  input  logic                 core_clk,
  input  logic                 rst_n,

  // Orders from the alpha engine
  input  logic [TRADE_W-1:0]   s_axis_order_tdata,   // trade_t
  input  logic                 s_axis_order_tuser,   // 1 = buy, 0 = sell
  input  logic                 s_axis_order_tvalid,

  // Kill switch
  input  logic                 hw_kill_switch,       // physical IO or software register

  // Frame verdict from the parser
  input  logic                 frame_open,           // an accepted RX frame is in flight
  input  logic                 frame_good,           // pulse, that frame was clean
  input  logic                 frame_bad,            // pulse, that frame was corrupt

  // Approved orders to the TX generator
  output logic [TRADE_W-1:0]   m_axis_tx_tdata,      // trade_t, forwarded unchanged
  output logic                 m_axis_tx_tuser,
  output logic                 m_axis_tx_tvalid,     // holds until tready
  input  logic                 m_axis_tx_tready,     // TX generator can take an order

  // Status
  output logic                 queue_drop            // pulse, an approved order met a full queue
);

  initial begin
    if (RATE_TOKENS < 1) begin
      $fatal(1, "pre_trade_risk_gateway: RATE_TOKENS must be >= 1");
    end
  end

  localparam int BUCKET_W      = $clog2(RATE_TOKENS + 1);       // the bucket holds 0 to RATE_TOKENS
  localparam int NEXT_BUCKET_W = $clog2(RATE_TOKENS + 12) + 1;  // signed, 0 to RATE_TOKENS + 11

  // The guard keeps a cap of 0 from giving a zero-width slice
  localparam int MAX_ORDER_VAL_W = (MAX_ORDER_VAL <= 0) ? 1 : $clog2(MAX_ORDER_VAL + 1);

  // BLACKLIST_N clamped to the entries that exist
  localparam int BLACKLIST_COUNT = (BLACKLIST_N < 0) ? 0 : ((BLACKLIST_N > 8) ? 8 : BLACKLIST_N);

  trade_t trade_in;  // s_axis_order_tdata as a struct
  assign trade_in = trade_t'(s_axis_order_tdata);

  // Violation flags, each high when its check fails
  logic [3:0] max_qty_violation;      // quantity > MAX_QTY, set at [0]
  logic       max_value_violation;    // price * quantity > MAX_ORDER_VAL, valid at [3]
  logic [3:1] blacklist_violation;    // ticker is restricted, set at [1]
  logic [3:0] rate_limit_violation;   // token bucket empty, set at [0]
  logic       kill_switch_violation;  // hw_kill_switch was seen, latched until reset
  logic       early_violation;        // max_qty or blacklist violation, OR-ed a stage early

  // The order travels beside the checks so it reaches the queue at [3]
  trade_t       trade [0:3];
  logic   [3:0] tuser;
  logic   [3:0] tvalid;

  always_ff @(posedge core_clk) begin: Data_Pipeline
    if (~rst_n) begin
      trade[0] <= '0;
      trade[1] <= '0;
      trade[2] <= '0;
      trade[3] <= '0;
      tuser    <= '0;
      tvalid   <= '0;
    end else begin
      tuser    <= {tuser[2:0], s_axis_order_tuser};
      tvalid   <= {tvalid[2:0], s_axis_order_tvalid};
      trade[0] <= trade_in;
      trade[1] <= trade[0];
      trade[2] <= trade[1];
      trade[3] <= trade[2];
    end
  end

  // Max quantity check
  always_ff @(posedge core_clk) begin: Max_Quantity
    if (~rst_n) begin
      max_qty_violation <= '0;
    end else begin
      max_qty_violation[0] <= (s_axis_order_tvalid) ? trade_in.quantity > MAX_QTY : 0;
      max_qty_violation[1] <= max_qty_violation[0];
      max_qty_violation[2] <= max_qty_violation[1];
      max_qty_violation[3] <= max_qty_violation[2];
    end
  end

  // Blacklist check, stage 0. Compare the ticker with each entry in use.
  // An entry past BLACKLIST_COUNT is tied to 0, so no logic is built for it.
  logic [7:0] blacklist_match;  // one bit per entry

  genvar entry;
  generate
    for (entry = 0; entry < 8; entry++) begin : g_blacklist
      if (entry < BLACKLIST_COUNT) begin : g_active
        logic match_q;
        always_ff @(posedge core_clk) begin
          if (~rst_n) begin
            match_q <= 1'b0;
          end else begin
            match_q <= (trade_in.ticker == BLACKLIST[entry]);
          end
        end
        assign blacklist_match[entry] = match_q;
      end else begin : g_unused
        assign blacklist_match[entry] = 1'b0;
      end
    end
  endgenerate

  // Blacklist check, stage 1 ORs the entries and stages 2 and 3 delay it to line up with [3]
  always_ff @(posedge core_clk) begin: Blacklist_Check
    if (~rst_n) begin
      blacklist_violation <= '0;
    end else begin
      blacklist_violation[1] <= |blacklist_match;
      blacklist_violation[2] <= blacklist_violation[1];
      blacklist_violation[3] <= blacklist_violation[2];
    end
  end

  // Max quantity and blacklist OR-ed a stage early, so refund_pulse and violation have fewer inputs
  always_ff @(posedge core_clk) begin: Order_Flags_Or
    if (~rst_n) begin
      early_violation <= 1'b0;
    end else begin
      early_violation <= max_qty_violation[2] | blacklist_violation[2];
    end
  end

  // Max value check. The multiplier is a DSP pipeline. Any product bit at or above
  // MAX_ORDER_VAL_W exceeds MAX_ORDER_VAL, so the slow compare covers only the bits below.
  logic [31:0] price_q;     // price registered for the DSP
  logic [31:0] quantity_q;  // quantity registered for the DSP
  logic [63:0] product_m;   // DSP product
  logic [63:0] product_q;   // product registered again for the compare

  always_ff @(posedge core_clk) begin: Max_Value_Pipeline
    price_q    <= trade_in.price;
    quantity_q <= trade_in.quantity;
    product_m  <= price_q * quantity_q;
    product_q  <= product_m;
  end

  always_ff @(posedge core_clk) begin: Max_Value
    if (~rst_n) begin
      max_value_violation <= 1'b0;
    end else begin
      max_value_violation <= (|product_q[63:MAX_ORDER_VAL_W])
                          || (product_q[MAX_ORDER_VAL_W-1:0] > MAX_ORDER_VAL_W'(MAX_ORDER_VAL));
    end
  end

  // Rate limit check. The token bucket is shared by all orders, so only the flag is pipelined.
  logic [$clog2(RATE_PERIOD)-1:0] cycle_count;   // cycles into the refill period
  logic                           refill_pulse;
  logic [BUCKET_W-1:0]            token_bucket;
  logic                           refund_pulse;  // refund for an order dropped by another check
  logic                           non_rate_limit_violation;
  logic [3:0]                     refund_q;      // queue refunds, see Order_Queue

  assign non_rate_limit_violation = early_violation | max_value_violation | kill_switch_violation;
  assign refund_pulse             = tvalid[3] & non_rate_limit_violation & ~rate_limit_violation[3];

  // Refill and refund can arrive together. The rate check sees only the fast adds.
  // The queue refunds, up to a full flush and the pushed order, reach the bucket a cycle later.
  logic [1:0] tokens_fast;
  logic [3:0] tokens_to_add;  // refill, check refund and queue refunds
  logic       tokens_to_sub;
  logic       bucket_empty;  // empty and no fast add, so an order is rejected for rate

  assign tokens_fast   = 2'(refill_pulse) + 2'(refund_pulse);
  assign tokens_to_add = 4'(tokens_fast) + refund_q;
  assign bucket_empty  = (token_bucket == '0) & (tokens_fast == '0);
  assign tokens_to_sub = s_axis_order_tvalid & ~bucket_empty;  // a rate-rejected order takes no token

  always_ff @(posedge core_clk) begin: Rate_Limiter_Counter
    if (~rst_n) begin
      refill_pulse <= 0;
      cycle_count  <= '0;
    end else begin
      if (32'(cycle_count) < RATE_PERIOD - 1) begin
        cycle_count  <= cycle_count + 1;
        refill_pulse <= 0;
      end else begin
        cycle_count  <= 0;
        refill_pulse <= 1;
      end
    end
  end

  always_ff @(posedge core_clk) begin: Token_Bucket
    if (~rst_n) begin
      token_bucket <= BUCKET_W'(RATE_TOKENS);
    end else begin
      // next_bucket is only as wide as its range, so the adder's carry chain stays short.
      // It is never negative, as an order takes a token only when one is there.
      automatic logic signed [NEXT_BUCKET_W-1:0] next_bucket =
            $signed(NEXT_BUCKET_W'(token_bucket))
          + $signed(NEXT_BUCKET_W'(tokens_to_add))
          - $signed(NEXT_BUCKET_W'(tokens_to_sub));

      if (next_bucket > $signed(NEXT_BUCKET_W'(RATE_TOKENS))) begin
        token_bucket <= BUCKET_W'(RATE_TOKENS);
      end else begin
        token_bucket <= BUCKET_W'(next_bucket);
      end
    end
  end

  always_ff @(posedge core_clk) begin: Rate_Limiter_Pipeline
    if (~rst_n) begin
      rate_limit_violation <= '0;
    end else begin
      // Empty, and no refill or refund_pulse this cycle
      rate_limit_violation[0] <= s_axis_order_tvalid & bucket_empty;
      rate_limit_violation[1] <= rate_limit_violation[0];
      rate_limit_violation[2] <= rate_limit_violation[1];
      rate_limit_violation[3] <= rate_limit_violation[2];
    end
  end

  // Kill switch check. It has no pipeline and stops every order while it is set.
  always_ff @(posedge core_clk) begin: HW_Kill_Switch
    if (~rst_n) begin
      kill_switch_violation <= 0;
    end else begin
      kill_switch_violation <= hw_kill_switch || kill_switch_violation;  // stays set until reset
    end
  end

  // Any failed check. early_violation carries max quantity and blacklist.
  logic violation;
  assign violation = early_violation | max_value_violation | rate_limit_violation[3]
                   | kill_switch_violation;

  // Order queue, plain flip-flops. Entries from rd_ptr to confirmed_ptr may leave.
  // Entries from confirmed_ptr to wr_ptr wait for the frame verdict.
  trade_t      queue_trade [8];
  logic        queue_user  [8];
  logic [3:0]  rd_ptr;              // next entry to send
  logic [3:0]  confirmed_ptr;       // end of the confirmed entries
  logic [3:0]  wr_ptr;              // end of all entries
  logic        last_bad;            // last verdict was frame_bad, until the next frame_open
  logic [3:0]  bad_q;               // orders dropped for a bad frame, registered
  logic [31:0] corrupt_drop_count;  // total orders dropped for a bad frame, no port

  logic       push;            // an approved order is at stage [3]
  logic       queue_full;      // 8 entries between rd_ptr and wr_ptr
  logic       push_ok;         // push with room in the queue
  logic       push_late;       // late order of a bad frame, dropped
  logic       push_keep;       // stored in the queue
  logic       push_confirmed;  // stored and confirmed at once
  logic [3:0] flush_count;     // entries a frame_bad would drop
  logic [3:0] wr_inc;          // wr_ptr after a push
  logic [3:0] bad_next;        // orders dropped for a bad frame this cycle

  assign push           = tvalid[3] & ~violation;
  assign queue_full     = (wr_ptr[2:0] == rd_ptr[2:0]) & (wr_ptr[3] != rd_ptr[3]);
  assign push_ok        = push & ~queue_full;
  assign push_late      = push_ok & ~frame_open & last_bad;
  assign push_keep      = push_ok & ~push_late & ~frame_bad;
  // Nothing waits for a verdict
  assign push_confirmed = push_keep & ~frame_open & (confirmed_ptr == wr_ptr);
  assign flush_count    = wr_ptr - confirmed_ptr;
  assign wr_inc         = wr_ptr + 4'(push_keep);
  assign bad_next       = (frame_bad ? flush_count : 4'd0) + 4'({push_late | (push_ok & frame_bad)});

  always_ff @(posedge core_clk) begin: Order_Queue
    if (~rst_n || kill_switch_violation) begin
      rd_ptr        <= '0;
      confirmed_ptr <= '0;
      wr_ptr        <= '0;
      bad_q         <= '0;
      refund_q      <= '0;
      queue_drop    <= 1'b0;

      // Only reset clears last_bad, because nothing is pushed after a kill
      if (~rst_n) begin
        last_bad <= 1'b0;
      end
    end else begin
      if (push_keep) begin
        queue_trade[wr_ptr[2:0]] <= trade[3];
        queue_user [wr_ptr[2:0]] <= tuser[3];
      end

      wr_ptr <= frame_bad ? confirmed_ptr : wr_inc;
      if (frame_good || push_confirmed) begin
        confirmed_ptr <= wr_inc;
      end

      if (frame_bad) begin
        last_bad <= 1'b1;
      end else if (frame_good) begin
        last_bad <= 1'b0;
      end else if (frame_open) begin
        last_bad <= 1'b0;
      end

      // Both bad-frame drops and full-queue drops refund a token
      queue_drop <= push & queue_full;
      bad_q      <= bad_next;
      refund_q   <= bad_next + 4'(push & queue_full);

      // Take the next confirmed entry when the output register is free
      if (rd_ptr != confirmed_ptr && (~m_axis_tx_tvalid || m_axis_tx_tready)) begin
        rd_ptr <= rd_ptr + 4'd1;
      end
    end
  end

  always_ff @(posedge core_clk) begin: Corrupt_Drop_Counter
    if (~rst_n) begin
      corrupt_drop_count <= '0;
    end else begin
      corrupt_drop_count <= corrupt_drop_count + 32'(bad_q);
    end
  end

  // Output register, holds until tready
  always_ff @(posedge core_clk) begin: Output_Stage
    if (~rst_n || kill_switch_violation) begin
      m_axis_tx_tvalid <= 1'b0;
      m_axis_tx_tdata  <= '0;
      m_axis_tx_tuser  <= 1'b0;
    end else if (~m_axis_tx_tvalid || m_axis_tx_tready) begin
      if (rd_ptr != confirmed_ptr) begin
        m_axis_tx_tvalid <= 1'b1;
        m_axis_tx_tdata  <= queue_trade[rd_ptr[2:0]];
        m_axis_tx_tuser  <= queue_user [rd_ptr[2:0]];
      end else begin
        m_axis_tx_tvalid <= 1'b0;
      end
    end
  end

endmodule
