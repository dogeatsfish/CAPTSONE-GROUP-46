//==============================================================================
// commontrader_replay_tb
//
// Replays recorded market data through the whole chip and checks the top of book and every
// OUCH order it sends.
//
// The frames and the reference top of book come from verif/tools/csv_to_itch.py, which reads
// sw/data_pipeline/data/synthetic_mbo_stream.csv. The script owns the mapping from the
// recording to ITCH messages (see rtl/README.md, "Wire format"). The feed keeps at most one
// live order per side, so only level 0 of each book is used. Book depth is the job of
// order_book_crv_tb.
//
// Each frame is sent as ITCH over MoldUDP64, UDP, IPv4 and Ethernet at the RGMII RX pins.
// After each frame the bench compares the top of book of every asset with the reference.
// Every OUCH frame at the RGMII TX pins is captured and decoded. Two monitors count RX FIFO
// and parser stalls over the whole replay.
//
// Tests
//   R1  every frame is accepted, with no RX FIFO back-pressure and no parser stall
//   R2  the top of book matches the reference after every frame, for every asset
//   R3  the TX FIFO never overflows
//   R4  the timestamp wrap flag agrees with the elapsed time
//   R5  the replay produces at least one OUCH order
//   R6  every OUCH frame decodes cleanly, its quantity and latency bound are met, and it carries
//       the side, quantity, symbol, price, UserRefNum and latency of the accepted order
//   R7  no accepted order is left without a frame
//   R8  the cash and positions of the portfolio match the accepted orders
//
// A frame that fails a check prints [FAIL] with its index.
// The replay is 400 market events in 50 frames, and a 500 ms watchdog stops a hung run.
// See TODO.md, "Symbol identity".
//==============================================================================

