//==============================================================================
// order_book_array_tb
//
// Directed testbench of order_book_array.
//
// It sends hand-picked updates to every asset and reads back the top of book and the depth
// port. A monitor counts the tob_updated strobes, fails if one stays high two cycles, and
// records the longest book_busy run.
//
// Tests
//   T1-T4    reset state, first bid sets the top, better bid takes the top, worse bid lands
//            at level 2 with no strobe
//   T5-T7    REDUCE below the top, ADD at the top price, REDUCE of the whole top promotes
//            the next level
//   T8-T9    ask side is ascending, assets are independent
//   T10-T11  insert a new top into a full side (book_busy within its bound), depth read data
//            is valid one cycle after the enable
//   T12-T14  REDUCE one of two ADDs, REDUCE of a price not in the book counts a miss,
//            REDUCE by more than the level holds removes it
//   T15-T17  MSG_DELETE and MSG_RSVD are ignored, an update sent while busy waits, REDUCE of
//            a level that fell off a full side is a miss
//   T18      a worse price on a full side is rejected, a removal empties the bottom level
//   T19      every asset and side with full-width price, quantity and timestamp patterns
//            (0x55555555 and 0xAAAAAAAA): two ADDs, then two removals that promote the levels
//   T20      updates for assets 5 and up are dropped, whatever bits of symbol_id are set
//   T21      reduce_miss_count saturates at 0xFFFF, a reset clears it and empties the book
//   T22      a reset of one cycle empties the book at any point of an update
//   T23      prices and quantities that differ only above a given bit, for bits 1 to 31
//
// Clock is core_clk. The run takes about 2.2 ms, nearly all of it T21, and a watchdog stops it
// at 6 ms.
// See TODO.md, "Bigger order book and engine".
//==============================================================================

