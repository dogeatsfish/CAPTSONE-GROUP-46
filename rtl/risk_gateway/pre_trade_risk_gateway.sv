//==============================================================================
// Pre-Trade Risk Gateway  (Section 3.1.5)
//
// Static boundary between the (user-replaceable) Alpha Engine and the network.
// Evaluates six risk conditions IN PARALLEL and suppresses any trade that fails
// one. Protects the system from flawed user logic.
//
// 5-cycle latency: m_axis_tx_tvalid is high 5 cycles after the cycle in which
// s_axis_order_tvalid was presented (4-deep tvalid/data shift register plus the
// output register). The fast checks are delayed to align with the slower
// max-value (DSP) check, then the flags are OR-reduced.
//
// CRC / corrupt-frame drop (viol_crc)
//   The parser forwards book updates optimistically (cut-through), so by the time
//   a frame is known to be bad the update has already left the parser. Two pulses
//   report that: rx_error (RX MAC, bad Ethernet FCS, already synchronised into the
//   core domain) and parser_error (parser, bad UDP checksum). Either one loads a
//   down-counter with CORRUPT_DROP_CYCLES. An order whose s_axis_order_tvalid is
//   presented in the same cycle as a pulse, or while the counter is non-zero
//   (i.e. up to CORRUPT_DROP_CYCLES cycles after the pulse), is dropped. The
//   error pulses reach the gateway before the corrupted frame's order does: the
//   integration bench (T9/T9b) measures the order arriving about 20 cycles after
//   rx_error / parser_error, so the default of 64 leaves margin. corrupt_drop_count
//   (32 bit, internal, no port) counts the orders dropped this way.
//
//   KNOWN LIMITATION: the window only catches orders that arrive AFTER the error
//   pulse. If one Ethernet frame carries several ITCH messages, orders from
//   messages processed before the frame's CRC is known can already be out, and
//   the order book has absorbed the corrupted data regardless of what this
//   gateway does. The SW sends one message per datagram, so this does not occur
//   in the current system.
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
// violation except the rate limit itself, including the two checks above.
//
// Timing: the per-order flags max_qty, crc and blacklist are OR-ed one stage
// early into viol_order3 (aligned at [3]), so refund_pulse, the token-bucket
// add and the egress violation OR have the same input count as before the
// crc and blacklist checks were added.
//
// Future Optimizations will have streamed, serial data from Alpha Engine
//==============================================================================

module pre_trade_risk_gateway
  import ct_pkg::*;
