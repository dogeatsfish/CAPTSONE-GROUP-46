//==============================================================================
// commontrader_top_tb  -  full-chip integration testbench
//
// Drives real RGMII nibbles into the PHY pins and decodes real RGMII nibbles
// back out. Nothing between the two is stubbed: every block, both CDC FIFOs,
// the MMCM replacement and both MACs are in the path. If a frame comes out with
// the right OUCH order in it, the whole datapath works.
//
//   ITCH/MoldUDP64/UDP/IPv4 in an Ethernet frame
//        -> RGMII -> RX MAC -> RX CDC FIFO -> Parser -> Order Book
//        -> Alpha Engine -> Risk Gateway -> TX Gen -> TX CDC FIFO -> TX MAC
//        -> RGMII -> OUCH Enter Order in an Ethernet frame
//
// Runs under Vivado xsim. rx_mac_core's IDDR stage and
// tx_mac_core's ODDR stage both fall back to behavioural DDR outside
// `SYNTHESIS`, so no vendor libraries are needed.
//
// Coverage:
//   T1  reset / idle          -- no spurious TX, telemetry clear
//   T2  end-to-end order      -- 2 ITCH Adds produce exactly one OUCH order
//   T3  egress frame decode   -- Ethernet + IPv4 + UDP + OUCH field-by-field
//   T4  egress FCS            -- 802.3 residue over the received frame
//   T5  latency telemetry     -- FS-12 delta is non-zero and plausible
//   T6  flow control          -- no FIFO overflow, no dropped orders, no
//                                back-pressure on a path that cannot absorb it
//   T7  out-of-range symbol   -- ITCH locate >= NUM_ASSETS is discarded
//   T8  sustained operation   -- a second packet still produces a valid order,
//                                and UserRefNum increments as OUCH requires
//   T9  ingress FCS error     -- parser pulses frame_bad once, and the Risk
//                                Gateway drops the order (viol_crc) and counts it
//   T9b bad UDP checksum      -- frame_bad drops the order the same way
//   T9c bad FCS, 2 messages   -- the FIRST message makes an order; it waits in
//                                the gateway queue and is dropped, so no OUCH
//                                frame leaves (TODO "Orders can leave before a
//                                bad frame is detected")
//   T9d good FCS, 2 messages  -- same frame, good FCS: the order leaves, after
//                                frame_good
//   T11 latency probe         -- 10 one-message frames at all 5 phases of the
//                                9:5 clock pattern; per-stage and ACTIONABLE /
//                                LIFO table ([LAT] lines). Runs before T10.
//   T10 kill switch (FS-10)   -- destroys the outbound path, latching
//==============================================================================

`timescale 1ns/1ps

module commontrader_top_tb
  import ct_pkg::*;
;

  //--------------------------------------------------------------------------
  // Clocks / reset
  //--------------------------------------------------------------------------
  logic sys_clk_p;
  logic sys_clk_n;
  logic sys_rst_n;
  logic rgmii_rx_clk;

  initial sys_clk_p = 1'b0;
  always #2.5 sys_clk_p = ~sys_clk_p;       // 200 MHz differential clock
  assign sys_clk_n = ~sys_clk_p;

  initial rgmii_rx_clk = 1'b0;
  always #4 rgmii_rx_clk = ~rgmii_rx_clk;   // 125 MHz RGMII

  //--------------------------------------------------------------------------
  // DUT
  //--------------------------------------------------------------------------
  logic [3:0] rgmii_rxd;
  logic       rgmii_rx_ctl;
  logic       rgmii_tx_clk;
  logic [3:0] rgmii_txd;
  logic       rgmii_tx_ctl;
  logic       hw_kill_switch_n;   // active-low (board key idles high)

  logic [15:0] order_drop_count;
  logic        tx_fifo_overflow;
  logic        ts_wrapped;

  logic       eth_phy_rst_n;
  logic       led_heartbeat_n;
  logic       led_kill_n;
  logic       led_drop_n;
  logic       led_overflow_n;
  logic       led_rx_bad;

  // Non-default destination MAC (locally administered), so the dst-MAC check
  // in check_order_frame proves the top-level DST_MAC parameter reaches the
  // TX MAC. tx_mac_core_tb covers the default.
  localparam logic [47:0] TB_DST_MAC = 48'h02_C0_FF_EE_00_01;

  // Kill-key debounce, used by T10. SIM_FAST_TIMERS makes it 5 us; with the
  // real primitives (SYNTH=1) the top level forces the real 5 ms.
`ifdef SYNTHESIS
  localparam int KILL_DEBOUNCE_NS = 5_000_000;
