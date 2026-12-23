//==============================================================================
// order_book_array
//
// Keeps the order book of each asset and gives the alpha engine the best prices.
//
// Each side (bid, ask) holds its NUM_LEVELS best prices, called levels, with the
// quantity at each. Level 0 is the best price. Bids are sorted high to low and
// asks low to high. The parser sends one update per market message. ADD adds
// quantity at a price and REDUCE takes it away. An insert into a full side
// drops the worst level. Level 0 of each side, the top of book (tob), is on the
// tob_* outputs, and tob_updated pulses when it changes.
//
// The logic relies on three rules.
//   Used levels sit at the top and empty ones (quantity 0) below, with no gaps.
//   A price appears on a side at most once.
//   Up means toward level 0. An insert moves the levels below it down, and a
//   removal moves them up.
//
// One update is handled at a time. The side's levels are copied into side_copy,
// searched, shifted, written and copied back, one state per clock cycle.
//
// Clock is core_clk. An update takes 10 cycles, or 6 if it is rejected.
// An update for an asset >= NUM_ASSETS is dropped in 1 cycle and not counted as a miss.
// A reset empties every book.
// See TODO.md, "Bigger order book and engine".
//==============================================================================

module order_book_array
  import ct_pkg::*;
(
  input  logic                     core_clk,
  input  logic                     core_rst_n,

  // Updates from the parser (book_update_t)
  input  logic [BOOK_UPDATE_W-1:0] s_axis_tdata,
  input  logic                     s_axis_tvalid,
  output logic                     s_axis_tready,      // high only in IDLE

  // Top of book per asset
  output logic [PRICE_W-1:0]       tob_bid_price [NUM_ASSETS],
  output logic [QTY_W-1:0]         tob_bid_qty   [NUM_ASSETS],
  output logic [PRICE_W-1:0]       tob_ask_price [NUM_ASSETS],
  output logic [QTY_W-1:0]         tob_ask_qty   [NUM_ASSETS],
  output logic [TIMESTAMP_W-1:0]   tob_timestamp [NUM_ASSETS],  // time of the last top change

  // Status
  output logic [NUM_ASSETS-1:0]    tob_updated,        // pulses when the top of book changes
  output logic [NUM_ASSETS-1:0]    book_busy,          // high while that asset's book changes
  output logic [MISS_COUNT_W-1:0]  reduce_miss_count,  // REDUCEs for an unknown price, saturates

  // Depth read port (unused by the current alpha engine)
  input  logic [DEPTH_ADDR_W-1:0]  depth_rd_addr,      // {asset, side, level}
  input  logic                     depth_rd_en,
  output logic [LEVEL_W-1:0]       depth_rd_data       // 1 cycle after depth_rd_en
);

  // One state per cycle. The number counts cycles from the IDLE cycle that
  // accepts the update. A rejected update goes back to IDLE after DECODE.
  typedef enum logic [3:0] {
    IDLE,       // 0  accept an update and latch it
    LOAD,       // 1  copy the side's levels into side_copy and set book_busy
    COMPARE,    // 2  compare the update's price with every level
    CLASSIFY,   // 3  mark each level as a match or insert point, add and subtract
    ENCODE,     // 4  pick the target, the first level that matches or takes the insert
    DECODE,     // 5  decide to insert, remove, write or reject, and count a miss
    SHIFT,      // 6  move levels down for an insert or up for a removal
    WRITE,      // 7  write the new quantity and find the new top
    CHECK_TOP,  // 8  check if the top changed and set the book write enable
    STORE       // 9  copy side_copy into the book and update tob if it changed
  } book_state_e;

  // Where WRITE takes the new quantity from
  typedef enum logic [1:0] {
    QTY_FROM_UPDATE,  // new level
    QTY_FROM_SUM,     // ADD to an existing level
    QTY_FROM_DIFF     // REDUCE that keeps the level
  } qty_source_e;

  localparam int NUM_SIDES = 2;  // bid, ask

  book_update_t incoming;  // s_axis_tdata as a struct
  assign incoming = book_update_t'(s_axis_tdata);

  // A reset net to every flop of the book was too slow. A reset clears the book through its
  // write port instead, by writing a side_copy of 0 to every side.
  level_t book [NUM_ASSETS][NUM_SIDES][NUM_LEVELS] = '{default: '0};

  // Copy of level 0 and its time, driving the outputs so they are not wired into the book
  level_t                 tob      [NUM_ASSETS][NUM_SIDES] = '{default: '0};
  logic [TIMESTAMP_W-1:0] tob_time [NUM_ASSETS]            = '{default: '0};

  level_t side_copy [NUM_LEVELS];  // the side being updated, apart from the book for short wires

  // The update being applied, latched in IDLE. All but the time are copied for fanout.
  (* max_fanout = 32 *) logic [ASSET_IDX_W-1:0] update_asset_q;
  (* max_fanout = 8 *)  logic                   update_side_q;
  (* max_fanout = 8 *)  logic [PRICE_W-1:0]     update_price_q;
  (* max_fanout = 16 *) logic [QTY_W-1:0]       update_qty_q;
  (* max_fanout = 8 *)  msg_type_e              update_type_q;
  logic [TIMESTAMP_W-1:0] update_time_q;  // for tob_time

  // Per level, set in COMPARE
  logic [NUM_LEVELS-1:0] level_used_q;     // quantity is not 0
  logic [NUM_LEVELS-1:0] same_price_q;     // same price as the update
  logic [NUM_LEVELS-1:0] update_higher_q;  // update's price is higher
  logic [NUM_LEVELS-1:0] update_lower_q;   // update's price is lower

  // Per level, set in CLASSIFY
  logic [NUM_LEVELS-1:0] price_match_d, price_match_q;  // used and same price
  logic [NUM_LEVELS-1:0] insert_here_d, insert_here_q;  // empty or its price is worse
  logic [QTY_W-1:0]      sum_qty_q  [NUM_LEVELS];       // level plus update, may wrap
  logic [QTY_W-1:0]      diff_qty_q [NUM_LEVELS];       // level minus update
  logic [NUM_LEVELS-1:0] will_empty_q;                  // a REDUCE would empty it

  // The target, the level the update goes to. Set in ENCODE and DECODE.
  logic [LEVEL_IDX_W-1:0] target_level_d, target_level_q;
  logic                   target_match_d, target_match_q;  // has the price
  logic                   target_found_d, target_found_q;  // 0 if no room
  logic                   target_will_empty_q;
  (* max_fanout = 8 *) logic [LEVEL_IDX_W-1:0] target_level_dup_q;  // fanout copy for WRITE

  // What the update does, set in DECODE. Copied for fanout to every side_copy write.
  logic                  remove_d;
  qty_source_e           qty_source_d;
  logic [NUM_LEVELS-1:0] shift_en_d;
  logic [NUM_LEVELS-1:0] write_en_d;
  (* max_fanout = 64 *) logic                  remove_q;
  (* max_fanout = 16 *) qty_source_e           qty_source_q;
  (* max_fanout = 64 *) logic [NUM_LEVELS-1:0] shift_en_q;
  (* max_fanout = 64 *) logic [NUM_LEVELS-1:0] write_en_q;

  // The top-of-book check, set in LOAD, WRITE and CHECK_TOP
  level_t old_top_q;      // top at LOAD
  level_t new_top_q;      // top after the update
  logic   top_changed_q;

  // Book write enable, one bit per asset and side, set in CHECK_TOP and in reset. Registered and copied
  // for fanout, because decoding the asset and side in STORE was too slow.
  (* max_fanout = 32 *) logic [NUM_ASSETS-1:0][NUM_SIDES-1:0] book_write_en_q;

  // Control
  (* max_fanout = 64 *)  book_state_e state;  // fanout, gates side_copy and every step register
  (* max_fanout = 256 *) logic        rst_q;  // core_rst_n inverted, registered for fanout

  // CLASSIFY logic. Marks each level as a match or as a possible insert point.
  logic                  is_bid;
  logic [NUM_LEVELS-1:0] update_better;  // update's price is better than the level's

  always_comb begin
    is_bid = (update_side_q == SIDE_BID);
    for (int unsigned level = 0; level < NUM_LEVELS; level++) begin
      update_better[level] = is_bid ? update_higher_q[level] : update_lower_q[level];
      price_match_d[level] = level_used_q[level] && same_price_q[level];
      insert_here_d[level] = !level_used_q[level] || update_better[level];
    end
  end

  // ENCODE logic. Picks the first marked level, best price first.
  always_comb begin
    target_level_d = '0;
    target_match_d = 1'b0;
    target_found_d = 1'b0;
    for (int unsigned level = 0; level < NUM_LEVELS; level++) begin
      // Not an expression target. The tool counts the two true rows after the body has set
      // target_found_d, so it never sees target_found_d as 0 in a true row, though the branch runs.
      // verilator coverage_off
      if (!target_found_d && (price_match_q[level] || insert_here_q[level])) begin
      // verilator coverage_on
        target_level_d = LEVEL_IDX_W'(level);
        target_match_d = price_match_q[level];
        target_found_d = 1'b1;
      end
    end
  end

  // DECODE logic. Decides what the update does.
  // An ADD of 0 is not filtered and would add a level that looks empty.
  logic is_add;
  logic is_reduce;
  logic is_ignored;
  logic reduce_match;
  logic do_shift;
  logic do_write;
  logic is_miss;
  logic do_reject;

  always_comb begin
    is_add     = (update_type_q == MSG_ADD);
    is_reduce  = (update_type_q == MSG_REDUCE);
    is_ignored = !(is_add || is_reduce);  // DELETE and RSVD (reserved), never sent

    reduce_match = is_reduce && target_match_q;
    remove_d     = reduce_match && target_will_empty_q;               // REDUCE empties the level
    do_shift     = (is_add && !target_match_q) || remove_d;           // new price, or a removal
    do_write     = is_add || (reduce_match && !target_will_empty_q);  // ADD, or a partial REDUCE
    is_miss      = is_reduce && !target_match_q;                      // REDUCE at an unknown price
    do_reject    = !target_found_q || is_miss || is_ignored;          // no room, a miss, or ignored

    qty_source_d = is_reduce ? QTY_FROM_DIFF : target_match_q ? QTY_FROM_SUM : QTY_FROM_UPDATE;

    // A removal shifts the target and below up. An insert shifts below it down.
    for (int unsigned level = 0; level < NUM_LEVELS; level++) begin
      shift_en_d[level] = do_shift && (level > 32'(target_level_q) || (remove_d && level == 32'(target_level_q)));
      write_en_d[level] = do_write && (level == 32'(target_level_q));
    end
  end

  // WRITE logic. The new quantity of the level being written.
  logic [QTY_W-1:0] write_qty [NUM_LEVELS];

  always_comb begin
    for (int unsigned level = 0; level < NUM_LEVELS; level++) begin
      case (qty_source_q)
        QTY_FROM_UPDATE: write_qty[level] = update_qty_q;
        QTY_FROM_SUM:    write_qty[level] = sum_qty_q[level];
        QTY_FROM_DIFF:   write_qty[level] = diff_qty_q[level];
        // Unreachable as qty_source_q never holds 3
        // verilator coverage_off
        default:         write_qty[level] = update_qty_q;
        // verilator coverage_on
      endcase
    end
  end

  // The state machine
  always_ff @(posedge core_clk) begin
    if (rst_q) begin
      // Control registers, which must reset
      state             <= IDLE;
      book_busy         <= '0;
      tob_updated       <= '0;
      reduce_miss_count <= '0;

      // Empty the book and its top. The write-back block copies side_copy to every side.
      side_copy       <= '{default: '0};
      book_write_en_q <= '1;
      tob             <= '{default: '0};
      tob_time        <= '{default: '0};

      // These don't matter until set. They reset only because a register here without
      // one would need rst_q in its enable. Changing the list changes timing.
      update_asset_q      <= '0;
      update_side_q       <= '0;
      target_level_q      <= '0;
      target_match_q      <= 1'b0;
      target_found_q      <= 1'b0;
      target_will_empty_q <= 1'b0;
      qty_source_q        <= QTY_FROM_UPDATE;
      target_level_dup_q  <= '0;
      remove_q            <= 1'b0;
      shift_en_q          <= '0;
      write_en_q          <= '0;
      old_top_q           <= '0;
      top_changed_q       <= 1'b0;
      level_used_q        <= '0;
      same_price_q        <= '0;
      update_higher_q     <= '0;
      update_lower_q      <= '0;
    end else begin
      // Pulses are cleared every cycle unless a state below sets them
      tob_updated     <= '0;
      book_write_en_q <= '0;

      unique case (state)

        IDLE: begin
          if (s_axis_tvalid) begin
            update_asset_q <= incoming.symbol_id[ASSET_IDX_W-1:0];
            update_side_q  <= incoming.side;
            update_price_q <= incoming.price;
            update_qty_q   <= incoming.quantity;
            update_type_q  <= incoming.msg_type;
            update_time_q  <= incoming.timestamp;
            if (incoming.symbol_id < SYMBOL_W'(NUM_ASSETS)) begin
              state <= LOAD;
            end
          end
        end

        LOAD: begin
          for (int unsigned level = 0; level < NUM_LEVELS; level++) begin
            side_copy[level] <= book[update_asset_q][update_side_q][level];
          end
          old_top_q                 <= book[update_asset_q][update_side_q][0];
          book_busy[update_asset_q] <= 1'b1;
          state                     <= COMPARE;
        end

        COMPARE: begin
          for (int unsigned level = 0; level < NUM_LEVELS; level++) begin
            level_used_q[level]    <= (side_copy[level].quantity != '0);
            same_price_q[level]    <= (side_copy[level].price == update_price_q);
            update_higher_q[level] <= (update_price_q > side_copy[level].price);
            update_lower_q[level]  <= (update_price_q < side_copy[level].price);
          end
          state <= CLASSIFY;
        end

        CLASSIFY: begin
          price_match_q <= price_match_d;
          insert_here_q <= insert_here_d;
          for (int unsigned level = 0; level < NUM_LEVELS; level++) begin
            sum_qty_q[level]    <= side_copy[level].quantity + update_qty_q;
            diff_qty_q[level]   <= side_copy[level].quantity - update_qty_q;
            will_empty_q[level] <= (side_copy[level].quantity <= update_qty_q);
          end
          state <= ENCODE;
        end

        ENCODE: begin
          target_level_q <= target_level_d;
          target_match_q <= target_match_d;
          target_found_q <= target_found_d;

          // At most one level has the price, so this OR picks the target's bit
          target_will_empty_q <= |(price_match_q & will_empty_q);
          state               <= DECODE;
        end

        DECODE: begin
          target_level_dup_q <= target_level_q;
          remove_q           <= remove_d;
          qty_source_q       <= qty_source_d;
          shift_en_q         <= shift_en_d;
          write_en_q         <= write_en_d;

          if (is_miss && reduce_miss_count != '1) begin
            reduce_miss_count <= reduce_miss_count + 1'b1;
          end

          if (do_reject) begin
            book_busy[update_asset_q] <= 1'b0;
            state                     <= IDLE;
          end else begin
            state <= SHIFT;
          end
        end

        // Each level copies only its neighbour above or below, so the wires stay short
        SHIFT: begin
          for (int unsigned level = 0; level < NUM_LEVELS-1; level++) begin
            if (shift_en_q[level]) begin
              if (remove_q) begin
                side_copy[level] <= side_copy[level+1];
              // Unreachable as an insert never shifts level 0
              // verilator coverage_off
              end else if (level >= 1) begin  // level 0 never moves down, so no side_copy[-1]
              // verilator coverage_on
                side_copy[level] <= side_copy[level-1];
              end
            end
          end

          // The bottom level has no level below it
          if (shift_en_q[NUM_LEVELS-1]) begin
            if (remove_q) begin
              side_copy[NUM_LEVELS-1] <= '0;
            end else begin
              side_copy[NUM_LEVELS-1] <= side_copy[NUM_LEVELS-2];
            end
          end
          state <= WRITE;
        end

        WRITE: begin
          for (int unsigned level = 0; level < NUM_LEVELS; level++) begin
            if (write_en_q[level]) begin
              side_copy[level].price    <= update_price_q;
              side_copy[level].quantity <= write_qty[level];
            end
          end

          // New top. Level 0 written this cycle is not in side_copy[0] yet.
          if (!remove_q && target_level_dup_q == '0) begin  // same as write_en_q[0]
            new_top_q.price    <= update_price_q;
            new_top_q.quantity <= write_qty[0];
          end else begin
            new_top_q <= side_copy[0];
          end
          state <= CHECK_TOP;
        end

        CHECK_TOP: begin
          top_changed_q                                  <= (new_top_q != old_top_q);
          book_write_en_q[update_asset_q][update_side_q] <= 1'b1;
          state                                          <= STORE;
        end

        // The write-back block writes the book at the end of this cycle. tob_updated
        // pulses only if the top changed, so a deeper update does not wake the alpha engine.
        STORE: begin
          if (top_changed_q) begin
            tob[update_asset_q][update_side_q] <= new_top_q;
            tob_time[update_asset_q]           <= update_time_q;
            tob_updated[update_asset_q]        <= 1'b1;
          end
          book_busy[update_asset_q] <= 1'b0;
          state                     <= IDLE;
        end

        // Unreachable as states 10 to 15 are not used
        // verilator coverage_off
        default: state <= IDLE;
        // verilator coverage_on
      endcase
    end
  end

  // Book write-back. One enable is high in STORE, and all of them in a reset, which clears
  // the book. Each enable bit drives one asset and side directly.
  always_ff @(posedge core_clk) begin
    for (int unsigned asset = 0; asset < NUM_ASSETS; asset++) begin
      for (int unsigned side = 0; side < NUM_SIDES; side++) begin
        if (book_write_en_q[asset][side]) begin
          for (int unsigned level = 0; level < NUM_LEVELS; level++) begin
            book[asset][side][level] <= side_copy[level];
          end
        end
      end
    end
  end

  // Registered reset
  always_ff @(posedge core_clk) begin
    rst_q <= ~core_rst_n;
  end

  // Depth read port
  logic [ASSET_IDX_W-1:0] read_asset;
  logic                   read_side;
  logic [LEVEL_IDX_W-1:0] read_level;
  assign {read_asset, read_side, read_level} = depth_rd_addr;

  always_ff @(posedge core_clk) begin
    if (depth_rd_en) begin
      depth_rd_data <= book[read_asset][read_side][read_level];
    end
  end

  // Outputs
  assign s_axis_tready = (state == IDLE);

  always_comb begin
    for (int unsigned asset = 0; asset < NUM_ASSETS; asset++) begin
      tob_bid_price[asset] = tob[asset][SIDE_BID].price;
      tob_bid_qty[asset]   = tob[asset][SIDE_BID].quantity;
      tob_ask_price[asset] = tob[asset][SIDE_ASK].price;
      tob_ask_qty[asset]   = tob[asset][SIDE_ASK].quantity;
      tob_timestamp[asset] = tob_time[asset];
    end
  end

endmodule
