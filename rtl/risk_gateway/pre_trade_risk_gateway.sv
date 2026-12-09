//==============================================================================
// Pre-Trade Risk Gateway  (Section 3.1.5)
//
// Static boundary between the (user-replaceable) Alpha Engine and the network.
// Evaluates six risk conditions IN PARALLEL and suppresses any trade that fails
// one. Protects the system from flawed user logic.
//
// Pipeline: the four checks run in 4 stages. An order that passes at stage [3]
// is pushed into an 8-entry queue on the 5th edge. A registered output stage
// takes it from the queue one cycle later, so m_axis_tx_tvalid is high 6 cycles
// after s_axis_order_tvalid when no frame is open and the TX generator is ready.
// tvalid/tdata/tuser then hold until m_axis_tx_tready.
//
// Order queue
//   The parser forwards book updates before the frame's checksum is known, so an
//   order can be born from a frame that turns out bad. The queue holds such
//   orders back until the parser gives its verdict:
//     frame_open  an accepted RX frame is in flight: new orders are HELD
//     frame_good  1-cycle pulse: held orders (and one pushed this cycle) leave
//     frame_bad   1-cycle pulse: held orders (and one pushed this cycle) are
//                 dropped; a later order of the same frame is dropped too, until
//                 the next frame_open (last_bad)
//   An order pushed with no frame open and no bad verdict is confirmed at once.
//   Pointers (4 bit, one wrap bit): rd_ptr (next to send) <= conf_ptr (end of the
//   confirmed entries) <= wr_ptr (end of all entries).
//   A full queue drops the new order and pulses queue_drop. Every dropped order
//   refunds its rate-limit token. The refund count is registered and added to the
//   bucket one cycle later, so no pointer subtract sits in front of the bucket
//   adder. corrupt_drop_count (32 bit, internal, no port) counts the orders
//   dropped for a bad frame.
//   After the kill switch latches, the queue and the output register are cleared.
//
// Blacklist (viol_blacklist)
//   BLACKLIST_N (0..8, default 0 = check disabled) entries of BLACKLIST are
//   compared with the order's ticker. Entries are ASCII tickers packed like
//   trade_t.ticker ([127:64]), e.g. "TSLA    " (space padded to 8 bytes).
//   Entries at index >= BLACKLIST_N are ignored and synthesise to nothing. The
//   compare is two registered stages: per-entry equality, then OR of the
//   entries, followed by two delay stages so the flag lines up with the other
//   checks at [3]. The list is a parameter (fixed at bitstream generation); it
//   could later be driven from the PCIe register file instead.
//
// Kill switch: hw_kill_switch is latched. Once seen, viol_kill_switch stays set
// until rst_n is asserted; releasing the input does not re-enable trading.
//
// Dropped orders refund their rate-limit token (refund_pulse) for every
// violation except the rate limit itself, plus the queue drops above.
//
// Token bucket: every width follows
// RATE_TOKENS. RATE_TOKENS must be at least 1 (checked at elaboration).
//
// Timing: the per-order flags max_qty and blacklist are OR-ed one stage early
// into viol_order3 (aligned at [3]), so refund_pulse, the token-bucket add and
// the egress violation OR keep a small input count.
//
// Future Optimizations will have streamed, serial data from Alpha Engine
//==============================================================================

module pre_trade_risk_gateway
  import ct_pkg::*;