`timescale 1ns/1ps

module order_book_array_tb
  import ct_pkg::*;
;

  import ct_tb_pkg::*;

  // Clock and reset
  logic core_clk;
  logic core_rst_n;

  initial core_clk = 1'b0;
  always #(CORE_PERIOD_NS/2.0) core_clk = ~core_clk;  // 225 MHz

  // DUT ports
  logic [BOOK_UPDATE_W-1:0] s_axis_tdata;
  logic                     s_axis_tvalid;
  logic                     s_axis_tready;

  logic [PRICE_W-1:0]       tob_bid_price [NUM_ASSETS];
  logic [QTY_W-1:0]         tob_bid_qty   [NUM_ASSETS];
  logic [PRICE_W-1:0]       tob_ask_price [NUM_ASSETS];
  logic [QTY_W-1:0]         tob_ask_qty   [NUM_ASSETS];
  logic [TIMESTAMP_W-1:0]   tob_timestamp [NUM_ASSETS];

  logic [NUM_ASSETS-1:0]    tob_updated;
  logic [NUM_ASSETS-1:0]    book_busy;
  logic [15:0]              reduce_miss_count;

  logic [DEPTH_ADDR_W-1:0]  depth_rd_addr;
  logic                     depth_rd_en;
  logic [LEVEL_W-1:0]       depth_rd_data;

  // DUT
  order_book_array dut (
    .core_clk          (core_clk),
    .core_rst_n        (core_rst_n),
    .s_axis_tdata      (s_axis_tdata),
    .s_axis_tvalid     (s_axis_tvalid),
    .s_axis_tready     (s_axis_tready),
    .tob_bid_price     (tob_bid_price),
    .tob_bid_qty       (tob_bid_qty),
    .tob_ask_price     (tob_ask_price),
    .tob_ask_qty       (tob_ask_qty),
    .tob_timestamp     (tob_timestamp),
    .tob_updated       (tob_updated),
    .book_busy         (book_busy),
    .reduce_miss_count (reduce_miss_count),
    .depth_rd_addr     (depth_rd_addr),
    .depth_rd_en       (depth_rd_en),
    .depth_rd_data     (depth_rd_data)
  );

  // Monitors
  int unsigned           tob_updated_count [NUM_ASSETS];  // strobes seen per asset
  logic [NUM_ASSETS-1:0] prev_updated;                    // tob_updated one cycle ago
  int unsigned           busy_run;                        // length of the current book_busy run
  int unsigned           busy_max;                        // longest book_busy run so far

  always @(posedge core_clk) begin
    for (int unsigned a = 0; a < NUM_ASSETS; a++) begin
      if (tob_updated[a]) begin
        tob_updated_count[a] <= tob_updated_count[a] + 1;
      end
    end

    // A strobe high two cycles in a row is an error
    if (|(tob_updated & prev_updated)) begin
      errors <= errors + 1;
      $display("  [FAIL] tob_updated held high for >1 cycle (0x%0h)", tob_updated);
    end
    prev_updated <= tob_updated;

    // Only one update is in flight, so one run at a time is enough
    if (|book_busy) begin
      busy_run <= busy_run + 1;
    end else begin
      if (busy_run > busy_max) begin
        busy_max <= busy_run;
      end
      busy_run <= 0;
    end
  end

  // Present one update and hold it until tready is high at a clock edge. Returns on
  // the negedge after the accept. stalls is the number of edges the update waited.
  task automatic push(input int          asset,
                      input logic        side,
                      input logic [31:0] price,
                      input logic [31:0] qty,
                      input msg_type_e   update_type,
                      input logic [15:0] update_time,
                      output int         stalls);
    book_update_t update;
    update.symbol_id = SYMBOL_W'(asset);
    update.price     = price;
    update.quantity  = qty;
    update.side      = side;
    update.msg_type  = update_type;
    update.timestamp = update_time;

    @(negedge core_clk);
    s_axis_tdata  = update;
    s_axis_tvalid = 1'b1;
    stalls        = 0;
    forever begin
      @(posedge core_clk);  // tready is read before this edge's updates
      if (s_axis_tready) begin
        break;
      end
      stalls++;
      if (stalls > 100) begin
        errors++;
        $display("  [FAIL] tready never rose");
        break;
      end
    end
    @(negedge core_clk);
    s_axis_tvalid = 1'b0;
    s_axis_tdata  = '0;
  endtask

  // Send one update and wait long enough for the book to retire it
  task automatic send(input int          asset,
                      input logic        side,
                      input logic [31:0] price,
                      input logic [31:0] qty,
                      input msg_type_e   update_type,
                      input logic [15:0] update_time);
    int stall_count;
    push(asset, side, price, qty, update_type, update_time, stall_count);
    repeat (30) @(posedge core_clk);  // more than one update ever needs
  endtask

  // Assert the read enable for one cycle and sample the registered data after it
  task automatic read_depth(input  int                 asset,
                            input  logic               side,
                            input  int                 level,
                            output logic [LEVEL_W-1:0] data);
    @(negedge core_clk);
    depth_rd_addr = {ASSET_IDX_W'(asset), side, LEVEL_IDX_W'(level)};
    depth_rd_en   = 1'b1;
    @(posedge core_clk);  // depth_rd_data is captured on this edge
    @(negedge core_clk);
    depth_rd_en   = 1'b0;
    data          = depth_rd_data;
  endtask

  // Expected values
  function automatic logic [LEVEL_W-1:0] make_level(input logic [31:0] price,
                                                    input logic [31:0] qty);
    level_t entry;
    entry.price    = price;
    entry.quantity = qty;
    return entry;
  endfunction

  // Book entries and top outputs that are not 0, an unknown value counts too
  localparam int NUM_SIDES = 2;  // bid, ask

  function automatic int used_entries();
    int count;
    count = 0;
    for (int unsigned asset = 0; asset < NUM_ASSETS; asset++) begin
      for (int unsigned side = 0; side < NUM_SIDES; side++) begin
        for (int unsigned level = 0; level < NUM_LEVELS; level++) begin
          if (dut.book[asset][side][level] !== '0) begin
            count++;
          end
        end
      end
      if (tob_bid_price[asset] !== '0) begin
        count++;
      end
      if (tob_bid_qty[asset] !== '0) begin
        count++;
      end
      if (tob_ask_price[asset] !== '0) begin
        count++;
      end
      if (tob_ask_qty[asset] !== '0) begin
        count++;
      end
      if (tob_timestamp[asset] !== '0) begin
        count++;
      end
    end
    return count;
  endfunction

  task automatic expect_tob_bid(input int asset, input logic [31:0] price, input logic [31:0] qty);
    check_hex($sformatf("asset%0d tob_bid {price,qty}", asset),
              {tob_bid_price[asset], tob_bid_qty[asset]}, {price, qty});
  endtask

  task automatic expect_tob_ask(input int asset, input logic [31:0] price, input logic [31:0] qty);
    check_hex($sformatf("asset%0d tob_ask {price,qty}", asset),
              {tob_ask_price[asset], tob_ask_qty[asset]}, {price, qty});
  endtask

  task automatic expect_depth(input int asset, input logic side, input int level,
                              input logic [31:0] price, input logic [31:0] qty);
    logic [LEVEL_W-1:0] read_data;
    read_depth(asset, side, level, read_data);
    check_hex($sformatf("asset%0d %s depth[%0d]", asset, side == SIDE_BID ? "bid" : "ask", level),
              read_data, make_level(price, qty));
  endtask

  // Walk one side of one asset through two ADDs and two removals with full-width values. The
  // ADDs make a worse then a better top, the removals promote the levels back, and the side
  // ends as it began. The side must hold only prices better than 0x55555555 on the way in.
  task automatic wide_walk(input int asset, input logic side);
    localparam logic [31:0] LO = 32'h5555_5555;
    localparam logic [31:0] HI = 32'hAAAA_AAAA;
    logic [31:0] worse, better;  // bid is better when higher, ask when lower
    logic [15:0] worse_ts, better_ts;
    logic [31:0] start_price, start_qty;
    string       name;
    int unsigned strobes;
    name         = $sformatf("asset%0d %s", asset, side == SIDE_BID ? "bid" : "ask");
    worse        = (side == SIDE_BID) ? LO : HI;
    better       = (side == SIDE_BID) ? HI : LO;
    worse_ts     = worse[15:0];
    better_ts    = better[15:0];
    start_price  = (side == SIDE_BID) ? tob_bid_price[asset] : tob_ask_price[asset];
    start_qty    = (side == SIDE_BID) ? tob_bid_qty[asset]   : tob_ask_qty[asset];

    strobes = tob_updated_count[asset];
    send(asset, side, worse, worse, MSG_ADD, worse_ts);
    expect_depth(asset, side, 0, worse, worse);
    check_int({name, " wide ADD timestamp"}, int'(tob_timestamp[asset]), int'(worse_ts));
    check_int({name, " wide ADD strobe"}, tob_updated_count[asset] - strobes, 1);

    strobes = tob_updated_count[asset];
    send(asset, side, better, better, MSG_ADD, better_ts);
    expect_depth(asset, side, 0, better, better);
    expect_depth(asset, side, 1, worse, worse);
    check_int({name, " wide better ADD timestamp"}, int'(tob_timestamp[asset]), int'(better_ts));
    check_int({name, " wide better ADD strobe"}, tob_updated_count[asset] - strobes, 1);

    strobes = tob_updated_count[asset];
    send(asset, side, better, 32'hFFFF_FFFF, MSG_REDUCE, worse_ts);  // removes the whole level
    expect_depth(asset, side, 0, worse, worse);
    check_int({name, " wide removal timestamp"}, int'(tob_timestamp[asset]), int'(worse_ts));
    check_int({name, " wide removal strobe"}, tob_updated_count[asset] - strobes, 1);

    strobes = tob_updated_count[asset];
    send(asset, side, worse, 32'hFFFF_FFFF, MSG_REDUCE, better_ts);
    check_int({name, " wide last removal strobe"}, tob_updated_count[asset] - strobes, 1);
    if (side == SIDE_BID) begin
      expect_tob_bid(asset, start_price, start_qty);
    end else begin
      expect_tob_ask(asset, start_price, start_qty);
    end
  endtask

  // Level of asset 0 is not {price, qty}
  function automatic bit level_wrong(input logic side, input int level,
                                     input logic [31:0] price, input logic [31:0] qty);
    return dut.book[0][side][level] !== make_level(price, qty);
  endfunction

  // For each bit, uses prices and quantities that a compare, sum or difference cut at that bit
  // gets wrong. The side of asset 0 must start empty. bad counts the steps that went wrong.
  task automatic bit_walk(input logic side, output int bad);
    localparam logic [31:0] LOW_PRICE = 32'd5;
    localparam logic [31:0] LOW_QTY   = 32'd5;
    logic [31:0] high_price;
    logic [31:0] step_qty;
    logic [31:0] worse_price;   // sent first, so the second ADD needs a true compare to pass it
    logic [31:0] better_price;
    int          high_level;    // level of high_price, the better price is at level 0
    int          low_level;     // level of LOW_PRICE
    int          misses;
    bit          high_wrong;
    bit          low_wrong;
    bit          not_empty;
    bit          miss_counted;

    bad        = 0;
    high_level = (side == SIDE_BID) ? 0 : 1;
    low_level  = 1 - high_level;
    misses     = int'(reduce_miss_count);
    for (int unsigned bit_index = 1; bit_index < 32; bit_index++) begin
      step_qty     = 32'd1 << bit_index;
      high_price   = LOW_PRICE + step_qty;
      worse_price  = (side == SIDE_BID) ? LOW_PRICE : high_price;
      better_price = (side == SIDE_BID) ? high_price : LOW_PRICE;

      send(0, side, worse_price,  LOW_QTY, MSG_ADD, 16'hF400);
      send(0, side, better_price, LOW_QTY, MSG_ADD, 16'hF401);
      high_wrong = level_wrong(side, high_level, high_price, LOW_QTY);
      low_wrong  = level_wrong(side, low_level, LOW_PRICE, LOW_QTY);
      if (high_wrong || low_wrong) begin
        bad++;
        $display("  [FAIL] T23 bit %0d side %0d: the two prices did not take two levels",
                 bit_index, side);
      end

      send(0, side, high_price, step_qty, MSG_ADD, 16'hF402);
      if (level_wrong(side, high_level, high_price, LOW_QTY + step_qty)) begin
        bad++;
        $display("  [FAIL] T23 bit %0d side %0d: wrong sum", bit_index, side);
      end

      // The low bits of the level equal this REDUCE, so a cut compare would remove the level
      send(0, side, high_price, LOW_QTY, MSG_REDUCE, 16'hF403);
      if (level_wrong(side, high_level, high_price, step_qty)) begin
        bad++;
        $display("  [FAIL] T23 bit %0d side %0d: wrong difference", bit_index, side);
      end

      send(0, side, high_price, 32'd1, MSG_REDUCE, 16'hF404);
      if (level_wrong(side, high_level, high_price, step_qty - 32'd1)) begin
        bad++;
        $display("  [FAIL] T23 bit %0d side %0d: wrong borrow", bit_index, side);
      end

      send(0, side, high_price, 32'd1, MSG_ADD, 16'hF405);
      if (level_wrong(side, high_level, high_price, step_qty)) begin
        bad++;
        $display("  [FAIL] T23 bit %0d side %0d: wrong carry", bit_index, side);
      end

      send(0, side, high_price, step_qty, MSG_REDUCE, 16'hF406);
      send(0, side, LOW_PRICE,  LOW_QTY,  MSG_REDUCE, 16'hF407);
      not_empty    = level_wrong(side, 0, 32'd0, 32'd0) || level_wrong(side, 1, 32'd0, 32'd0);
      miss_counted = int'(reduce_miss_count) != misses;
      if (not_empty || miss_counted) begin
        bad++;
        $display("  [FAIL] T23 bit %0d side %0d: not empty, or a miss was counted",
                 bit_index, side);
        misses = int'(reduce_miss_count);
      end
    end
  endtask

  // Test sequence
  int unsigned strobes_before;  // tob_updated_count at the start of a test
  int          misses_before;   // reduce_miss_count at the start of a test

  initial begin
    // Initialise
    s_axis_tdata  = '0;
    s_axis_tvalid = 1'b0;
    depth_rd_addr = '0;
    depth_rd_en   = 1'b0;
    prev_updated  = '0;
    busy_run      = 0;
    busy_max      = 0;
    for (int unsigned a = 0; a < NUM_ASSETS; a++) begin
      tob_updated_count[a] = 0;
    end

    // Reset
    core_rst_n = 1'b0;
    repeat (5) @(posedge core_clk);
    @(negedge core_clk);
    core_rst_n = 1'b1;
    repeat (2) @(posedge core_clk);

    // T1. Reset state
    $display("\n[T1] Reset state");
    check_int("s_axis_tready high in IDLE", int'(s_axis_tready), 1);
    check_int("reduce_miss_count reset", int'(reduce_miss_count), 0);
    for (int unsigned a = 0; a < NUM_ASSETS; a++) begin
      expect_tob_bid(a, 32'd0, 32'd0);
      expect_tob_ask(a, 32'd0, 32'd0);
    end
    check_int("book_busy idle", int'(book_busy), 0);

    // T2. First bid sets the top and strobes once
    $display("\n[T2] Add first bid on asset0 (100 x 10)");
    strobes_before = tob_updated_count[0];
    send(0, SIDE_BID, 32'd100, 32'd10, MSG_ADD, 16'hAA01);
    expect_tob_bid(0, 32'd100, 32'd10);
    check_int("asset0 bid tob_timestamp", int'(tob_timestamp[0]), 32'hAA01);
    check_int("asset0 strobe count +1", tob_updated_count[0] - strobes_before, 1);

    // T3. A better bid becomes the top and the old top moves to level 1
    $display("\n[T3] Add better bid on asset0 (101 x 5) -> new top, 100 -> L1");
    strobes_before = tob_updated_count[0];
    send(0, SIDE_BID, 32'd101, 32'd5, MSG_ADD, 16'hAA02);
    expect_tob_bid(0, 32'd101, 32'd5);
    expect_depth(0, SIDE_BID, 1, 32'd100, 32'd10);
    check_int("asset0 strobe count +1", tob_updated_count[0] - strobes_before, 1);

    // T4. A worse bid lands at level 2 and the top is unchanged
    $display("\n[T4] Add worse bid on asset0 (99 x 7) -> depth L2, ToB unchanged");
    strobes_before = tob_updated_count[0];
    send(0, SIDE_BID, 32'd99, 32'd7, MSG_ADD, 16'hAA03);
    expect_tob_bid(0, 32'd101, 32'd5);  // unchanged
    expect_depth(0, SIDE_BID, 2, 32'd99, 32'd7);
    check_int("asset0 NO strobe (deep update)", tob_updated_count[0] - strobes_before, 0);

    // T5. A REDUCE below the top lowers that level only
    $display("\n[T5] Reduce L1 on asset0 (price 100 by 4 -> qty 6)");
    strobes_before = tob_updated_count[0];
    send(0, SIDE_BID, 32'd100, 32'd4, MSG_REDUCE, 16'hAA04);
    expect_depth(0, SIDE_BID, 1, 32'd100, 32'd6);
    expect_tob_bid(0, 32'd101, 32'd5);  // top untouched
    check_int("asset0 NO strobe (reduce below top)", tob_updated_count[0] - strobes_before, 0);

    // T6. An ADD at the top price adds up the quantity
    $display("\n[T6] Add at existing top price on asset0 (101 x 3) -> aggregate to 8");
    strobes_before = tob_updated_count[0];
    send(0, SIDE_BID, 32'd101, 32'd3, MSG_ADD, 16'hAA05);
    expect_tob_bid(0, 32'd101, 32'd8);  // 5 + 3
    check_int("asset0 strobe count +1", tob_updated_count[0] - strobes_before, 1);

    // T7. A REDUCE of the whole top promotes the next level
    $display("\n[T7] Reduce top bid on asset0 (101 by its 8) -> 100 promoted, depth shifts up");
    strobes_before = tob_updated_count[0];
    send(0, SIDE_BID, 32'd101, 32'd8, MSG_REDUCE, 16'hAA06);
    expect_tob_bid(0, 32'd100, 32'd6);  // old level 1 is promoted
    expect_depth(0, SIDE_BID, 0, 32'd100, 32'd6);
    expect_depth(0, SIDE_BID, 1, 32'd99,  32'd7);
    check_int("asset0 strobe count +1", tob_updated_count[0] - strobes_before, 1);

    // T8. The ask side is sorted low to high
    $display("\n[T8] Ask-side ordering on asset1 (ascending, ToB = lowest ask)");
    send(1, SIDE_ASK, 32'd200, 32'd4, MSG_ADD, 16'hBB01);
    expect_tob_ask(1, 32'd200, 32'd4);
    send(1, SIDE_ASK, 32'd199, 32'd6, MSG_ADD, 16'hBB02);  // better, lower
    expect_tob_ask(1, 32'd199, 32'd6);
    expect_depth(1, SIDE_ASK, 1, 32'd200, 32'd4);
    send(1, SIDE_ASK, 32'd201, 32'd2, MSG_ADD, 16'hBB03);  // worse, higher
    expect_tob_ask(1, 32'd199, 32'd6);                     // unchanged
    expect_depth(1, SIDE_ASK, 2, 32'd201, 32'd2);
    expect_tob_bid(1, 32'd0, 32'd0);                       // bid side untouched

    // T9. An update to one asset leaves the others alone
    $display("\n[T9] Per-asset isolation");
    send(2, SIDE_BID, 32'd50, 32'd9, MSG_ADD, 16'hCC01);
    check_int("book_busy low after the update", int'(book_busy), 0);
    expect_tob_bid(2, 32'd50, 32'd9);
    expect_tob_bid(0, 32'd100, 32'd6);  // asset0 unchanged from T7
    expect_tob_ask(1, 32'd199, 32'd6);  // asset1 unchanged from T8

    // T10. A new top on a full side pushes the old top down, and book_busy stays within its bound
    $display("\n[T10] Fill asset3 bid book (16 levels) then insert new top (full-book shift)");
    for (int unsigned p = 1; p <= NUM_LEVELS; p++) begin
      // Each price is higher than the last, so each ADD becomes the new top
      send(3, SIDE_BID, 32'(p), 32'd100, MSG_ADD, 16'hD000 + 16'(p));
    end
    expect_tob_bid(3, 32'(NUM_LEVELS), 32'd100);            // the highest price so far
    send(3, SIDE_BID, 32'd17, 32'd100, MSG_ADD, 16'hD0FF);  // insert into the full side
    expect_tob_bid(3, 32'd17, 32'd100);
    expect_depth(3, SIDE_BID, 1, 32'd16, 32'd100);          // the previous top is pushed down

    // The bound is loose. No update keeps book_busy high for more than 8 cycles.
    check_int("book_busy worst-case <= 21 cyc", (busy_max <= (NUM_LEVELS + 5)) ? 1 : 0, 1);
    $display("       observed max book_busy run = %0d cycles", busy_max);

    // T11. The depth read data is registered
    $display("\n[T11] Depth read is registered (valid exactly 1 cycle after enable)");
    begin
      logic [LEVEL_W-1:0] data_before, data_after;

      // The earlier reads left asset3 bid level 1 on the port. A new address must not
      // show on the output until after the next clock edge.
      @(negedge core_clk);
      depth_rd_addr = {ASSET_IDX_W'(0), SIDE_BID, LEVEL_IDX_W'(0)};
      depth_rd_en   = 1'b1;
      data_before   = depth_rd_data;  // same cycle, before the edge, still the old data
      @(posedge core_clk);            // capture edge
      @(negedge core_clk);            // past the edge, no race
      depth_rd_en   = 1'b0;
      data_after    = depth_rd_data;  // now valid
      check_hex("depth held stale pre-edge (registered)", data_before, make_level(32'd16,  32'd100));
      check_hex("depth valid 1 cycle after enable",       data_after,  make_level(32'd100, 32'd6));
    end

    // T12. A REDUCE of one of two ADDs at one price leaves the other shares
    $display("\n[T12] Two ADDs at one price, REDUCE one of them (asset4 bid 500)");
    misses_before = int'(reduce_miss_count);
    send(4, SIDE_BID, 32'd500, 32'd10, MSG_ADD,    16'hE001);
    send(4, SIDE_BID, 32'd500, 32'd7,  MSG_ADD,    16'hE002);
    expect_tob_bid(4, 32'd500, 32'd17);
    strobes_before = tob_updated_count[4];
    send(4, SIDE_BID, 32'd500, 32'd10, MSG_REDUCE, 16'hE003);
    expect_tob_bid(4, 32'd500, 32'd7);  // the shares of the other ADD
    expect_depth(4, SIDE_BID, 0, 32'd500, 32'd7);
    expect_depth(4, SIDE_BID, 1, 32'd0,   32'd0);
    check_int("asset4 strobe count +1", tob_updated_count[4] - strobes_before, 1);
    check_int("no REDUCE miss counted", int'(reduce_miss_count) - misses_before, 0);

    // T13. A REDUCE of a price not in the book changes nothing and counts a miss
    $display("\n[T13] REDUCE of a price not in the book changes nothing");
    send(4, SIDE_BID, 32'd450, 32'd3, MSG_ADD, 16'hE004);  // level 1 is {450, 3}
    strobes_before = tob_updated_count[4];
    misses_before  = int'(reduce_miss_count);

    // 480 would insert at level 1, and must not touch it
    send(4, SIDE_BID, 32'd480, 32'd2, MSG_REDUCE, 16'hE005);
    check_int("miss counted (480)", int'(reduce_miss_count) - misses_before, 1);
    expect_depth(4, SIDE_BID, 0, 32'd500, 32'd7);
    expect_depth(4, SIDE_BID, 1, 32'd450, 32'd3);  // the insert point is untouched
    expect_depth(4, SIDE_BID, 2, 32'd0,   32'd0);

    // 520 would insert at level 0
    send(4, SIDE_BID, 32'd520, 32'd2, MSG_REDUCE, 16'hE006);
    check_int("miss counted (520)", int'(reduce_miss_count) - misses_before, 2);

    // 400 is worse than every used level, so it has no insert point among them
    send(4, SIDE_BID, 32'd400, 32'd2, MSG_REDUCE, 16'hE007);
    check_int("miss counted (400)", int'(reduce_miss_count) - misses_before, 3);

    // An empty side
    send(4, SIDE_ASK, 32'd600, 32'd2, MSG_REDUCE, 16'hE008);
    check_int("miss counted (empty side)", int'(reduce_miss_count) - misses_before, 4);

    // After the four misses both sides are unchanged and no strobe fired
    expect_tob_bid(4, 32'd500, 32'd7);
    expect_depth(4, SIDE_BID, 0, 32'd500, 32'd7);
    expect_depth(4, SIDE_BID, 1, 32'd450, 32'd3);
    expect_depth(4, SIDE_BID, 2, 32'd0,   32'd0);
    expect_tob_ask(4, 32'd0, 32'd0);
    check_int("asset4 NO strobe (misses)", tob_updated_count[4] - strobes_before, 0);

    // T14. A REDUCE by more than the level holds removes it
    $display("\n[T14] REDUCE by more than the level holds removes it");
    strobes_before = tob_updated_count[4];
    send(4, SIDE_BID, 32'd450, 32'd99, MSG_REDUCE, 16'hE009);   // 450 holds 3
    expect_depth(4, SIDE_BID, 1, 32'd0, 32'd0);
    check_int("asset4 NO strobe (below top)", tob_updated_count[4] - strobes_before, 0);
    send(4, SIDE_BID, 32'd500, 32'd100, MSG_REDUCE, 16'hE00A);  // the top holds 7
    expect_tob_bid(4, 32'd0, 32'd0);
    expect_depth(4, SIDE_BID, 0, 32'd0, 32'd0);
    check_int("asset4 strobe count +1 (top gone)", tob_updated_count[4] - strobes_before, 1);

    // T15. MSG_DELETE and MSG_RSVD change nothing
    $display("\n[T15] MSG_DELETE and MSG_RSVD are ignored");
    send(4, SIDE_ASK, 32'd700, 32'd5, MSG_ADD, 16'hE00B);
    strobes_before = tob_updated_count[4];
    misses_before  = int'(reduce_miss_count);
    send(4, SIDE_ASK, 32'd700, 32'd5, MSG_DELETE, 16'hE00C);
    send(4, SIDE_ASK, 32'd700, 32'd1, MSG_RSVD,   16'hE00D);
    send(4, SIDE_ASK, 32'd650, 32'd1, MSG_DELETE, 16'hE00E);  // a price not in the book
    expect_tob_ask(4, 32'd700, 32'd5);
    expect_depth(4, SIDE_ASK, 1, 32'd0, 32'd0);
    check_int("asset4 NO strobe (ignored types)", tob_updated_count[4] - strobes_before, 0);
    check_int("ignored types are not REDUCE misses", int'(reduce_miss_count) - misses_before, 0);

    // T16. An update sent while the book is busy waits and is then applied
    $display("\n[T16] Second update while the book is busy is held, then applied");
    begin
      int stalls_first, stalls_second;
      push(4, SIDE_ASK, 32'd710, 32'd1, MSG_ADD, 16'hE00F, stalls_first);   // deep, taken at once
      push(4, SIDE_ASK, 32'd690, 32'd2, MSG_ADD, 16'hE010, stalls_second);  // new top, must wait
      repeat (30) @(posedge core_clk);
      check_int("first update not stalled", stalls_first, 0);
      check_int("second update was stalled", (stalls_second > 0) ? 1 : 0, 1);
    end
    expect_tob_ask(4, 32'd690, 32'd2);
    expect_depth(4, SIDE_ASK, 0, 32'd690, 32'd2);
    expect_depth(4, SIDE_ASK, 1, 32'd700, 32'd5);
    expect_depth(4, SIDE_ASK, 2, 32'd710, 32'd1);

    // T17. A REDUCE of a level that fell off a full side is a miss
    $display("\n[T17] REDUCE of a level that fell off a full side is a miss");

    // After T10 asset3 bid holds prices 17 down to 2. Price 1 was pushed out and is gone.
    misses_before = int'(reduce_miss_count);
    send(3, SIDE_BID, 32'd1, 32'd10, MSG_REDUCE, 16'hE011);
    check_int("forgotten level: miss counted", int'(reduce_miss_count) - misses_before, 1);
    expect_depth(3, SIDE_BID, 0,  32'd17, 32'd100);
    expect_depth(3, SIDE_BID, 15, 32'd2,  32'd100);

    // T18. A price worse than every level of a full side is rejected, and a removal from a
    // full side moves every level up and empties the bottom one
    $display("\n[T18] Full side: worse ADD rejected, removal empties the bottom level");
    send(3, SIDE_BID, 32'd1, 32'd7, MSG_ADD, 16'hE012);
    expect_tob_bid(3, 32'd17, 32'd100);
    expect_depth(3, SIDE_BID, 1,  32'd16, 32'd100);
    expect_depth(3, SIDE_BID, 15, 32'd2,  32'd100);
    send(3, SIDE_BID, 32'd17, 32'd100, MSG_REDUCE, 16'hE013);
    expect_tob_bid(3, 32'd16, 32'd100);
    expect_depth(3, SIDE_BID, 14, 32'd2,  32'd100);
    expect_depth(3, SIDE_BID, 15, 32'd0,  32'd0);

    // T19. Full-width values on every asset and side. The asks of assets 1 and 4 still hold
    // small prices, which would stay better than the patterns, so they are removed first.
    $display("\n[T19] Full-width price, quantity and timestamp on every asset and side");
    misses_before = int'(reduce_miss_count);
    send(1, SIDE_ASK, 32'd199, 32'hFFFF_FFFF, MSG_REDUCE, 16'hF001);
    send(1, SIDE_ASK, 32'd200, 32'hFFFF_FFFF, MSG_REDUCE, 16'hF002);
    send(1, SIDE_ASK, 32'd201, 32'hFFFF_FFFF, MSG_REDUCE, 16'hF003);
    send(4, SIDE_ASK, 32'd690, 32'hFFFF_FFFF, MSG_REDUCE, 16'hF004);
    send(4, SIDE_ASK, 32'd700, 32'hFFFF_FFFF, MSG_REDUCE, 16'hF005);
    send(4, SIDE_ASK, 32'd710, 32'hFFFF_FFFF, MSG_REDUCE, 16'hF006);
    expect_tob_ask(1, 32'd0, 32'd0);
    expect_tob_ask(4, 32'd0, 32'd0);
    check_int("T19 cleanup REDUCEs are not misses", int'(reduce_miss_count) - misses_before, 0);
    for (int a = 0; a < NUM_ASSETS; a++) begin
      wide_walk(a, SIDE_BID);
      wide_walk(a, SIDE_ASK);
    end

    // T20. An update for an asset the book does not hold is dropped, whatever bits of
    // symbol_id are set, and is not a REDUCE miss. Each push is taken at once and tready is
    // high again right after it.
    $display("\n[T20] Updates for assets 5 and up are dropped");
    misses_before  = int'(reduce_miss_count);
    strobes_before = 0;
    for (int unsigned a = 0; a < NUM_ASSETS; a++) begin
      strobes_before += tob_updated_count[a];
    end
    begin
      automatic int          dropped_syms [8] = '{5, 7, 8, 16, 32, 64, 128, 255};
      automatic int          stall_count;
      automatic int unsigned strobes_after = 0;
      foreach (dropped_syms[i]) begin
        // A bid ADD at a price above every book would become a top if it were applied
        push(dropped_syms[i], SIDE_BID, 32'hDEAD_BEEF, 32'd5, MSG_ADD, 16'hF100, stall_count);
        check_int($sformatf("T20 symbol %0d taken at once", dropped_syms[i]), stall_count, 0);
        check_int($sformatf("T20 symbol %0d tready high after", dropped_syms[i]),
                  int'(s_axis_tready), 1);
        push(dropped_syms[i], SIDE_ASK, 32'd1, 32'd5, MSG_REDUCE, 16'hF101, stall_count);
        check_int($sformatf("T20 symbol %0d REDUCE taken at once", dropped_syms[i]), stall_count, 0);
      end
      repeat (30) @(posedge core_clk);
      for (int unsigned a = 0; a < NUM_ASSETS; a++) begin
        strobes_after += tob_updated_count[a];
      end
      check_int("T20 no tob strobe", strobes_after - strobes_before, 0);
    end
    check_int("T20 dropped REDUCEs are not misses", int'(reduce_miss_count) - misses_before, 0);
    check_int("T20 book_busy idle", int'(book_busy), 0);
    expect_tob_bid(0, 32'd100, 32'd6);
    expect_tob_bid(3, 32'd16, 32'd100);  // T19 pushed price 2 off the full side

    // T21. A REDUCE miss on an empty side counts up to 0xFFFF and stays there, with no wrap to 0.
    // The loop sends every miss for real, so it takes about 65,000 updates. A reset then clears
    // the count and empties the book.
    $display("\n[T21] reduce_miss_count saturates at 0xFFFF, a reset clears it and empties the book");
    begin
      automatic int stall_count;
      for (int unsigned n = 0; n < 65540; n++) begin
        push(0, SIDE_ASK, 32'd1, 32'd1, MSG_REDUCE, 16'hF200, stall_count);
      end
      repeat (30) @(posedge core_clk);
      check_hex("T21 reduce_miss_count saturated", 64'(reduce_miss_count), 64'h0000_FFFF);
      push(0, SIDE_ASK, 32'd1, 32'd1, MSG_REDUCE, 16'hF201, stall_count);
      repeat (30) @(posedge core_clk);
      check_hex("T21 one more miss stays at 0xFFFF", 64'(reduce_miss_count), 64'h0000_FFFF);
    end
    check_int("T21 book not empty before the reset", (used_entries() > 0) ? 1 : 0, 1);
    @(negedge core_clk);
    core_rst_n = 1'b0;
    repeat (3) @(posedge core_clk);
    @(negedge core_clk);
    core_rst_n = 1'b1;
    repeat (3) @(posedge core_clk);
    check_int("T21 reset clears reduce_miss_count", int'(reduce_miss_count), 0);
    check_int("T21 s_axis_tready high after reset", int'(s_axis_tready), 1);
    check_int("T21 book_busy idle after reset", int'(book_busy), 0);
    check_int("T21 reset empties the book", used_entries(), 0);
    send(3, SIDE_BID, 32'd5, 32'd7, MSG_ADD, 16'hF202);
    expect_tob_bid(3, 32'd5, 32'd7);
    expect_depth(3, SIDE_BID, 1, 32'd0, 32'd0);

    // T22. A reset of one cycle, started at each point of an update, leaves nothing behind.
    // The extra ADD goes to asset 1 and the reset starts delay cycles after it is taken.
    $display("\n[T22] A reset of one cycle empties the book at any point of an update");
    begin
      automatic int bad = 0;
      automatic int stall_count;
      for (int delay = 0; delay < 12; delay++) begin
        send(1, SIDE_BID, 32'd50, 32'd10, MSG_ADD, 16'hF300);
        send(1, SIDE_BID, 32'd60, 32'd10, MSG_ADD, 16'hF301);
        send(4, SIDE_ASK, 32'd70, 32'd10, MSG_ADD, 16'hF302);
        push(1, SIDE_BID, 32'd65, 32'd10, MSG_ADD, 16'hF303, stall_count);
        repeat (delay) @(negedge core_clk);
        core_rst_n = 1'b0;  // low for exactly one rising edge
        @(negedge core_clk);
        core_rst_n = 1'b1;
        repeat (4) @(posedge core_clk);
        if (used_entries() != 0 || s_axis_tready !== 1'b1 || book_busy !== '0) begin
          bad++;
        end
      end
      check_int("T22 iterations with anything left after a one cycle reset", bad, 0);
    end
    send(2, SIDE_BID, 32'd80, 32'd3, MSG_ADD, 16'hF304);
    expect_tob_bid(2, 32'd80, 32'd3);

    // T23. Every bit of the price compares, the quantity compare, the sum and the difference.
    // Asset 0 has been empty since the last reset of T22.
    $display("\n[T23] Prices and quantities that differ only above each bit");
    check_int("T23 asset0 bid side empty", int'(level_wrong(SIDE_BID, 0, 32'd0, 32'd0)), 0);
    check_int("T23 asset0 ask side empty", int'(level_wrong(SIDE_ASK, 0, 32'd0, 32'd0)), 0);
    begin
      int bad_bid;
      int bad_ask;
      bit_walk(SIDE_BID, bad_bid);
      bit_walk(SIDE_ASK, bad_ask);
      check_int("T23 bid steps that went wrong", bad_bid, 0);
      check_int("T23 ask steps that went wrong", bad_ask, 0);
    end

    // Summary
    $display("\n==================================================");
    $display("  order_book_array_tb : %0d checks, %0d failures", checks, errors);
    $display("==================================================");
    if (errors == 0) begin
      $display("  RESULT: ALL TESTS PASSED");
      $finish;
    end else begin
      $display("  RESULT: TESTBENCH FAILED");
      $fatal(1, "%0d check(s) failed", errors);
    end
  end

  // Watchdog, something hung if the run goes far past its length
  initial begin
    #6000000;
    $display("  [FAIL] watchdog timeout");
    $fatal(1, "watchdog timeout");
  end

endmodule
