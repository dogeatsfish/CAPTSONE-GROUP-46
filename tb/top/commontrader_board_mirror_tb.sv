//==============================================================================
// commontrader_board_mirror_tb  -  the board build, fed what the software sends
//
// The other system benches tune the top (lower thresholds, more tokens, fast
// reset timers) so they can exercise a lot in little simulated time. This one
// instantiates commontrader_top with NO parameter overrides, the same
// configuration synthesis builds, and drives it with the exact frames the
// software sends to the board (`make run SCALE=1.0 ITCH_ADDR=192.168.0.1`).
//
// Stimulus: sim/board_mirror/{frames,lens,gaps}.hex, written by
// sim/tools/itch_dump.cpp, which encodes with the software's own
// sw/engine/network/src/protocol.cpp. Default input is the first 60 records of
// sw/data_pipeline/data/synthetic_mbo_stream.bin (the `make run` default file).
// See sim/board_mirror/meta.txt for what is in the checked-in set.
//
// Output: every OUCH frame at the RGMII TX pins is decoded here and also
// written to sim/xsim_board_mirror/board_mirror_capture.txt (one frame per line, prefixed
// with the index of the last ITCH frame sent before the OUCH frame started).
// sim/tools/ouch_decode.cpp decodes that capture with the software's own
// protocol::from_ouch(); its output, frozen, is sim/board_mirror/golden.txt.
// This bench compares its own decode against that file line by line, so a
// change in what the board would send, or in what the software can parse,
// shows up as a failure. Regenerate with `sim/tools/board_mirror.sh` after an
// intended change (README section "board_mirror").
//
// WHERE THIS DIFFERS FROM THE BOARD
//   Pacing. At SCALE 1.0 the software sleeps seconds between records, and a
//   second of full-chip simulation takes hours. The stimulus caps each gap
//   (itch_dump --max-gap-us, 50 us by default) and also carries the SW's real
//   gap. Two pieces of state depend on elapsed time:
//     - the risk gateway's token bucket (RISK_RATE_TOKENS = 16, one token back
//       per ms). On the board it is full again after any gap of 16 ms or more,
//       so no order is ever refused for lack of a token. Here, after a capped
//       gap, the bench keeps idling while the bucket is empty, until the SW gap
//       is used up. One ITCH message per frame means at most one order per
//       frame, so one token is enough and the gateway decides exactly as on
//       the board. Once the first 16 tokens are spent this costs up to 1 ms of
//       simulated time per order. M5 checks no order was dropped for an empty
//       bucket.
//     - the alpha engine's per-asset RATE_LIMIT (25,000 cycles, 111 us),
//       compared on the 16-bit wrapping timestamp (291 us range). For gaps
//       longer than 291 us the outcome depends on where in the wrap the next
//       order lands. On the board that is not reproducible; here it is fixed
//       by the simulated gaps. See TODO.md, "Alpha rate limit uses a wrapping timestamp".
//   Reset. The real reset timers run (about 22 ms of simulated time before the
//   first frame), so this bench is slower than the others.
//   Headers the kernel writes (IP Identification, UDP source port) follow
//   Linux's usual choices; the parser checks neither.
//
// Checks:
//   M1  every ITCH message reached the order book (one per frame)
//   M2  no rx_error, no parser_error
//   M3  RX CDC FIFO never back-pressured, TX FIFO never overflowed, no order
//       dropped at the TX generator
//   M4  every OUCH frame decodes cleanly (ct_tb_pkg::check_egress_frame),
//       quantity 1..LOT_SIZE, UserRefNum increasing, latency in the window
//   M5  OUCH frames at the pins == orders approved by the gateway; the
//       gateway made no rate-limit drop (see above)
//   M6  at least one OUCH order
//   M7  the decoded orders match sim/board_mirror/golden.txt, line for line
//==============================================================================