`timescale 1ns/1ps

module commontrader_replay_tb
  import ct_pkg::*;
  import ct_tb_pkg::*;
;

  // Stimulus files, overridden by the plusargs +FRAMES, +LENS and +TOB
  localparam int MAX_BYTES  = 8388608;
  localparam int MAX_FRAMES = 16384;

  localparam logic [63:0] REPLAY_CASH = 64'd100_000_000_000;  // starting cash of the DUT build

  string frames_path = "verif/build/replay/replay_frames.hex";  // every frame, byte by byte
  string lens_path   = "verif/build/replay/replay_lens.hex";    // length of each frame in bytes
  string tob_path    = "verif/build/replay/replay_tob.hex";     // reference top of book per frame
  int plusarg_found;  // return of $value$plusargs, which the bench does not need

  logic [7:0]   frame_bytes [0:MAX_BYTES-1];
  logic [15:0]  frame_lens  [0:MAX_FRAMES-1];
  logic [127:0] exp_tob     [0:MAX_FRAMES*NUM_ASSETS-1];  // {bid price, bid qty, ask price, ask qty}

  int  frame_count;                  // frames in the replay
  real last_valid_mid [NUM_ASSETS];  // last mid price seen with both sides present

  // Clocks and reset
  logic sys_clk_p;
  logic sys_clk_n;
  logic sys_rst_n;
  logic rgmii_rx_clk;

  initial begin
    sys_clk_p = 1'b0;
  end

  always #2.5 sys_clk_p = ~sys_clk_p;  // 200 MHz differential clock

  assign sys_clk_n = ~sys_clk_p;

  initial begin
    rgmii_rx_clk = 1'b0;
  end

  always #4 rgmii_rx_clk = ~rgmii_rx_clk;  // 125 MHz

  // DUT
  logic [3:0]  rgmii_rxd;
  logic        rgmii_rx_ctl;
  logic        rgmii_tx_clk;
  logic [3:0]  rgmii_txd;
  logic        rgmii_tx_ctl;
  logic        hw_kill_switch_n;  // the board key idles high
  logic [15:0] order_drop_count;
  logic        tx_fifo_overflow;
  logic        ts_wrapped;

  logic        eth_phy_rst_n;
  logic        led_heartbeat_n;
  logic        led_kill_n;
  logic        led_drop_n;
  logic        led_overflow_n;

  commontrader_top #(
    .ENGINE_THRESHOLD(10),
    .ENGINE_SKEW_SHIFT(0),
    .ENGINE_RATE_LIMIT(1000),
    .RISK_RATE_TOKENS(1000),
    .RISK_RATE_PERIOD(25_000),
    .TOP_INITIAL_CASH(REPLAY_CASH),
    .SIM_FAST_TIMERS(1'b1)  // reset timers in microseconds, clk_rst_gen_tb covers the real ones
  ) dut (
    .sys_clk_p        (sys_clk_p),
    .sys_clk_n        (sys_clk_n),
    .sys_rst_n        (sys_rst_n),
    .rgmii_rx_clk     (rgmii_rx_clk),
    .rgmii_rxd        (rgmii_rxd),
    .rgmii_rx_ctl     (rgmii_rx_ctl),
    .rgmii_tx_clk     (rgmii_tx_clk),
    .rgmii_txd        (rgmii_txd),
    .rgmii_tx_ctl     (rgmii_tx_ctl),
    .hw_kill_switch_n (hw_kill_switch_n),
    .eth_phy_rst_n    (eth_phy_rst_n),
    .led_heartbeat_n  (led_heartbeat_n),
    .led_kill_n       (led_kill_n),
    .led_drop_n       (led_drop_n),
    .led_overflow_n   (led_overflow_n),
    .led_rx_bad       ()
  );

  assign order_drop_count = dut.order_drop_count;
  assign tx_fifo_overflow = dut.tx_fifo_overflow;
  assign ts_wrapped       = dut.ts_wrapped;

  // Failure and order counts that the tests read at the end
  int unsigned tob_mismatch_frames = 0;  // frames with a top of book mismatch
  int unsigned orders_out          = 0;  // OUCH orders captured

  // Flow-control monitors. They are counters because a flag set by a monitor and read by the
  // main process can optimise to a stale copy and pass vacuously.
  int rx_fifo_stall_count;  // RX MAC data refused by the RX FIFO
  int book_stall_count;     // parser update refused by the order book

  initial begin
    rx_fifo_stall_count = 0;
    book_stall_count    = 0;
  end

  always @(negedge rgmii_rx_clk) begin
    if (sys_rst_n && dut.mac_tvalid && !dut.rx_fifo_wr_ready) begin
      rx_fifo_stall_count++;
    end
  end

  always @(negedge dut.core_clk) begin
    if (dut.core_rst_n && dut.upd_tvalid && !dut.upd_tready) begin
      book_stall_count++;
    end
  end

  // Egress capture. The monitor collects every frame at the RGMII TX pins for R5 and R6.
  rgmii_tx_monitor u_txmon (
    .clk    (rgmii_tx_clk),
    .txd    (rgmii_txd),
    .tx_ctl (rgmii_tx_ctl)
  );

  int unsigned frame_defects = 0;  // OUCH frames with at least one failed check

  // Upper edge of the latency window, set in the main process. The gateway holds an order until
  // its frame is judged good, so the latency from the parser stamp includes the rest of the frame.
  int lat_max_held = LAT_MAX;

  // Per-order latency bound taken from the order's own frame
  lat_tracker lat = new();

  // Each accepted order, compared with its frame at the pins
  order_scoreboard orders = new(longint'(REPLAY_CASH));

  always @(negedge dut.core_clk) begin
    if (dut.core_rst_n) begin
      lat.clk(dut.tx_tvalid, dut.trade_tready, $realtime);
      if (dut.tx_tvalid && dut.trade_tready) begin
        orders.accept(trade_t'(dut.tx_tdata), dut.tx_tuser, dut.timestamp_now);
      end
    end
  end

  // Drains the monitor and checks each captured frame. Called from the main process only.
  task automatic check_egress();
    egress_frame fr;
    ouch_enter_t o;
    string       errs[$];
    string       sym;
    string       lat_msg;
    string       order_msg;
    while (u_txmon.frames.size() > 0) begin
      fr = u_txmon.frames.pop_front();
      orders_out++;
      checks += check_egress_frame(fr, dut.DST_MAC, o, errs);

      // The bench's own checks run only on a frame that decodes cleanly
      if (errs.size() == 0) begin
        checks++;
        if (o.qty > LOT_SIZE) begin
          errs.push_back($sformatf("quantity %0d above LOT_SIZE %0d", o.qty, LOT_SIZE));
        end
        checks++;
        order_msg = orders.check(o);
        if (order_msg != "") begin
          errs.push_back(order_msg);
        end
        checks++;
        if (int'(o.latency) < LAT_MIN || int'(o.latency) > lat_max_held) begin
          errs.push_back($sformatf("latency %0d ticks outside [%0d, %0d]",
                                   o.latency, LAT_MIN, lat_max_held));
        end
        checks++;
        lat_msg = lat.check(int'(o.latency));
        if (lat_msg != "") begin
          errs.push_back(lat_msg);
        end
      end else begin
        lat.skip();
        orders.skip();
      end

      if (errs.size() != 0) begin
        errors++;
        frame_defects++;
        foreach (errs[i]) begin
          $display("  [FAIL] OUCH frame %0d: %s", orders_out, errs[i]);
        end
      end
      sym = "";
      for (int i = 7; i >= 0; i--) begin
        if (o.symbol[i*8 +: 8] != 8'h20 && o.symbol[i*8 +: 8] != 8'h00) begin
          sym = {sym, string'(o.symbol[i*8 +: 8])};
        end
      end
      $display("  [OUCH #%0d] ENTER ref=%0d side=%c qty=%0d symbol=%s price=%.4f latency=%0d",
               orders_out, o.userref, o.side, o.qty, sym,
               real'(o.price) / 10000.0, o.latency);
    end
  endtask

  // Sends one byte as two RGMII nibbles. They change mid-phase and never on the clock edge,
  // because driving on the edge races the DUT's capture flops and the simulators resolve it differently.
  task automatic send_byte(input logic [7:0] data);
    @(negedge rgmii_rx_clk);
    #2;
    rgmii_rxd    = data[3:0];
    rgmii_rx_ctl = 1'b1;
    @(posedge rgmii_rx_clk);
    #2;
    rgmii_rxd    = data[7:4];
    rgmii_rx_ctl = 1'b1;
  endtask

  // Sends one pre-built frame from the hex file. The preamble and SFD are added here.
  task automatic send_frame(input int offset, input int len);
    realtime first_time;
    first_time = $realtime;
    for (int i = 0; i < 7; i++) begin
      send_byte(8'h55);
    end
    send_byte(8'hD5);
    for (int i = 0; i < len; i++) begin
      send_byte(frame_bytes[offset + i]);
    end
    @(negedge rgmii_rx_clk);
    #2;
    rgmii_rx_ctl = 1'b0;
    rgmii_rxd    = 4'h0;
    lat.frame(first_time, $realtime);
    repeat (12) @(posedge rgmii_rx_clk);  // inter-frame gap
  endtask

  // R2. Compares the top of book of every asset with the reference of this frame.
  task automatic check_tob(input int frame_idx);
    logic [127:0] exp_row;
    bit           bad;
    bad = 1'b0;
    for (int a = 0; a < NUM_ASSETS; a++) begin
      exp_row = exp_tob[frame_idx * NUM_ASSETS + a];

      // Mid price for the portfolio summary, updated only while both sides have a price
      if (dut.tob_bid_price[a] != 0 && dut.tob_ask_price[a] != 0) begin
        last_valid_mid[a] = (real'(dut.tob_bid_price[a]) + real'(dut.tob_ask_price[a])) / 20000.0;
      end

      if (dut.tob_bid_price[a] !== exp_row[127:96] ||
          dut.tob_bid_qty  [a] !== exp_row[95:64]  ||
          dut.tob_ask_price[a] !== exp_row[63:32]  ||
          dut.tob_ask_qty  [a] !== exp_row[31:0]) begin
        if (!bad) begin
          errors++;
          bad = 1'b1;
        end
        $display("  [FAIL] frame %0d asset %0d ToB: got {%0d,%0d / %0d,%0d} expected {%0d,%0d / %0d,%0d}",
                 frame_idx, a,
                 dut.tob_bid_price[a], dut.tob_bid_qty[a],
                 dut.tob_ask_price[a], dut.tob_ask_qty[a],
                 exp_row[127:96], exp_row[95:64], exp_row[63:32], exp_row[31:0]);
      end
    end
    checks++;
    if (bad) begin
      tob_mismatch_frames++;
    end
  endtask

  // Main process. Loads the files, replays every frame, then runs the tests R1 to R8.
  initial begin
    int      offset;
    int      exp_wrap;
    realtime start_time;
    string   portfolio_msg;

    plusarg_found = $value$plusargs("FRAMES=%s", frames_path);
    plusarg_found = $value$plusargs("LENS=%s",   lens_path);
    plusarg_found = $value$plusargs("TOB=%s",    tob_path);

    for (int i = 0; i < MAX_FRAMES; i++) begin
      frame_lens[i] = 16'd0;
    end

    $readmemh(frames_path, frame_bytes);
    $readmemh(lens_path,   frame_lens);
    $readmemh(tob_path,    exp_tob);

    frame_count = 0;
    for (int i = 0; i < MAX_FRAMES; i++) begin
      if (frame_lens[i] != 16'd0) begin
        frame_count++;
      end else begin
        break;
      end
    end

    $display("\n==============================================================");
    $display(" CommonTrader market-data replay");
    $display("   frames = %0d, source = %s", frame_count, frames_path);
    $display("==============================================================");

    // The latency window grows by the wire time of the longest frame, 8 ns per byte
    begin
      int max_len;
      max_len = 0;
      for (int i = 0; i < frame_count; i++) begin
        if (int'(frame_lens[i]) > max_len) begin
          max_len = int'(frame_lens[i]);
        end
      end
      lat_max_held = LAT_MAX + int'(real'(max_len + 24) * 8.0 / CORE_PERIOD_NS) + 1;
      $display("   latency window = [%0d, %0d] ticks (longest frame %0d bytes)",
               LAT_MIN, lat_max_held, max_len);
    end

    if (frame_count == 0) begin
      $display("  [FAIL] no frames loaded -- run verif/tools/csv_to_itch.py first");
      $display("  commontrader_replay_tb : 1 checks, 1 failures");
      $display("  RESULT: 1 FAILURE(S)");
      $finish;
    end

    sys_rst_n        = 1'b0;
    rgmii_rxd        = 4'h0;
    rgmii_rx_ctl     = 1'b0;
    hw_kill_switch_n = 1'b1;  // kill is not asserted

    #10_000;  // reset held 10 us, longer than the 5 us debounce of SIM_FAST_TIMERS
    sys_rst_n = 1'b1;

    // The timestamp counter starts when the core leaves reset. The RX and TX MACs leave reset
    // about 5 us later, once the parser has cleared its order table.
    wait (dut.core_rst_n);
    start_time = $realtime;
    wait (dut.phy_rst_n);
    @(posedge dut.core_clk);

    // Replay. Each frame is followed by the checks of R2 and the egress decode of R6.
    offset = 0;
    for (int f = 0; f < frame_count; f++) begin
      send_frame(offset, int'(frame_lens[f]));
      offset += int'(frame_lens[f]);

      // The parser sends an update within 5 core cycles of the message end and the book takes 10.
      // So 40 RGMII cycles (320 ns) leave the last message of the frame committed.
      repeat (40) @(posedge rgmii_rx_clk);
      check_tob(f);
      check_egress();
    end

    repeat (400) @(posedge rgmii_rx_clk);  // drain any order still in flight
    check_egress();

    $display("\n  replayed %0d frames, %0d bytes", frame_count, offset);
    $display("  outbound OUCH orders generated: %0d", orders_out);
    $display("  %s", lat.report());

    // Portfolio summary, for the reader and not checked
    $display("\n==============================================================");
    $display("  Portfolio State Summary");
    $display("==============================================================");
    $display("  Available Cash : $%.2f", real'(dut.u_portfolio.m_portfolio_state.available_cash) / 10000.0);
    $display("  ------------------------------------------------------------");
    $display("  Asset | Position | Total Value | Realized PnL | Unrealized PnL | Avg Entry | Cur Mid");
    $display("  --------------------------------------------------------------------------------------");
    for (int i = 0; i < NUM_ASSETS; i++) begin
      automatic string sym            = "";
      automatic real   avg_entry      = real'(dut.u_portfolio.m_portfolio_state.assets[i].avg_entry_price) / 10000.0;
      automatic real   current_mid    = last_valid_mid[i];
      automatic real   unrealized_pnl = 0.0;

      if (dut.u_portfolio.m_portfolio_state.assets[i].net_position > 0) begin
        unrealized_pnl = (current_mid - avg_entry) * real'(dut.u_portfolio.m_portfolio_state.assets[i].net_position);
      end else if (dut.u_portfolio.m_portfolio_state.assets[i].net_position < 0) begin
        unrealized_pnl = (avg_entry - current_mid) * real'(-dut.u_portfolio.m_portfolio_state.assets[i].net_position);
      end

      case (i)
        0: sym = "AAPL";
        1: sym = "MSFT";
        2: sym = "AMZN";
        3: sym = "GOOG";
        4: sym = "TSLA";
      endcase
      $display("  %-5s | %8d | %11.2f | %12.2f | %14.2f | %9.4f | %7.4f",
               sym,
               dut.u_portfolio.m_portfolio_state.assets[i].net_position,
               real'(dut.u_portfolio.m_portfolio_state.assets[i].total_position_value) / 10000.0,
               real'(dut.u_portfolio.m_portfolio_state.assets[i].realized_pnl) / 10000.0,
               unrealized_pnl,
               avg_entry,
               current_mid);
    end
    $display("==============================================================\n");

    // R1. No RX FIFO back-pressure and no parser stall
    check_int("R1 RX CDC FIFO never back-pressured", rx_fifo_stall_count,    0);
    check_int("R1 Order Book never stalled parser",  book_stall_count,       0);

    // R2. No frame had a top of book mismatch
    check_int("R2 frames with a ToB mismatch",       tob_mismatch_frames,    0);

    // R3. The TX FIFO never overflowed
    check_int("R3 TX CDC FIFO never overflowed",     int'(tx_fifo_overflow), 0);

    // R4. The wrap flag is set exactly when the replay outlasts the 16-bit counter. Within 1 us
    // of the wrap point the reset release alignment decides it, so the check is skipped there.
    begin
      realtime elapsed, wrap_ns;  // time since the core reset released, wrap time of the 16-bit counter
      elapsed = $realtime - start_time;
      wrap_ns = 65536.0 * CORE_PERIOD_NS;
      $display("  elapsed %0.1f us, counter range %0.1f us", elapsed / 1000.0, wrap_ns / 1000.0);
      if (elapsed > wrap_ns - 1000.0 && elapsed < wrap_ns + 1000.0) begin
        $display("  [skip] R4: elapsed time is within 1 us of the wrap point");
      end else begin
        exp_wrap = (elapsed > wrap_ns) ? 1 : 0;
        check_int("R4 timestamp wrap flag matches elapsed time",
                  int'(ts_wrapped), exp_wrap);
      end
    end

    // R5. The replay produced at least one OUCH order
    checks++;
    if (orders_out == 0) begin
      errors++;
      $display("  [FAIL] R5 replay produced no OUCH orders");
    end else begin
      $display("  [ ok ] %-46s %0d", "R5 OUCH orders produced", orders_out);
    end

    // R6. No OUCH frame had a defect
    check_int("R6 OUCH frames with a defect",        frame_defects,          0);

    // R7 and R8. Every accepted order left as a frame, and the portfolio agrees with them
    check_int("R7 accepted orders without a frame",  orders.waiting(),       0);
    portfolio_msg = orders.portfolio_error(dut.portfolio);
    check("R8 portfolio matches the accepted orders", portfolio_msg == "", portfolio_msg);

    $display("\n==============================================================");
    $display("  commontrader_replay_tb : %0d checks, %0d failures", checks, errors);
    if (errors == 0) begin
      $display("  RESULT: ALL TESTS PASSED");
    end else begin
      $display("  RESULT: %0d FAILURE(S)", errors);
    end
    $display("==============================================================\n");
    $finish;
  end

  // Watchdog
  initial begin
    #500_000_000;
    $display("  [FAIL] watchdog timeout");
    $display("  commontrader_replay_tb : %0d checks, %0d failures", checks, errors + 1);
    $display("  RESULT: TIMEOUT");
    $finish;
  end

endmodule