#(
  parameter int MAX_QTY        = 32'd10_000,      // max shares per order
  parameter int MAX_ORDER_VAL  = 32'd1_000_000,   // max price*qty
  parameter int RATE_TOKENS    = 16,               // token bucket depth
  parameter int RATE_PERIOD    = 225_000,         // 1 ms @ 225 MHz
  parameter int CORRUPT_DROP_CYCLES = 64,         // orders dropped for this many
                                                  // cycles after rx_error/parser_error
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
  input  logic                 rx_error,         // from RX MAC CRC checker
                                                 // (1-2 cycle pulse, core domain)
  input  logic                 parser_error,     // from parser UDP checksum check
                                                 // (1-cycle pulse)
  input  logic                 hw_kill_switch,   // physical IO / SW register

  // --- AXI4-Stream master to Outbound TX Generator --------------------------
  output logic [TRADE_W-1:0]   m_axis_tx_tdata,  // trade_t, forwarded unchanged
  output logic                 m_axis_tx_tuser,
  output logic                 m_axis_tx_tvalid  // high 5 cycles after input,
                                                 // iff all checks pass
);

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
  logic [3:0] viol_crc;         // order arrived in the rx_error/parser_error window

  logic [3:0] tvalid;            // data-pipeline valid shift reg, declared here
                                  // (ahead of Data_Pipeline below) since the
                                  // rate limiter's refund_pulse reads tvalid[3]

  // CRC drop: this is what makes the parser's optimistic cut-through forwarding
  // safe. An order derived from a corrupt packet dies here (see the header).
  // Blacklist: parameter-driven ticker compare (see the header).

  // Corrupt-frame window
  // corrupt_cnt counts the remaining window; corrupt_active mirrors
  // (corrupt_cnt != 0) as a register so the per-order check is a 3-input OR.
  localparam int CORRUPT_CNT_W = (CORRUPT_DROP_CYCLES < 2) ? 1 : $clog2(CORRUPT_DROP_CYCLES + 1);

  logic                       corrupt_pulse;
  logic [CORRUPT_CNT_W-1:0]   corrupt_cnt;
  logic                       corrupt_active;
  logic [31:0]                corrupt_drop_count;   // orders dropped as corrupt
  logic                       viol_order3;          // [3] stage: viol_max_qty | viol_crc
                                                    // | viol_blacklist (see Timing above)

  assign corrupt_pulse = rx_error | parser_error;

  always_ff @(posedge core_clk) begin: Corrupt_Window
    if (~rst_n) begin
      corrupt_cnt    <= '0;
      corrupt_active <= 1'b0;
    end else if (corrupt_pulse) begin
      corrupt_cnt    <= CORRUPT_CNT_W'(CORRUPT_DROP_CYCLES);
      corrupt_active <= (CORRUPT_DROP_CYCLES != 0);
    end else if (corrupt_active) begin
      corrupt_cnt    <= corrupt_cnt - 1'b1;
      corrupt_active <= (corrupt_cnt != CORRUPT_CNT_W'(1));
    end
  end

  always_ff @(posedge core_clk) begin: Corrupt_Check
    if (~rst_n) begin
      viol_crc <= '0;
    end else begin
      // Cycle 0: an order in the same cycle as a pulse, or inside the window.
      viol_crc[0] <= corrupt_active | corrupt_pulse;
      viol_crc[1] <= viol_crc[0];
      viol_crc[2] <= viol_crc[1];
      viol_crc[3] <= viol_crc[2];
    end
  end

  // Blacklist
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
    else        viol_order3 <= viol_max_qty[2] | viol_crc[2] | viol_blacklist[2];
  end

  always_ff @(posedge core_clk) begin: Corrupt_Drop_Counter
    if (~rst_n) begin
      corrupt_drop_count <= '0;
    end else if (tvalid[3] & viol_crc[3]) begin
      corrupt_drop_count <= corrupt_drop_count + 32'd1;
    end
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
  logic [$clog2(RATE_TOKENS):0] token_bucket; 
  logic refund_pulse;
  logic non_rate_limit_violation;  
  
  // Refund a token on egress if trade is rejected
  assign non_rate_limit_violation = viol_order3 | viol_max_value | viol_kill_switch;
  assign refund_pulse = tvalid[3] & non_rate_limit_violation & ~viol_rate_limit[3];
  
  // Handle refill and refund collision
  logic [1:0] tokens_to_add;
  logic       tokens_to_sub; 
  
  assign tokens_to_add = refill_pulse + refund_pulse;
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
          // TIMING (ROUND 11): next_bucket was declared `integer` -- a 32-BIT
          // SIGNED intermediate for what is a 5-bit counter. Synthesis therefore
          // built a 32-bit add/subtract AND 32-bit saturation compares, which is
          // why this trivial token counter kept surfacing as a 4x CARRY4 cone
          // (the -0.490 ns WNS self-loop token_bucket -> token_bucket/R, and the
          // same cluster in runs 5 and 10). Sized to the real range instead:
          //   token_bucket 0..RATE_TOKENS, + tokens_to_add (0..2),
          //   - tokens_to_sub (0..1)  =>  -1 .. RATE_TOKENS+2
          // which fits 7 bits signed. Arithmetic and saturation are unchanged.
          automatic logic signed [6:0] next_bucket =
                signed'({2'b00,     token_bucket})
              + signed'({5'b00000,  tokens_to_add})
              - signed'({6'b000000, tokens_to_sub});

          if (next_bucket > signed'(7'(RATE_TOKENS))) begin
              token_bucket <= RATE_TOKENS;
          end else if (next_bucket < 0) begin
              token_bucket <= 0;
          end else begin
              token_bucket <= next_bucket[4:0];
          end
       end
    end

    always_ff @(posedge core_clk) begin: Rate_Limiter_Pipeline
      if (~rst_n) begin
        viol_rate_limit <= '0;
      end else begin
        // '0 (context-sized) rather than a bare 0: the unsized literal is a
        // 32-bit int, which widens the add into a 32-bit compare context for
        // what is 5-bit + 2-bit arithmetic (same class of bug as next_bucket
        // above, and this expression sits in the same token-bucket cone).
        viol_rate_limit[0] <= s_axis_order_tvalid ? ((token_bucket + tokens_to_add) == '0)
                                                  : 1'b0;
        viol_rate_limit[1] <= viol_rate_limit[0]; 
        viol_rate_limit[2] <= viol_rate_limit[1]; 
        viol_rate_limit[3] <= viol_rate_limit[2]; 
      end
    end

//  always_ff @(posedge core_clk or negedge rst_n) begin: Token_Bucket
//    if (~rst_n) begin
//      token_bucket <= RATE_TOKENS; 
//    end else if (m_axis_tx_tvalid && refill_pulse) begin
//      token_bucket <= token_bucket; 
//    end else if (m_axis_tx_tvalid) begin
//      token_bucket <= (token_bucket > 0) ? token_bucket - 1 : token_bucket; 
//    end else if (refill_pulse) begin
//      token_bucket <= (token_bucket < RATE_TOKENS) ? token_bucket + 1 : token_bucket; 
//    end
//  end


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

// All six checks: viol_order3 carries max_qty, crc and blacklist (each also
// kept separately at [3] for debug and corrupt_drop_count).
logic violation;

assign violation = viol_order3 | viol_max_value | viol_rate_limit[3] | viol_kill_switch;

always_ff @(posedge core_clk) begin
  if (~rst_n) begin
    m_axis_tx_tvalid <= 0;
    m_axis_tx_tdata  <= '0; 
    m_axis_tx_tuser  <= 0; 
  end else begin
    if (tvalid[3]) begin
      if (violation) begin
        m_axis_tx_tvalid <= 0;
        m_axis_tx_tdata  <= '0;
        m_axis_tx_tuser  <= 0; 
      end else begin
        // Approved Trade
        m_axis_tx_tvalid <= 1;
        m_axis_tx_tdata  <= trade[3];
        m_axis_tx_tuser  <= tuser[3];
      end
    end else begin
      m_axis_tx_tvalid <= 0;
      m_axis_tx_tdata  <= '0;
      m_axis_tx_tuser  <= 0; 
    end
  end
end

endmodule