`timescale 1ns/1ps

module commontrader_board_mirror_tb
  import ct_pkg::*;
  import ct_tb_pkg::*;
;

  //--------------------------------------------------------------------------
  // Files (override with +FRAMES=... etc.)
  //--------------------------------------------------------------------------
  localparam int MAX_BYTES  = 1048576;
  localparam int MAX_FRAMES = 8192;

  string f_frames  = "sim/board_mirror/frames.hex";
  string f_lens    = "sim/board_mirror/lens.hex";
  string f_gaps    = "sim/board_mirror/gaps.hex";
  string f_golden  = "sim/board_mirror/golden.txt";
  // Relative to xsim's working directory, sim/xsim_board_mirror/.
  string f_capture = "board_mirror_capture.txt";

  logic [7:0]  fr_bytes [0:MAX_BYTES-1];
  logic [15:0] fr_lens  [0:MAX_FRAMES-1];
  logic [63:0] fr_gaps  [0:MAX_FRAMES-1];   // {SW gap, capped gap}, RGMII cycles
  int          n_frames;

  //--------------------------------------------------------------------------
  // Clocks
  //--------------------------------------------------------------------------
  logic sys_clk_p;
  logic sys_clk_n;
  logic sys_rst_n;
  logic rgmii_rx_clk;

  initial sys_clk_p = 1'b0;
  always #2.5 sys_clk_p = ~sys_clk_p;        // 200 MHz board oscillator
  assign sys_clk_n = ~sys_clk_p;

  initial rgmii_rx_clk = 1'b0;
  always #4 rgmii_rx_clk = ~rgmii_rx_clk;    // 125 MHz from the PHY

  //--------------------------------------------------------------------------
  // DUT: no parameter overrides.
  //--------------------------------------------------------------------------
  logic [3:0] rgmii_rxd;
  logic       rgmii_rx_ctl;
  logic       rgmii_tx_clk;
  logic [3:0] rgmii_txd;
  logic       rgmii_tx_ctl;
  logic       hw_kill_switch_n;
  logic       eth_phy_rst_n;
  logic       led_heartbeat_n;
  logic       led_kill_n;
  logic       led_drop_n;
  logic       led_overflow_n;

  commontrader_top dut (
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
    .led_overflow_n   (led_overflow_n)
  );

  //--------------------------------------------------------------------------
  // Scoreboard
  //--------------------------------------------------------------------------
  int unsigned checks = 0;
  int unsigned errors = 0;

  task automatic check_int(input string name, input int got, input int exp);
    checks++;
    if (got !== exp) begin
      errors++;
      $display("  [FAIL] %-46s got %0d, expected %0d", name, got, exp);
    end else begin
      $display("  [ ok ] %-46s %0d", name, got);
    end
  endtask

  //--------------------------------------------------------------------------
  // Monitors. Counters, not flags (see commontrader_replay_tb).
  //--------------------------------------------------------------------------
  int n_book_msgs     = 0;   // ITCH messages accepted by the order book
  int n_parser_err    = 0;
  int n_rx_err        = 0;
  int n_rx_fifo_stall = 0;
  int n_alpha_orders  = 0;   // alpha engine order strobes
  int n_approved      = 0;   // gateway approvals
  int n_rate_drops    = 0;   // gateway drops for an empty token bucket

  always @(posedge dut.core_clk) if (dut.core_rst_n) begin
    if (dut.upd_tvalid && dut.upd_tready) n_book_msgs++;
    if (dut.parser_error)                 n_parser_err++;
    if (dut.rx_error_sync)                n_rx_err++;
    if (dut.order_tvalid)                 n_alpha_orders++;
    if (dut.tx_tvalid)                    n_approved++;
    if (dut.u_risk.tvalid[3] && dut.u_risk.viol_rate_limit[3]) n_rate_drops++;
  end

  always @(negedge rgmii_rx_clk)
    if (dut.phy_rst_n && dut.mac_tvalid && !dut.rx_fifo_wr_ready) n_rx_fifo_stall++;

  //--------------------------------------------------------------------------
  // Egress capture. tx_start_in records which ITCH frame was the last one sent
  // when each OUCH frame started on the pins.
  //--------------------------------------------------------------------------
  rgmii_tx_monitor u_txmon (
    .clk    (rgmii_rx_clk),
    .txd    (rgmii_txd),
    .tx_ctl (rgmii_tx_ctl)
  );

  int last_sent = -1;
  int tx_start_in[$];

  always @(posedge rgmii_tx_ctl) tx_start_in.push_back(last_sent);

  string golden[$];
  string got_lines[$];
  int    cap_fd;
  int    orders_out    = 0;
  int    frame_defects = 0;
  int unsigned last_userref = 0;

  // One decoded order in golden.txt's format (sim/tools/ouch_decode.cpp).
  function automatic string order_line(int in_idx, ouch_enter_t o);
    string sym;
    sym = "";
    for (int i = 7; i >= 0; i--)
      if (o.symbol[i*8 +: 8] != 8'h20 && o.symbol[i*8 +: 8] != 8'h00)
        sym = {sym, string'(o.symbol[i*8 +: 8])};
    return $sformatf("in=%0d O ref=%0d side=%c qty=%0d sym=%s px=%0d.%04d",
                     in_idx, o.userref, o.side, o.qty, sym,
                     o.price / 10000, o.price % 10000);
  endfunction

  task automatic drain_egress();
    egress_frame fr;
    ouch_enter_t o;
    string       errs[$];
    string       hex;
    int          in_idx;
    while (u_txmon.frames.size() > 0) begin
      fr = u_txmon.frames.pop_front();
      in_idx = (tx_start_in.size() > 0) ? tx_start_in.pop_front() : -1;
      orders_out++;

      hex = "";
      foreach (fr.b[i]) hex = {hex, $sformatf("%02x", fr.b[i])};
      $fdisplay(cap_fd, "%0d %s", in_idx, hex);

      checks += check_egress_frame(fr, dut.DST_MAC, o, errs);
      if (errs.size() == 0) begin
        checks++;
        if (o.qty > LOT_SIZE)
          errs.push_back($sformatf("quantity %0d above LOT_SIZE %0d", o.qty, LOT_SIZE));
        checks++;
        if (o.userref <= last_userref)
          errs.push_back($sformatf("UserRefNum %0d did not advance past %0d",
                                   o.userref, last_userref));
        last_userref = o.userref;
        checks++;
        if (o.latency < LAT_MIN || o.latency > LAT_MAX)
          errs.push_back($sformatf("latency %0d ticks outside [%0d, %0d]",
                                   o.latency, LAT_MIN, LAT_MAX));
      end
      if (errs.size() != 0) begin
        errors++;
        frame_defects++;
        foreach (errs[i]) $display("  [FAIL] OUCH frame %0d: %s", orders_out, errs[i]);
      end
      got_lines.push_back(order_line(in_idx, o));
      $display("  [OUCH #%0d] %s latency=%0d", orders_out, got_lines[$], o.latency);
    end
  endtask

  //--------------------------------------------------------------------------
  // RGMII ingress driver (same timing as commontrader_replay_tb).
  //--------------------------------------------------------------------------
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

  task automatic send_frame(input int offset, input int len);
    for (int i = 0; i < 7; i++) send_byte(8'h55);
    send_byte(8'hD5);
    for (int i = 0; i < len; i++) send_byte(fr_bytes[offset + i]);
    @(negedge rgmii_rx_clk);
    #2;
    rgmii_rx_ctl = 1'b0;
    rgmii_rxd    = 4'h0;
  endtask

  task automatic load_golden();
    int    fd;
    string line;
    fd = $fopen(f_golden, "r");
    if (fd == 0) begin
      $display("  [warn] %s not found", f_golden);
      return;
    end
    while (!$feof(fd)) begin
      line = "";
      void'($fgets(line, fd));
      while (line.len() > 0 && (line[line.len()-1] == "\n" || line[line.len()-1] == "\r"))
        line = line.substr(0, line.len() - 2);
      if (line.len() == 0 || line[0] == "#") continue;
      golden.push_back(line);
    end
    $fclose(fd);
  endtask

  //--------------------------------------------------------------------------
  // Main
  //--------------------------------------------------------------------------
  initial begin
    int     offset;
    int     gap;
    longint sw_gap;
    longint waited;
    longint stretch_cyc;
    int     n_golden_bad;

    void'($value$plusargs("FRAMES=%s",  f_frames));
    void'($value$plusargs("LENS=%s",    f_lens));
    void'($value$plusargs("GAPS=%s",    f_gaps));
    void'($value$plusargs("GOLDEN=%s",  f_golden));
    void'($value$plusargs("CAPTURE=%s", f_capture));

    for (int i = 0; i < MAX_FRAMES; i++) fr_lens[i] = 16'd0;
    $readmemh(f_frames, fr_bytes);
    $readmemh(f_lens,   fr_lens);
    $readmemh(f_gaps,   fr_gaps);
    n_frames = 0;
    for (int i = 0; i < MAX_FRAMES; i++)
      if (fr_lens[i] != 16'd0) n_frames++;
      else break;
    load_golden();

    $display("\n==============================================================");
    $display(" CommonTrader board mirror (default parameters)");
    $display("   frames = %0d, source = %s", n_frames, f_frames);
    $display("   golden = %0d orders, %s", golden.size(), f_golden);
    $display("==============================================================");

    if (n_frames == 0) begin
      $display("  [FAIL] no frames loaded -- run sim/tools/board_mirror.sh");
      $display("  commontrader_board_mirror_tb : 1 checks, 1 failures");
      $display("  RESULT: 1 FAILURE(S)");
      $finish;
    end

    cap_fd = $fopen(f_capture, "w");
    if (cap_fd == 0) $display("  [warn] cannot write %s", f_capture);
    $fdisplay(cap_fd, "# board_mirror capture: <last ITCH frame index> <frame bytes from preamble to FCS>");

    sys_rst_n        = 1'b0;
    rgmii_rxd        = 4'h0;
    rgmii_rx_ctl     = 1'b0;
    hw_kill_switch_n = 1'b1;

    #6_000_000;                // reset key held 6 ms (> 5 ms debounce)
    sys_rst_n = 1'b1;
    wait (dut.core_rst_n && dut.phy_rst_n);
    @(posedge dut.core_clk);
    $display("  reset released at %0.3f ms", $realtime / 1e6);

    offset      = 0;
    stretch_cyc = 0;
    for (int f = 0; f < n_frames; f++) begin
      // Idle the capped gap. Through a variable: `repeat (int'(fr_gaps[f]))`
      // crashes xelab 2025.2.
      gap    = int'(fr_gaps[f][31:0]);
      sw_gap = longint'(fr_gaps[f][63:32]);
      repeat (gap) @(posedge rgmii_rx_clk);
      // If the SW gap was longer, keep idling while the token bucket is empty,
      // until the SW gap is used up (see the header).
      waited = gap;
      while (waited < sw_gap && dut.u_risk.token_bucket == 0) begin
        @(posedge rgmii_rx_clk);
        waited++;
      end
      stretch_cyc += waited - gap;
      send_frame(offset, int'(fr_lens[f]));
      offset += int'(fr_lens[f]);
      last_sent = f;
      drain_egress();
    end

    repeat (2000) @(posedge rgmii_rx_clk);       // let the last order leave
    drain_egress();
    $fclose(cap_fd);

    $display("\n  sent %0d frames, %0d bytes; stream ended at %0.3f ms", n_frames, offset,
             $realtime / 1e6);
    $display("  gaps stretched for token-bucket refill: %0.3f ms in total", real'(stretch_cyc) * 8.0e-6);
    $display("  funnel: alpha orders %0d -> gateway approved %0d (rate-limit drops %0d) -> OUCH frames %0d",
             n_alpha_orders, n_approved, n_rate_drops, orders_out);
    $display("  capture written to %s\n", f_capture);

    check_int("M1 ITCH messages accepted by the book",   n_book_msgs,        n_frames);
    check_int("M2 rx_error pulses",                      n_rx_err,           0);
    check_int("M2 parser_error pulses",                  n_parser_err,       0);
    check_int("M3 RX CDC FIFO back-pressure cycles",     n_rx_fifo_stall,    0);
    check_int("M3 TX CDC FIFO overflow",                 int'(dut.tx_fifo_overflow), 0);
    check_int("M3 orders dropped at the TX generator",   int'(dut.order_drop_count), 0);
    check_int("M4 OUCH frames with a defect",            frame_defects,      0);
    check_int("M5 OUCH frames vs gateway approvals",     orders_out,         n_approved);
    check_int("M5 gateway rate-limit drops",             n_rate_drops,       0);

    checks++;
    if (orders_out == 0) begin
      errors++;
      $display("  [FAIL] M6 no OUCH orders");
    end else begin
      $display("  [ ok ] %-46s %0d", "M6 OUCH orders produced", orders_out);
    end

    // M7: golden comparison
    n_golden_bad = 0;
    for (int i = 0; i < got_lines.size() || i < golden.size(); i++) begin
      string g, h;
      g = (i < golden.size())    ? golden[i]    : "<none>";
      h = (i < got_lines.size()) ? got_lines[i] : "<none>";
      if (g != h) begin
        if (n_golden_bad < 10)
          $display("  [FAIL] M7 order %0d: got \"%s\", golden \"%s\"", i + 1, h, g);
        n_golden_bad++;
      end
    end
    check_int("M7 order count vs golden",                got_lines.size(),   golden.size());
    check_int("M7 orders that differ from golden",       n_golden_bad,       0);
    if (n_golden_bad != 0)
      $display("  (intended change? regenerate with sim/tools/board_mirror.sh golden)");

    $display("\n==============================================================");
    $display("  commontrader_board_mirror_tb : %0d checks, %0d failures", checks, errors);
    if (errors == 0) $display("  RESULT: ALL TESTS PASSED");
    else             $display("  RESULT: %0d FAILURE(S)", errors);
    $display("==============================================================\n");
    $finish;
  end

  initial begin
    #500_000_000;
    $display("  [FAIL] watchdog timeout");
    $display("  commontrader_board_mirror_tb : %0d checks, %0d failures", checks, errors + 1);
    $display("  RESULT: TIMEOUT");
    $finish;
  end

endmodule