#(
  parameter int MAX_QTY        = 32'd10_000,      // max shares per order
  parameter int MAX_ORDER_VAL  = 32'd1_000_000,   // max price*qty
  parameter int RATE_TOKENS    = 16,               // token bucket depth
  parameter int RATE_PERIOD    = ct_pkg::CORE_CLK_HZ / 1000,  // 1 ms
  parameter int BLACKLIST_N    = 0,               // active BLACKLIST entries (0..8)
  parameter logic [63:0] BLACKLIST [8] = '{default: 64'h0}  // ASCII tickers,
                                                  // packed like trade_t.ticker
)
(
  input  logic                 core_clk,
  input  logic                 rst_n,

  // --- AXI4-Stream slave from Alpha Engine ----------------------------------
  input  logic [TRADE_W-1:0]   s_axis_order_tdata,   // trade_t, 144 bits
  input  logic                 s_axis_order_tuser,   // 1 = Buy, 0 = Sell
  input  logic                 s_axis_order_tvalid,

  // --- Kill inputs ----------------------------------------------------------
  input  logic                 hw_kill_switch,   // physical IO / SW register

  // --- Frame verdict from the parser ----------------------------------------
  input  logic                 frame_open,       // an accepted RX frame is in flight
  input  logic                 frame_good,       // 1-cycle pulse: that frame was clean
  input  logic                 frame_bad,        // 1-cycle pulse: that frame was corrupt

  // --- AXI4-Stream master to Outbound TX Generator --------------------------
  output logic [TRADE_W-1:0]   m_axis_tx_tdata,  // trade_t, forwarded unchanged
  output logic                 m_axis_tx_tuser,
  output logic                 m_axis_tx_tvalid, // holds until tready
  input  logic                 m_axis_tx_tready, // TX generator can take an order

  output logic                 queue_drop        // 1-cycle pulse: approved order
                                                 // lost to a full queue
);

  initial begin
    if (RATE_TOKENS < 1) $fatal(1, "pre_trade_risk_gateway: RATE_TOKENS must be >= 1");
  end

  //--------------------------------------------------------------------------
  // Input unpacking
  //--------------------------------------------------------------------------
  trade_t trade_in;
  assign trade_in = trade_t'(s_axis_order_tdata);

  //--------------------------------------------------------------------------
  // Six parallel risk checks.
  // Convention: each flag is asserted HIGH ON VIOLATION.
  //--------------------------------------------------------------------------
  logic [3:0] viol_max_qty;     // registered at [0], delayed to [3]: quantity > MAX_QTY
  logic viol_max_value;         // DSP multiply pipeline, valid at [3]: price * quantity > MAX_ORDER_VAL
  logic [3:1] viol_blacklist;   // 2 stages (compare, OR) + 2 delay: ticker is restricted
  logic [3:0] viol_rate_limit;  // registered at [0], delayed to [3]: token bucket empty
  logic viol_kill_switch;       // registered, latched until reset: hw_kill_switch seen

  logic [3:0] tvalid;            // data-pipeline valid shift reg, declared here
                                  // (ahead of Data_Pipeline below) since the
                                  // rate limiter's refund_pulse reads tvalid[3]

  logic [31:0] corrupt_drop_count;   // orders dropped for a bad frame
  logic        viol_order3;          // [3] stage: viol_max_qty | viol_blacklist
                                     // (see Timing above)

  // Blacklist: parameter-driven ticker compare (see the header).
  // Stage 0: per-entry ticker equality (registered). Entries >= BLACKLIST_N are
  // tied to 0 at elaboration, so the default (BLACKLIST_N = 0) builds no logic.
  // BLACKLIST_N is clamped to the 8 available entries.
  localparam int BL_N = (BLACKLIST_N < 0) ? 0 : ((BLACKLIST_N > 8) ? 8 : BLACKLIST_N);
  logic [7:0] bl_eq;

  genvar gi;
  generate
    for (gi = 0; gi < 8; gi++) begin : g_bl
      if (gi < BL_N) begin : g_active
        logic eq_q;
        always_ff @(posedge core_clk) begin
          if (~rst_n) eq_q <= 1'b0;
          else        eq_q <= (trade_in.ticker == BLACKLIST[gi]);
        end
        assign bl_eq[gi] = eq_q;
      end else begin : g_unused
        assign bl_eq[gi] = 1'b0;
      end
    end
  endgenerate

  // Stage 1: OR of the entries. Stages 2 and 3: delay to line up with [3].
  always_ff @(posedge core_clk) begin: Blacklist_Check
    if (~rst_n) begin
      viol_blacklist <= '0;
    end else begin
      viol_blacklist[1] <= |bl_eq;
      viol_blacklist[2] <= viol_blacklist[1];
      viol_blacklist[3] <= viol_blacklist[2];
    end
  end

  // Per-order flags OR-ed from the [2] stage into one [3]-aligned register, used
  // by refund_pulse and the egress OR (see Timing in the header).
  always_ff @(posedge core_clk) begin: Order_Flags_Or
    if (~rst_n) viol_order3 <= 1'b0;
    else        viol_order3 <= viol_max_qty[2] | viol_blacklist[2];
  end

  // Max Quantity Check

  always_ff @(posedge core_clk) begin: Max_Quantity
    if (~rst_n) begin
      viol_max_qty <= '0; 
    end else begin
      // Cycle 0 
      viol_max_qty[0] <= (s_axis_order_tvalid) ? trade_in.quantity > MAX_QTY : 0;
      // Cycle 1
      viol_max_qty[1] <= viol_max_qty[0];
      // Cycle 2
      viol_max_qty[2] <= viol_max_qty[1]; 
      // Cycle 3
      viol_max_qty[3] <= viol_max_qty[2]; 
    end
  end

  // Rate Limiter Check
  // No pipeline since it is not related to any one packet
  logic [$clog2(RATE_PERIOD)-1:0] cycle_cnt; 
  logic refill_pulse; 
  localparam int TB_W = $clog2(RATE_TOKENS + 1);    // bucket holds 0..RATE_TOKENS
  localparam int NB_W = $clog2(RATE_TOKENS + 12) + 1; // signed, -1 .. RATE_TOKENS+11
  logic [TB_W-1:0] token_bucket;
  logic refund_pulse;
  logic non_rate_limit_violation;
  logic [3:0] refund_q;           // queue refunds, registered (see Order_Queue)

  // Refund a token on egress if trade is rejected
  assign non_rate_limit_violation = viol_order3 | viol_max_value | viol_kill_switch;
  assign refund_pulse = tvalid[3] & non_rate_limit_violation & ~viol_rate_limit[3];

  // Handle refill and refund collision. The rate check sees the fast adds only;
  // the queue refunds (up to 9) reach the bucket one cycle after the drop.
  logic [1:0] tokens_fast;
  logic [3:0] tokens_to_add;      // refill 1 + check refund 1 + queue refunds 9
  logic       tokens_to_sub;

  assign tokens_fast   = 2'(refill_pulse) + 2'(refund_pulse);
  assign tokens_to_add = 4'(tokens_fast) + refund_q;
  assign tokens_to_sub = s_axis_order_tvalid;

  always_ff @(posedge core_clk) begin: Rate_Limiter_Counter
    if (~rst_n) begin
      refill_pulse <= 0; 
      cycle_cnt <= '0; 
    end else begin
      if (cycle_cnt < RATE_PERIOD - 1) begin
        cycle_cnt <= cycle_cnt + 1; 
        refill_pulse <= 0; 
      end else begin
        cycle_cnt <= 0;
        refill_pulse <= 1;  
      end
    end
  end

    always_ff @(posedge core_clk) begin: Token_Bucket
      if (~rst_n) begin
          token_bucket <= RATE_TOKENS;
      end else begin
          // TIMING (ROUND 11): a 32-bit `integer` here built a long carry chain.
          // Keep next_bucket only as wide as the real range (-1 .. RATE_TOKENS+11).
          automatic logic signed [NB_W-1:0] next_bucket =
                $signed(NB_W'(token_bucket))
              + $signed(NB_W'(tokens_to_add))
              - $signed(NB_W'(tokens_to_sub));

          if (next_bucket > $signed(NB_W'(RATE_TOKENS))) begin
              token_bucket <= TB_W'(RATE_TOKENS);
          end else if (next_bucket < 0) begin
              token_bucket <= '0;
          end else begin
              token_bucket <= TB_W'(next_bucket);
          end
       end
    end

    always_ff @(posedge core_clk) begin: Rate_Limiter_Pipeline
      if (~rst_n) begin
        viol_rate_limit <= '0;
      end else begin
        // Empty and nothing arriving this cycle (no add, so no wrap-around).
        viol_rate_limit[0] <= s_axis_order_tvalid & (token_bucket == '0) & (tokens_fast == '0);
        viol_rate_limit[1] <= viol_rate_limit[0]; 
        viol_rate_limit[2] <= viol_rate_limit[1]; 
        viol_rate_limit[3] <= viol_rate_limit[2]; 
      end
    end

  // Max Value Check 

  // Number of bits MAX_ORDER_VAL occupies, i.e. the smallest MOV_BITS with
  // 2**MOV_BITS > MAX_ORDER_VAL (20 for the 1e6 default). Used to split the
  // max-value compare -- see the note in Max_Value below. Guarded so a zero cap
  // (reject everything) cannot produce a null slice.
  localparam int MOV_BITS = (MAX_ORDER_VAL <= 0) ? 1 : $clog2(MAX_ORDER_VAL + 1);

  logic [31:0] price_s1;
  logic [31:0] quantity_s1;
  logic [63:0] product_m;
  logic [63:0] product [1:3];

  always_ff @(posedge core_clk) begin: Max_Value_Pipeline
    price_s1    <= trade_in.price;
    quantity_s1 <= trade_in.quantity;
      
    product_m  <= price_s1 * quantity_s1;
    product[1] <= product_m;
    product[2] <= product[1];
    product[3] <= product[2];
  end

  always_ff @(posedge core_clk) begin: Max_Value
    if (~rst_n) begin
      viol_max_value <= 1'b0;
    end else begin
      viol_max_value <= (|product[1][63:MOV_BITS])
                       || (product[1][MOV_BITS-1:0] > MOV_BITS'(MAX_ORDER_VAL));
    end
  end

  // Hardware Kill Switch check
  // No pipeline since it is not related to any one packet
  // Stop entire pipeline if asserted
  always_ff @(posedge core_clk) begin: HW_Kill_Switch
    if (~rst_n) begin
      viol_kill_switch <= 0; 
    end else begin
      // Stays asserted until reset
      viol_kill_switch <= hw_kill_switch || viol_kill_switch; 
    end
  end

  trade_t trade [0:3];
  logic   [3:0] tuser;

  always_ff @(posedge core_clk) begin: Data_Pipeline
    if (~rst_n) begin
      trade[0]  <= '0;
      trade[1]  <= '0;
      trade[2]  <= '0;
      trade[3]  <= '0;
      tuser  <= '0;
      tvalid <= '0;
    end else begin
      tuser   <= {tuser[2:0], s_axis_order_tuser};
      tvalid  <= {tvalid[2:0], s_axis_order_tvalid};  
      trade[0] <= trade_in;
      trade[1] <= trade[0];
      trade[2] <= trade[1]; 
      trade[3] <= trade[2]; 
    end
  end

// -------------------------------------------------------------------------------------
// Egress Generation 
// -------------------------------------------------------------------------------------

// All checks: viol_order3 carries max_qty and blacklist.
logic violation;

assign violation = viol_order3 | viol_max_value | viol_rate_limit[3] | viol_kill_switch;

// Order queue: 8 entries of plain flip-flops.
//   rd_ptr <= conf_ptr <= wr_ptr (see the header). Entries from rd_ptr to
//   conf_ptr may leave; entries from conf_ptr to wr_ptr wait for the verdict.
trade_t q_trade [8];
logic   q_user  [8];
logic [3:0] rd_ptr, conf_ptr, wr_ptr;
logic       last_bad;        // the last verdict was frame_bad (until the next frame_open)
logic [3:0] bad_q;           // registered: orders dropped for a bad frame

logic push;          // an approved order is at stage [3]
logic q_full;        // 8 entries between rd_ptr and wr_ptr
logic push_ok;       // push and room in the queue
logic push_late;     // late order of a bad frame: dropped
logic push_keep;     // stored in the queue
logic push_conf;     // stored and confirmed at once (no frame open, nothing held)
logic [3:0] flush_n; // entries a frame_bad would drop
logic [3:0] wr_inc;
logic [3:0] bad_next;

assign push      = tvalid[3] & ~violation;
assign q_full    = (wr_ptr[2:0] == rd_ptr[2:0]) & (wr_ptr[3] != rd_ptr[3]);
assign push_ok   = push & ~q_full;
assign push_late = push_ok & ~frame_open & last_bad;
assign push_keep = push_ok & ~push_late & ~frame_bad;
// If entries are still held for a pending verdict, a new order waits with them.
assign push_conf = push_keep & ~frame_open & (conf_ptr == wr_ptr);
assign flush_n   = wr_ptr - conf_ptr;
assign wr_inc    = wr_ptr + 4'(push_keep);
assign bad_next  = (frame_bad ? flush_n : 4'd0) + 4'(push_late | (push_ok & frame_bad));

always_ff @(posedge core_clk) begin: Order_Queue
  if (~rst_n || viol_kill_switch) begin
    rd_ptr   <= '0;
    conf_ptr <= '0;
    wr_ptr   <= '0;
    bad_q    <= '0;
    refund_q <= '0;
    queue_drop <= 1'b0;
    // last_bad is only cleared by reset; after a kill nothing is pushed anyway
    if (~rst_n) last_bad <= 1'b0;
  end else begin
    if (push_keep) begin
      q_trade[wr_ptr[2:0]] <= trade[3];
      q_user [wr_ptr[2:0]] <= tuser[3];
    end

    wr_ptr <= frame_bad ? conf_ptr : wr_inc;
    if (frame_good || push_conf) conf_ptr <= wr_inc;

    if (frame_bad)       last_bad <= 1'b1;
    else if (frame_good) last_bad <= 1'b0;
    else if (frame_open) last_bad <= 1'b0;

    // Drops: bad-frame drops and full-queue drops both refund a token.
    queue_drop <= push & q_full;
    bad_q      <= bad_next;
    refund_q   <= bad_next + 4'(push & q_full);

    // Output side: take the next confirmed entry when the register is free.
    if (rd_ptr != conf_ptr && (~m_axis_tx_tvalid || m_axis_tx_tready))
      rd_ptr <= rd_ptr + 4'd1;
  end
end

always_ff @(posedge core_clk) begin: Corrupt_Drop_Counter
  if (~rst_n) begin
    corrupt_drop_count <= '0;
  end else begin
    corrupt_drop_count <= corrupt_drop_count + 32'(bad_q);
  end
end

// Output register: holds until tready.
always_ff @(posedge core_clk) begin: Output_Stage
  if (~rst_n || viol_kill_switch) begin
    m_axis_tx_tvalid <= 1'b0;
    m_axis_tx_tdata  <= '0;
    m_axis_tx_tuser  <= 1'b0;
  end else if (~m_axis_tx_tvalid || m_axis_tx_tready) begin
    if (rd_ptr != conf_ptr) begin
      m_axis_tx_tvalid <= 1'b1;
      m_axis_tx_tdata  <= q_trade[rd_ptr[2:0]];
      m_axis_tx_tuser  <= q_user [rd_ptr[2:0]];
    end else begin
      m_axis_tx_tvalid <= 1'b0;
    end
  end
end

endmodule