`else
  localparam int KILL_DEBOUNCE_NS = 5_000;
`endif

  commontrader_top #(
    .ENGINE_RATE_LIMIT(0),
    .DST_MAC(TB_DST_MAC),
    .SIM_FAST_TIMERS(1'b1)     // us-scale reset/kill timers; clk_rst_gen_tb covers the real ones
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
    .led_rx_bad       (led_rx_bad)
  );

  assign order_drop_count = dut.order_drop_count;
  assign tx_fifo_overflow = dut.tx_fifo_overflow;
  assign ts_wrapped       = dut.ts_wrapped;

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

  task automatic check_hex(input string name, input logic [63:0] got,
                           input logic [63:0] exp);
    checks++;
    if (got !== exp) begin
      errors++;
      $display("  [FAIL] %-46s got 0x%0h, expected 0x%0h", name, got, exp);
    end else begin
      $display("  [ ok ] %-46s 0x%0h", name, got);
    end
  endtask

  //--------------------------------------------------------------------------
  // CRC-32 (IEEE 802.3, reflected). Same form the RX and TX MACs use.
  //--------------------------------------------------------------------------
  function automatic logic [31:0] crc32_byte(input logic [31:0] c_in,
                                             input logic [7:0]  d);
    logic [31:0] c;
    c = c_in ^ {24'h0, d};
    for (int i = 0; i < 8; i++)
      c = c[0] ? ((c >> 1) ^ 32'hEDB88320) : (c >> 1);
    return c;
  endfunction

  //--------------------------------------------------------------------------
  // Ingress packet builder (IPv4 / UDP / MoldUDP64 / ITCH)
  //--------------------------------------------------------------------------
  // Host 192.168.0.2 sends ITCH to the FPGA 192.168.0.1, UDP port 50001 (the
  // parser's packet filter drops anything else).
  localparam logic [31:0] SRC_IP   = 32'hC0A8_0002;   // 192.168.0.2
  localparam logic [31:0] DST_IP   = 32'hC0A8_0001;   // 192.168.0.1
  localparam logic [15:0] SRC_PORT = 16'd1234;
  localparam logic [15:0] DST_PORT = 16'd50001;

  logic [7:0] pkt [0:1023];
  int         pkt_len;

  task automatic put8 (input logic [7:0]  v); pkt[pkt_len] = v; pkt_len++; endtask
  task automatic put16(input logic [15:0] v); put8(v[15:8]);   put8(v[7:0]);   endtask
  task automatic put32(input logic [31:0] v); put16(v[31:16]); put16(v[15:0]); endtask
  task automatic put48(input logic [47:0] v); put16(v[47:32]); put32(v[31:0]); endtask
  task automatic put64(input logic [63:0] v); put32(v[63:32]); put32(v[31:0]); endtask

  // IPv4 (20) + UDP (8) + MoldUDP64 (20) = 48 bytes of encapsulation.
  task automatic build_encap(input logic [15:0] num_msgs);
    pkt_len = 0;
    put8(8'h45); put8(8'h00);
    put16(16'd0);                 // [2:3]   total length   (patched)
    put16(16'd0);                 // [4:5]   identification
    put16(16'h4000);              // [6:7]   DF
    put8(8'd64); put8(8'd17);     // TTL, protocol = UDP
    put16(16'd0);                 // [10:11] IP checksum (not checked by the DUT)
    put32(SRC_IP); put32(DST_IP);
    put16(SRC_PORT); put16(DST_PORT);
    put16(16'd0);                 // [24:25] UDP length   (patched)
    put16(16'd0);                 // [26:27] UDP checksum (patched)
    for (int i = 0; i < 10; i++) put8(8'h20);   // MoldUDP64 session (spaces)
    put64(64'd1);                               // sequence number
    put16(num_msgs);                            // message count
  endtask

  task automatic itch_add(input logic [15:0] locate, input logic [63:0] ref_num,
                          input logic [7:0]  side_ch, input logic [31:0] shares,
                          input logic [63:0] stock,  input logic [31:0] price);
    put16(16'd36);
    put8("A"); put16(locate); put16(16'd0); put48(48'd0);
    put64(ref_num); put8(side_ch); put32(shares); put64(stock); put32(price);
  endtask

  // Patch the length fields and compute the UDP checksum over pseudo-header
  // plus datagram.
  task automatic finalize_packet();
    int unsigned sum;
    int          udp_l;
    logic [15:0] csum;
    logic [7:0]  hi, lo;

    pkt[2]  = 8'(pkt_len >> 8);  pkt[3]  = 8'(pkt_len);
    udp_l   = pkt_len - 20;
    pkt[24] = 8'(udp_l >> 8);    pkt[25] = 8'(udp_l);
    pkt[26] = 8'h00;             pkt[27] = 8'h00;

    sum  = 0;
    sum += 32'(SRC_IP[31:16]); sum += 32'(SRC_IP[15:0]);
    sum += 32'(DST_IP[31:16]); sum += 32'(DST_IP[15:0]);
    sum += 32'h0000_0011;
    sum += 32'(udp_l);
    for (int i = 20; i < pkt_len; i += 2) begin
      hi   = pkt[i];
      lo   = (i + 1 < pkt_len) ? pkt[i+1] : 8'h00;
      sum += 32'({hi, lo});
    end
    sum  = (sum & 32'h0000_FFFF) + (sum >> 16);
    sum  = (sum & 32'h0000_FFFF) + (sum >> 16);
    csum = ~sum[15:0];
    if (csum == 16'h0000) csum = 16'hFFFF;      // RFC 768
    pkt[26] = csum[15:8];  pkt[27] = csum[7:0];
  endtask

  //--------------------------------------------------------------------------
  // RGMII ingress driver
  //
  // Low nibble is set up before the rising edge, high nibble before the
  // falling edge -- the ordering rx_mac_core's IDDR stage expects.
  //--------------------------------------------------------------------------
  // Each nibble is placed in the MIDDLE of its half period using blocking
  // assignments, not on the clock edge. Driving stimulus with a non-blocking
  // assignment AT the edge races the DUT's capture flops: whether the flop sees
  // the old or the new value then depends on the simulator's NBA ordering. The
  // --timing scheduler used here resolves it the opposite way to xsim, so the
  // nibbles land half a byte out of phase and every frame decodes to garbage.
  // Changing the bus mid-phase removes the race entirely.
  localparam int RXB_MAX = 1400;
  real rx_byte_t [0:RXB_MAX-1];   // time each byte was complete on the RX pins
  int  rx_nbytes = 0;             // bytes sent since the last reset of this counter

  task automatic send_byte(input logic [7:0] data, input logic err = 1'b0);
    @(negedge rgmii_rx_clk);
    #2;                                 // settle inside the low phase
    rgmii_rxd    = data[3:0];           // sampled by the DUT on the rising edge
    rgmii_rx_ctl = 1'b1;
    @(posedge rgmii_rx_clk);
    #2;                                 // settle inside the high phase
    rgmii_rxd    = data[7:4];           // sampled on the falling edge
    rgmii_rx_ctl = 1'b1 ^ err;          // falling edge carries RXDV ^ RXER
    // Time of the falling edge that samples the high nibble: the byte is now
    // complete on the pins. Used by the latency probe (T11) for tIND and tLI.
    if (rx_nbytes < RXB_MAX) rx_byte_t[rx_nbytes] = $realtime + 2.0;
    rx_nbytes++;
  endtask

  // Wrap the built packet in an Ethernet frame and clock it in.
  task automatic send_frame(input bit corrupt_fcs = 1'b0);
    logic [7:0]  frame [0:1279];
    int          flen;
    logic [31:0] crc;

    // 14-byte L2 header, then the IP packet.
    for (int i = 0; i < 6;  i++) frame[i]      = 8'hAA;   // dst MAC
    for (int i = 6; i < 12; i++) frame[i]      = 8'hBB;   // src MAC
    frame[12] = 8'h08; frame[13] = 8'h00;                 // ethertype IPv4
    for (int i = 0; i < pkt_len; i++) frame[14 + i] = pkt[i];
    flen = 14 + pkt_len;

    crc = 32'hFFFF_FFFF;
    for (int i = 0; i < flen; i++) crc = crc32_byte(crc, frame[i]);
    crc = ~crc;
    if (corrupt_fcs) crc = ~crc;        // deliberately wrong

    for (int i = 0; i < 7; i++) send_byte(8'h55);
    send_byte(8'hD5);
    for (int i = 0; i < flen; i++) send_byte(frame[i]);
    send_byte(crc[7:0]);  send_byte(crc[15:8]);
    send_byte(crc[23:16]); send_byte(crc[31:24]);

    @(negedge rgmii_rx_clk);
    #2;
    rgmii_rx_ctl = 1'b0;
    rgmii_rxd    = 4'h0;
    repeat (12) @(posedge rgmii_rx_clk);   // inter-frame gap
  endtask

  //--------------------------------------------------------------------------
  // RGMII egress monitor
  //
  // Reassembles bytes from the DDR pins and captures each complete frame.
  // tx_en high on the rising edge means the byte is real.
  //--------------------------------------------------------------------------
  logic [7:0] txf [0:511];      // last completed frame
  int         txf_len;
  int         tx_frame_count;

  logic [7:0] mon [0:511];
  int         mon_len;
  logic       mon_active;

  initial begin
    txf_len        = 0;
    tx_frame_count = 0;
    mon_len        = 0;
    mon_active     = 1'b0;

    forever begin
      logic [3:0] lo_nib, hi_nib;
      logic       tx_en;

      @(posedge rgmii_rx_clk);
      #1;
      lo_nib = rgmii_txd;
      tx_en  = rgmii_tx_ctl;

      @(negedge rgmii_rx_clk);
      #1;
      hi_nib = rgmii_txd;

      if (tx_en) begin
        if (mon_len < 512) begin
          mon[mon_len] = {hi_nib, lo_nib};
          mon_len++;
        end
        mon_active = 1'b1;
      end else if (mon_active) begin
        for (int i = 0; i < mon_len; i++) txf[i] = mon[i];
        txf_len = mon_len;
        tx_frame_count++;
        mon_len    = 0;
        mon_active = 1'b0;
      end
    end
  end

  // Block until another frame lands, or give up.
  task automatic wait_tx_frame(input int timeout_cycles, output bit got);
    int start_count;
    start_count = tx_frame_count;
    got = 1'b0;
    for (int i = 0; i < timeout_cycles; i++) begin
      @(posedge rgmii_rx_clk);
      if (tx_frame_count > start_count) begin
        got = 1'b1;
        repeat (2) @(posedge rgmii_rx_clk);   // let txf settle
        break;
      end
    end
  endtask

  // Big-endian field extraction from the captured frame.
  function automatic logic [31:0] txf32(input int off);
    return {txf[off], txf[off+1], txf[off+2], txf[off+3]};
  endfunction

  function automatic logic [63:0] txf64(input int off);
    return {txf[off],   txf[off+1], txf[off+2], txf[off+3],
            txf[off+4], txf[off+5], txf[off+6], txf[off+7]};
  endfunction

  //--------------------------------------------------------------------------
  // Egress frame geometry (see the byte map in outbound_tx_generator.sv)
  //   0..7    preamble + SFD
  //   8..21   L2 header
  //   22..98  IP(20) + UDP(8) + OUCH(47) + telemetry(2)   = 77-byte payload
  //   99..102 FCS
  //--------------------------------------------------------------------------
  localparam int L2_OFF    = 8;
  localparam int PAY_OFF   = 22;         // first IPv4 byte
  localparam int OUCH_OFF  = PAY_OFF + 28;
  localparam int TELEM_OFF = PAY_OFF + 75;
  localparam int FRAME_LEN = 103;

  //--------------------------------------------------------------------------
  // Continuous flow-control monitors. These paths physically cannot absorb
  // back-pressure, so a single violation anywhere in the run is a failure.
  //--------------------------------------------------------------------------
  // Counters rather than sticky single-bit flags. A `logic` flag written by a
  // monitor process and read by the test process does not reliably propagate
  // under every simulator's optimiser, and the failure mode is silent: the
  // check reads the reset value and passes vacuously. An int counter both
  // propagates and tells you HOW MANY times the condition fired.
  int rx_fifo_stall_n;   // RX CDC FIFO refused a byte the RX MAC had to write
  int book_stall_n;      // Order Book de-asserted tready on the parser

  initial begin
    rx_fifo_stall_n = 0;
    book_stall_n    = 0;
  end

  always @(negedge rgmii_rx_clk) begin
    if (sys_rst_n && dut.mac_tvalid && !dut.rx_fifo_wr_ready)
      rx_fifo_stall_n++;
  end

  always @(negedge dut.core_clk) begin
    if (dut.core_rst_n && dut.upd_tvalid && !dut.upd_tready)
      book_stall_n++;
  end

  // Frame verdicts, alpha orders and gateway-to-TX-Generator handshakes, with
  // the cycle of the latest of each (T9..T9d). Sampled on the falling edge so
  // the one-cycle pulses are seen exactly once.
  int cyc_n;               // core_clk cycles since reset
  int frame_bad_n;         // parser frame_bad pulses
  int frame_good_n;        // parser frame_good pulses
  int order_n;             // cycles with an order at the gateway input
  int handshake_n;         // orders the TX Generator took
  int bad_cyc, good_cyc, order_cyc, handshake_cyc;   // -1 = never
  initial begin
    cyc_n = 0;  frame_bad_n = 0;  frame_good_n = 0;  order_n = 0;  handshake_n = 0;
    bad_cyc = -1;  good_cyc = -1;  order_cyc = -1;  handshake_cyc = -1;
  end
  always @(negedge dut.core_clk) begin
    if (dut.core_rst_n) begin
      cyc_n++;
      if (dut.frame_bad)  begin frame_bad_n++;  bad_cyc  = cyc_n; end
      if (dut.frame_good) begin frame_good_n++; good_cyc = cyc_n; end
      if (dut.order_tvalid) begin order_n++; order_cyc = cyc_n; end
      if (dut.tx_tvalid && dut.trade_tready) begin
        handshake_n++;
        handshake_cyc = cyc_n;
      end
    end
  end

  //--------------------------------------------------------------------------
  // Shared field checks over a captured OUCH order frame.
  //--------------------------------------------------------------------------
  task automatic check_order_frame(input string     label,
                                   input logic [7:0]  exp_side,
                                   input logic [31:0] exp_qty,
                                   input logic [63:0] exp_symbol,
                                   input logic [31:0] exp_price,
                                   input logic [31:0] exp_userref);
    logic [31:0] residue;
    bit          preamble_ok;

    check_int({label, " frame length"}, txf_len, FRAME_LEN);

    preamble_ok = 1'b1;
    for (int i = 0; i < 7; i++) if (txf[i] !== 8'h55) preamble_ok = 1'b0;
    if (txf[7] !== 8'hD5) preamble_ok = 1'b0;
    check_int({label, " preamble + SFD"}, int'(preamble_ok), 1);

    // ---- Ethernet ----
    check_hex({label, " dst MAC"}, {16'h0, txf[L2_OFF+0], txf[L2_OFF+1],
              txf[L2_OFF+2], txf[L2_OFF+3], txf[L2_OFF+4], txf[L2_OFF+5]},
              {16'h0, TB_DST_MAC});
    check_hex({label, " src MAC"}, {16'h0, txf[L2_OFF+6], txf[L2_OFF+7],
              txf[L2_OFF+8], txf[L2_OFF+9], txf[L2_OFF+10], txf[L2_OFF+11]},
              64'h0000_000A_3501_0203);
    check_hex({label, " ethertype"}, {txf[L2_OFF+12], txf[L2_OFF+13]}, 16'h0800);

    // ---- IPv4 ----
    check_hex({label, " IP version/IHL"}, txf[PAY_OFF], 8'h45);
    check_int({label, " IP total length"},
              int'({txf[PAY_OFF+2], txf[PAY_OFF+3]}), 77);
    check_int({label, " IP protocol (UDP)"}, int'(txf[PAY_OFF+9]), 17);

    // ---- UDP ----
    check_int({label, " UDP src port"},
              int'({txf[PAY_OFF+20], txf[PAY_OFF+21]}), 50000);
    check_int({label, " UDP dst port"},
              int'({txf[PAY_OFF+22], txf[PAY_OFF+23]}), 50001);
    check_int({label, " UDP length"},
              int'({txf[PAY_OFF+24], txf[PAY_OFF+25]}), 57);

    // ---- OUCH 5.0 Enter Order ----
    check_hex({label, " OUCH type 'O'"},   txf[OUCH_OFF],        8'h4F);
    check_int({label, " OUCH UserRefNum"}, int'(txf32(OUCH_OFF+1)), int'(exp_userref));
    check_hex({label, " OUCH side"},       txf[OUCH_OFF+5],      exp_side);
    check_int({label, " OUCH quantity"},   int'(txf32(OUCH_OFF+6)), int'(exp_qty));
    check_hex({label, " OUCH symbol"},     txf64(OUCH_OFF+10),   exp_symbol);
    check_hex({label, " OUCH price hi 4B (zero-ext)"},
              txf32(OUCH_OFF+18), 32'h0);
    check_int({label, " OUCH price"},      int'(txf32(OUCH_OFF+22)), int'(exp_price));

    // ---- 802.3 FCS residue over L2 header + payload + FCS ----
    residue = 32'hFFFF_FFFF;
    for (int i = L2_OFF; i < txf_len; i++) residue = crc32_byte(residue, txf[i]);
    check_hex({label, " FCS residue (802.3)"}, residue, 32'hDEBB20E3);
  endtask

  //--------------------------------------------------------------------------
  // Latency probe (T11)
  //
  // STAC-T0 names:
  //   tIND  last byte of the ITCH message that makes the order, on the RX pins
  //   tLI   last FCS byte of the inbound frame, on the RX pins
  //   tFO   first preamble nibble of the order frame, on the TX pins (TX_CTL up)
  //   ACTIONABLE = tFO - tIND (headline),  LIFO = tFO - tLI
  // An RX byte counts as "on the pins" at the falling edge that samples its high
  // nibble, so tIND/tLI are those edges. tFO is the rising edge that raises TX_CTL.
  //
  // Events 3..10 are stamped with the clock edge that STARTS the cycle in which
  // the signal is first seen (sampled on the falling edge, stamped with the last
  // rising edge). Both domains use the same rule, so differences between two
  // events of one domain are whole cycles.
  //   1 tIND   2 tLI   3 RX MAC last message byte   4 parser takes it (FIFO out)
  //   5 book update presented   6 tob_updated   7 alpha order
  //   8 gateway -> TX gen handshake   9 first byte into TX FIFO
  //   10 TX FIFO output has a byte for the TX MAC (tvalid)   11 tFO
  //--------------------------------------------------------------------------
  localparam int LAT_REPS = 10;     // 2 x the 5 phases of the 9:5 clock pattern
  localparam int LAT_EVS  = 11;

  real lat_t   [1:LAT_EVS];              // events of the repetition in flight
  real lat_rep [0:LAT_REPS*16-1];        // all repetitions, index rep*16 + event
  int  lat_armed = 0;
  real core_edge_t = 0.0;
  real rx_edge_t   = 0.0;

  initial for (int k = 1; k <= LAT_EVS; k++) lat_t[k] = -1.0;

  task automatic lat_hit(input int k, input real t);
    if (lat_armed != 0 && lat_t[k] < 0.0) lat_t[k] = t;   // first hit only
  endtask

  always @(posedge dut.core_clk)  core_edge_t = $realtime;
  int  rx_edge_n = 0;
  always @(posedge rgmii_rx_clk) begin rx_edge_t = $realtime; rx_edge_n++; end

  always @(negedge rgmii_rx_clk) if (sys_rst_n) begin
    // The tlast beat of the RX MAC carries the last payload byte, which for a
    // one-message frame is the last byte of the message.
    if (dut.mac_tvalid && dut.mac_tlast)           lat_hit(3,  rx_edge_t);
    // tvalid alone: the TX MAC sends preamble and L2 header itself and only
    // raises tready for the payload ~20 cycles after tFO.
    if (dut.tx_mac_tvalid)                         lat_hit(10, rx_edge_t);
  end

  always @(negedge dut.core_clk) if (dut.core_rst_n) begin
    if (dut.rx_fifo_tvalid && dut.rx_fifo_tready && dut.rx_fifo_tlast)
                                                   lat_hit(4, core_edge_t);
    if (dut.upd_tvalid)                            lat_hit(5, core_edge_t);
    if (dut.tob_updated[0])                        lat_hit(6, core_edge_t);
    if (dut.order_tvalid)                          lat_hit(7, core_edge_t);
    if (dut.tx_tvalid && dut.trade_tready)         lat_hit(8, core_edge_t);
    if (dut.tx_byte_tvalid)                        lat_hit(9, core_edge_t);
  end

  always @(posedge rgmii_tx_ctl) lat_hit(11, $realtime);

  // min / median / max over the repetitions of (event b - event a)
  task automatic lat_stats(input int a, input int b,
                           output real mn, output real md, output real mx);
    real d [0:LAT_REPS-1];
    real tmp;
    for (int r = 0; r < LAT_REPS; r++) d[r] = lat_rep[r*16 + b] - lat_rep[r*16 + a];
    for (int i = 0; i < LAT_REPS - 1; i++)
      for (int j = 0; j < LAT_REPS - 1 - i; j++)
        if (d[j] > d[j+1]) begin tmp = d[j]; d[j] = d[j+1]; d[j+1] = tmp; end
    mn = d[0];
    mx = d[LAT_REPS-1];
    md = (d[LAT_REPS/2 - 1] + d[LAT_REPS/2]) / 2.0;
  endtask

  task automatic lat_row(input string name, input int a, input int b, input bit core);
    real mn, md, mx;
    lat_stats(a, b, mn, md, mx);
    if (core)
      $display("[LAT] %-34s | %0.1f / %0.1f / %0.1f | %0.1f / %0.1f / %0.1f",
               name, mn, md, mx,
               mn / CORE_PERIOD_NS, md / CORE_PERIOD_NS, mx / CORE_PERIOD_NS);
    else
      $display("[LAT] %-34s | %0.1f / %0.1f / %0.1f | -", name, mn, md, mx);
  endtask

  // Every repetition must show exactly `exp` core cycles for this stage.
  task automatic lat_check_cycles(input string name, input int a, input int b,
                                  input int exp);
    real mn, md, mx;
    lat_stats(a, b, mn, md, mx);
    check_int({name, " min cycles"}, $rtoi(mn / CORE_PERIOD_NS + 0.5), exp);
    check_int({name, " max cycles"}, $rtoi(mx / CORE_PERIOD_NS + 0.5), exp);
  endtask

  // One-message frame: a better bid on asset 0 (bid price rises each time, so
  // the top of book changes). Its mid-price is far above the EMA, so the alpha
  // engine SELLs at that bid. Notional 90xx * 100 stays under the 1M cap. This
  // bench has ENGINE_RATE_LIMIT = 0, so there is no per-asset cooldown to wait
  // out; the gateway's token bucket (16) is checked below instead.
  task automatic run_latency_probe();
    int  ph, order_before, frames_before, missing, wrong_frames, wrong_orders;
    bit  got_l;
    int  aligned, misaligned;
    real spread, a_mn, a_md, a_mx;
    wrong_frames = 0;
    wrong_orders = 0;
    missing      = 0;
    misaligned   = 0;

    $display("[LAT] token bucket before the probe: %0d (need %0d)",
             int'(dut.u_risk.token_bucket), LAT_REPS);
    check_int("T11 token bucket covers every repetition",
              int'(dut.u_risk.token_bucket >= LAT_REPS), 1);

    for (int rep = 0; rep < LAT_REPS; rep++) begin
      ph = rep % 5;
      repeat (100) @(posedge rgmii_rx_clk);          // TX idle, no frame open
      // Start the frame at RX phase ph of the 40 ns pattern (RX rising edges
      // are at 4 + 8k ns). The core clock is free running at 4.444 ns, so this
      // fixes the RX/core phase. Only RX-edge-aligned starts exist: the MAC
      // samples on RX edges, so a sub-cycle shift of the pins changes nothing.
      // Choose the start phase by counting RX rising edges (rx_edge_n) from time
      // 0, modulo 5 (5 RX periods = 40 ns = 9 core periods). send_frame then
      // starts at the next falling edge, the same offset every time. Bounded.
      aligned = 0;
      for (int tries = 0; tries < 6 && aligned == 0; tries++) begin
        @(negedge rgmii_rx_clk);
        if (((rx_edge_n - 1) % 5) == ph) aligned = 1;
      end
      if (aligned == 0) misaligned++;

      for (int k = 1; k <= LAT_EVS; k++) lat_t[k] = -1.0;
      order_before  = order_n;
      frames_before = tx_frame_count;
      rx_nbytes     = 0;
      lat_armed     = 1;

      build_encap(16'd1);
      itch_add(16'd0, 64'd100 + 64'(rep), "B", 32'd500, "AAPL    ", 32'd9000 + 32'(10 * rep));
      finalize_packet();
      send_frame();
      lat_t[2] = rx_byte_t[rx_nbytes - 1];           // last FCS byte
      lat_t[1] = rx_byte_t[rx_nbytes - 5];           // last message byte
      wait_tx_frame(2000, got_l);
      repeat (50) @(posedge dut.core_clk);
      lat_armed = 0;

      if (tx_frame_count - frames_before != 1) wrong_frames++;
      if (order_n - order_before != 1)         wrong_orders++;
      for (int k = 1; k <= LAT_EVS; k++) begin
        lat_rep[rep*16 + k] = lat_t[k];
        if (lat_t[k] < 0.0) missing++;
      end
      $display("[LAT] rep %0d phase %0d: ACTIONABLE %0.1f ns, LIFO %0.1f ns",
               rep, ph, lat_t[11] - lat_t[1], lat_t[11] - lat_t[2]);
    end

    check_int("T11 every repetition gave exactly one OUCH frame", wrong_frames, 0);
    check_int("T11 every repetition gave exactly one alpha order", wrong_orders, 0);
    check_int("T11 all 11 events seen in every repetition",       missing,      0);
    check_int("T11 every start aligned to its clock phase",       misaligned,   0);

    $display("[LAT] ------------------------------------------------------------");
    $display("[LAT] %0d repetitions, RX start phase 0..4 of the 40 ns pattern, x%0d each",
             LAT_REPS, LAT_REPS / 5);
    $display("[LAT] %-34s | ns min / med / max | core cycles min / med / max", "stage");
    lat_row("1->2  tIND to tLI (frame tail)",    1,  2, 1'b0);
    lat_row("2->3  tLI to RX MAC last byte",     2,  3, 1'b0);
    lat_row("3->4  RX FIFO crossing",            3,  4, 1'b0);
    lat_row("4->5  parser",                      4,  5, 1'b1);
    lat_row("5->6  order book",                  5,  6, 1'b1);
    lat_row("6->7  alpha engine",                6,  7, 1'b1);
    lat_row("7->8  risk gateway",                7,  8, 1'b1);
    lat_row("8->9  TX generator first byte",     8,  9, 1'b1);
    lat_row("9->10 TX FIFO crossing",            9, 10, 1'b0);
    lat_row("10->11 TX MAC to pins",            10, 11, 1'b0);
    lat_row("ACTIONABLE  tFO - tIND",            1, 11, 1'b0);
    lat_row("LIFO        tFO - tLI",             2, 11, 1'b0);
    $display("[LAT] ------------------------------------------------------------");

    // Core-domain stages are fixed by the design. Event 4 is the cycle in which
    // the parser takes the byte (valid and ready seen), event 5 the first cycle
    // the update is presented, so a 2-cycle parser reads 2 here. The book is
    // counted from the cycle the update is presented (tready is high in IDLE).
    // It measures 10 for a new best bid, not the 7 in the order_book_array
    // header: the FSM now has LOAD, 4 search states, SHIFT, WRITE_COMMIT,
    // STORE_CMP and STORE before tob_updated. The header is stale (TODO).
    lat_check_cycles("T11 parser (4->5)",  4, 5, 2);
    lat_check_cycles("T11 book (5->6)",    5, 6, 10);
    lat_check_cycles("T11 alpha (6->7)",   6, 7, 4);
    lat_check_cycles("T11 gateway (7->8)", 7, 8, 6);

    lat_stats(1, 11, a_mn, a_md, a_mx);
    spread = a_mx - a_mn;
    $display("[LAT] ACTIONABLE spread (max - min) %0.1f ns, bound 56.0 ns", spread);
    check_int("T11 ACTIONABLE spread below 40 ns + 16 ns margin",
              int'(spread < 56.0), 1);
  endtask

  //--------------------------------------------------------------------------
  // Test sequence
  //--------------------------------------------------------------------------
  bit          got;
  int          frames_before;
  int          corrupt_before;
  int          rxbad_before;
  int          bad_before;
  int          good_before;
  int          order_before;
  int          hs_before;
  logic [15:0] latency;

  initial begin
    $display("\n==============================================================");
    $display(" CommonTrader full-chip integration testbench");
    $display("==============================================================");

    sys_rst_n        = 1'b0;
    rgmii_rxd        = 4'h0;
    rgmii_rx_ctl     = 1'b0;
    hw_kill_switch_n = 1'b1;   // active-low: idle high = kill NOT asserted

    #10_000;                   // reset key held 10 us (> 5 us SIM_FAST_TIMERS debounce)
    sys_rst_n = 1'b1;
    // phy_rst_n (RX/TX MAC side) is released after core_rst_n; wait for both.
    wait(dut.core_rst_n && dut.phy_rst_n);
    @(posedge dut.core_clk);

    //------------------------------------------------------------------------
    $display("\n[T1] Reset and idle");
    //------------------------------------------------------------------------
    check_int("T1 no TX frames while idle",   tx_frame_count,        0);
    check_int("T1 TX FIFO overflow clear",    int'(tx_fifo_overflow), 0);
    check_int("T1 order drop count zero",     int'(order_drop_count), 0);
    check_int("T1 timestamp has not wrapped", int'(ts_wrapped),       0);
    check_int("T1 core reset released",       int'(dut.core_rst_n),   1);
    check_int("T1 bad-frame count zero",      int'(dut.rx_bad_frame_count), 0);
    check_int("T1 bad-frame LED off",         int'(led_rx_bad),       0);

    //------------------------------------------------------------------------
    $display("\n[T2] End-to-end: two ITCH Adds produce one OUCH order");
    //------------------------------------------------------------------------
    // Add #1 primes the EMA for asset 0 (mid = (5000 + 0)/2 = 2500).
    // Add #2 sets the ask, so mid = (5000 + 5100)/2 = 5050 and the mean
    // reversion delta of +2550 clears the +/-100 threshold -> SELL at the bid.
    //   qty   = min(bid qty 500, LOT_SIZE 100) = 100
    //   value = 5000 * 100 = 500_000, inside the 1_000_000 risk cap
    build_encap(16'd2);
    itch_add(16'd0, 64'd1, "B", 32'd500, "AAPL    ", 32'd5000);
    itch_add(16'd0, 64'd2, "S", 32'd500, "AAPL    ", 32'd5100);
    finalize_packet();

    send_frame();
    wait_tx_frame(2000, got);
    check_int("T2 order frame emitted", int'(got), 1);
    check_int("T2 exactly one frame",   tx_frame_count, 1);

    //------------------------------------------------------------------------
    $display("\n[T3/T4] Egress frame decode and FCS");
    //------------------------------------------------------------------------
    check_order_frame("T3", 8'h53 /* 'S' */, 32'd100, "AAPL    ",
                      32'd5000, 32'd1 /* first UserRefNum */);

    //------------------------------------------------------------------------
    $display("\n[T5] FS-12 latency telemetry");
    //------------------------------------------------------------------------
    latency = {txf[TELEM_OFF], txf[TELEM_OFF+1]};
    $display("  measured latency = %0d ticks (%0.1f ns @ %0.3f ns/tick)",
             latency, real'(latency) * CORE_PERIOD_NS, CORE_PERIOD_NS);
    // Parser stamp to TX Gen accept. Must be non-zero (they are separated by
    // the book, alpha and risk stages) and far below the 16-bit wrap.
    check_int("T5 latency non-zero",       int'(latency > 16'd0),     1);
    check_int("T5 latency below 1000 ticks", int'(latency < 16'd1000), 1);
    check_int("T5 timestamp did not wrap",  int'(ts_wrapped),          0);

    //------------------------------------------------------------------------
    $display("\n[T6] Flow control");
    //------------------------------------------------------------------------
    check_int("T6 RX CDC FIFO never back-pressured", rx_fifo_stall_n,        0);
    check_int("T6 Order Book never stalled parser",  book_stall_n,           0);
    check_int("T6 TX CDC FIFO never overflowed",     int'(tx_fifo_overflow),  0);
    check_int("T6 no orders dropped",                int'(order_drop_count),  0);
    check_int("T6 good frames left bad-frame count at 0", int'(dut.rx_bad_frame_count), 0);
    check_int("T6 good frames left bad-frame LED off",    int'(led_rx_bad),             0);

    //------------------------------------------------------------------------
    $display("\n[T7] ITCH Stock Locate >= NUM_ASSETS is discarded");
    //------------------------------------------------------------------------
    // Locate 6 truncates to book index 6, which is past the end of the
    // NUM_ASSETS=5 array. The Order Book must drop it outright.
    frames_before = tx_frame_count;
    build_encap(16'd2);
    itch_add(16'd6, 64'd10, "B", 32'd500, "ZZZZ    ", 32'd9000);
    itch_add(16'd6, 64'd11, "S", 32'd500, "ZZZZ    ", 32'd9100);
    finalize_packet();

    send_frame();
    repeat (600) @(posedge rgmii_rx_clk);
    check_int("T7 no order from out-of-range symbol",
              tx_frame_count - frames_before, 0);
    check_int("T7 no drop counted (update discarded, not lost)",
              int'(order_drop_count), 0);

    //------------------------------------------------------------------------
    $display("\n[T8] Sustained operation and UserRefNum allocation");
    //------------------------------------------------------------------------
    // Push the ask down hard on asset 1. First Add primes it, second triggers.
    frames_before = tx_frame_count;
    build_encap(16'd2);
    itch_add(16'd1, 64'd20, "B", 32'd400, "MSFT    ", 32'd8000);
    itch_add(16'd1, 64'd21, "S", 32'd400, "MSFT    ", 32'd8200);
    finalize_packet();

    send_frame();
    wait_tx_frame(2000, got);
    check_int("T8 second order frame emitted", int'(got), 1);
    // mid1 = 4000 (prime), mid2 = (8000 + 8200)/2 = 8100, delta = +4100 -> SELL
    //   at the bid 8000, qty min(400, 100) = 100, value 800_000 < 1_000_000
    check_order_frame("T8", 8'h53 /* 'S' */, 32'd100, "MSFT    ",
                      32'd8000, 32'd2 /* UserRefNum increments */);

    //------------------------------------------------------------------------
    $display("\n[T9] Ingress FCS error -> frame_bad -> order dropped by the Risk Gateway");
    //------------------------------------------------------------------------
    // The two Adds make the Alpha Engine emit an order (checked below at the
    // gateway input). The order waits in the gateway queue while the frame is
    // open; the bad FCS makes the parser pulse frame_bad, so the order must be
    // dropped and counted in u_risk.corrupt_drop_count.
    frames_before  = tx_frame_count;
    corrupt_before = int'(dut.u_risk.corrupt_drop_count);
    rxbad_before   = int'(dut.rx_bad_frame_count);
    bad_before     = frame_bad_n;
    good_before    = frame_good_n;
    order_before   = order_n;
    build_encap(16'd2);
    itch_add(16'd2, 64'd30,"B", 32'd300, "AMZN    ", 32'd6000);
    itch_add(16'd2, 64'd31, "S", 32'd300, "AMZN    ", 32'd6300);
    finalize_packet();

    send_frame(1'b1);                       // corrupt FCS
    wait_tx_frame(2000, got);

    check_int("T9 frame_bad pulsed once", frame_bad_n - bad_before, 1);
    check_int("T9 no frame_good", frame_good_n - good_before, 0);
    check_int("T9 alpha engine produced an order", (order_n > order_before) ? 1 : 0, 1);
    check_int("T9 order from the corrupt frame dropped (no OUCH frame)",
              int'(got), 0);
    check_int("T9 no TX frame counted", tx_frame_count - frames_before, 0);
    check_int("T9 corrupt_drop_count incremented by one",
              int'(dut.u_risk.corrupt_drop_count) - corrupt_before, 1);
    check_int("T9 bad-frame count up by one",
              int'(dut.rx_bad_frame_count) - rxbad_before, 1);
    check_int("T9 bad-frame LED lit", int'(led_rx_bad), 1);

    //------------------------------------------------------------------------
    $display("\n[T9b] Bad UDP checksum -> frame_bad -> order dropped by the Risk Gateway");
    //------------------------------------------------------------------------
    // Same shape as T9 on the unused asset 4, but with a good FCS and one bit
    // of the UDP checksum flipped, so only the parser's checksum check fires.
    frames_before  = tx_frame_count;
    corrupt_before = int'(dut.u_risk.corrupt_drop_count);
    rxbad_before   = int'(dut.rx_bad_frame_count);
    bad_before     = frame_bad_n;
    good_before    = frame_good_n;
    order_before   = order_n;
    build_encap(16'd2);
    itch_add(16'd4, 64'd35, "B", 32'd300, "NVDA    ", 32'd4000);
    itch_add(16'd4, 64'd36, "S", 32'd300, "NVDA    ", 32'd4300);
    finalize_packet();
    pkt[27] = pkt[27] ^ 8'h01;              // corrupt the UDP checksum

    send_frame();                           // good FCS
    wait_tx_frame(2000, got);

    check_int("T9b frame_bad pulsed once", frame_bad_n - bad_before, 1);
    check_int("T9b no frame_good", frame_good_n - good_before, 0);
    check_int("T9b alpha engine produced an order", (order_n > order_before) ? 1 : 0, 1);
    check_int("T9b order from the bad-checksum frame dropped (no OUCH frame)",
              int'(got), 0);
    check_int("T9b no TX frame counted", tx_frame_count - frames_before, 0);
    check_int("T9b corrupt_drop_count incremented by one",
              int'(dut.u_risk.corrupt_drop_count) - corrupt_before, 1);
    check_int("T9b bad UDP checksum not counted as bad frame",
              int'(dut.rx_bad_frame_count) - rxbad_before, 0);

    //------------------------------------------------------------------------
    $display("\n[T9c] Two messages, FIRST makes an order, bad FCS -> no OUCH frame");
    //------------------------------------------------------------------------
    // A bad frame must not release an order made earlier in the frame. Asset 2 already
    // has bid 6000 / ask 6300 from T9. Message 1 adds an ask at 5000: the mid
    // falls far below the EMA, so the Alpha Engine BUYS at once, long before
    // the frame ends. Message 2 adds a bid below the best bid (no top-of-book
    // change, no second order). The bad FCS shows only at the last byte, so the
    // gateway must hold the order until frame_bad and then drop it.
    //
    // First a good frame whose message the book discards (locate 6, as in T7).
    // Its frame_good clears the gateway's "last verdict was bad" memory left by
    // T9b, which would otherwise drop T9c's order by itself and hide a gateway
    // that does not hold orders.
    build_encap(16'd1);
    itch_add(16'd6, 64'd49, "B", 32'd100, "ZZZZ    ", 32'd9000);
    finalize_packet();
    good_before = frame_good_n;
    send_frame();
    repeat (300) @(posedge dut.core_clk);
    check_int("T9c clearing frame_good pulsed once", frame_good_n - good_before, 1);

    frames_before  = tx_frame_count;
    corrupt_before = int'(dut.u_risk.corrupt_drop_count);
    bad_before     = frame_bad_n;
    good_before    = frame_good_n;
    order_before   = order_n;
    hs_before      = handshake_n;
    build_encap(16'd2);
    itch_add(16'd2, 64'd50, "S", 32'd300, "AMZN    ", 32'd5000);
    itch_add(16'd2, 64'd51, "B", 32'd300, "AMZN    ", 32'd5500);
    finalize_packet();

    send_frame(1'b1);                       // corrupt FCS
    wait_tx_frame(2000, got);
    repeat (50) @(posedge dut.core_clk);

    check_int("T9c alpha engine produced exactly one order", order_n - order_before, 1);
    check_int("T9c order came before the frame verdict", (order_cyc < bad_cyc) ? 1 : 0, 1);
    check_int("T9c frame_bad pulsed once", frame_bad_n - bad_before, 1);
    check_int("T9c no frame_good", frame_good_n - good_before, 0);
    check_int("T9c no OUCH frame left", int'(got), 0);
    check_int("T9c no TX frame counted", tx_frame_count - frames_before, 0);
    check_int("T9c TX Generator took no order", handshake_n - hs_before, 0);
    check_int("T9c corrupt_drop_count incremented by one",
              int'(dut.u_risk.corrupt_drop_count) - corrupt_before, 1);

    //------------------------------------------------------------------------
    $display("\n[T9d] Same two-message frame, good FCS -> order leaves after frame_good");
    //------------------------------------------------------------------------
    // Asset 4 has bid 4000 / ask 4300 from T9b. Message 1 adds an ask at 3000
    // (SELL at the bid); message 2 adds a bid below the best bid.
    frames_before  = tx_frame_count;
    corrupt_before = int'(dut.u_risk.corrupt_drop_count);
    rxbad_before   = int'(dut.rx_bad_frame_count);
    bad_before     = frame_bad_n;
    good_before    = frame_good_n;
    order_before   = order_n;
    hs_before      = handshake_n;
    build_encap(16'd2);
    itch_add(16'd4, 64'd60, "S", 32'd300, "TSLA    ", 32'd3000);
    itch_add(16'd4, 64'd61, "B", 32'd300, "TSLA    ", 32'd3500);
    finalize_packet();

    send_frame();                           // good FCS
    wait_tx_frame(2000, got);

    check_int("T9d alpha engine produced exactly one order", order_n - order_before, 1);
    check_int("T9d frame_good pulsed once", frame_good_n - good_before, 1);
    check_int("T9d no frame_bad", frame_bad_n - bad_before, 0);
    check_int("T9d order came before the frame verdict", (order_cyc < good_cyc) ? 1 : 0, 1);
    check_int("T9d TX Generator took the order after frame_good",
              (handshake_n - hs_before == 1 && handshake_cyc > good_cyc) ? 1 : 0, 1);
    check_int("T9d OUCH frame left", int'(got), 1);
    check_int("T9d one TX frame counted", tx_frame_count - frames_before, 1);
    check_int("T9d corrupt_drop_count unchanged",
              int'(dut.u_risk.corrupt_drop_count) - corrupt_before, 0);
    check_int("T9d good frame after bad ones not counted",
              int'(dut.rx_bad_frame_count) - rxbad_before, 0);

    //------------------------------------------------------------------------
    $display("\n[T11] Latency probe: tIND/tLI to tFO, per stage, 10 repetitions");
    //------------------------------------------------------------------------
    // Runs before T10 because the kill switch latches until reset.
    run_latency_probe();

    //------------------------------------------------------------------------
    $display("\n[T10] Hardware kill switch (FS-10)");
    //------------------------------------------------------------------------
    // viol_kill_switch latches until reset, so this must run last.
    hw_kill_switch_n = 1'b0;   // active-low: drive low = press the key = assert kill
    
    // Check at 0.4x and 2x the kill debounce time.
    #(KILL_DEBOUNCE_NS * 2 / 5);
    check_int("T10 kill not active before the debounce time", int'(led_kill_n), 1);
    #(KILL_DEBOUNCE_NS * 8 / 5);
    
    // Check that the Kill Switch LED lit up (active-low = 0)
    check_int("T10 kill switch LED lit up (led_kill_n == 0)", int'(led_kill_n), 0);

    frames_before = tx_frame_count;
    build_encap(16'd2);
    itch_add(16'd3, 64'd40, "B", 32'd200, "GOOG    ", 32'd7000);
    itch_add(16'd3, 64'd41, "S", 32'd200, "GOOG    ", 32'd7400);
    finalize_packet();

    send_frame();
    repeat (800) @(posedge rgmii_rx_clk);
    check_int("T10 kill switch suppressed the order",
              tx_frame_count - frames_before, 0);

    //------------------------------------------------------------------------
    $display("\n==============================================================");
    $display("  commontrader_top_tb : %0d checks, %0d failures", checks, errors);
    if (errors == 0) $display("  RESULT: ALL TESTS PASSED");
    else             $display("  RESULT: %0d FAILURE(S)", errors);
    $display("==============================================================\n");
    $finish;
  end

  //--------------------------------------------------------------------------
  // Global watchdog
  //--------------------------------------------------------------------------
  initial begin
    #200_000_000;
    $display("  [FAIL] watchdog timeout -- the chip stopped making progress");
    $display("  commontrader_top_tb : %0d checks, %0d failures", checks, errors + 1);
    $display("  RESULT: TIMEOUT");
    $finish;
  end

endmodule
