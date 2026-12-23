//==============================================================================
// commontrader_top_tb
//
// Full-chip integration bench. An ITCH update sent in at the RGMII RX pins must come out
// as a correct OUCH Enter Order frame at the RGMII TX pins.
//
// Nothing between the two is stubbed. Every block, both CDC FIFOs and both MACs are in the
// path. A monitor decodes the TX pins and flow-control counters run over the whole test.
// Outside SYNTHESIS the IDDR and ODDR stages are behavioural.
//
// Tests
//   T1   reset and idle, no spurious TX and the telemetry is clear
//   T2   two ITCH Adds produce exactly one OUCH order
//   T3   the egress frame, field by field, with no TX_ER byte, and its FCS (T4)
//   T5   the FS-12 latency trailer is non-zero and plausible. T6 no overflow or back-pressure
//   T7   an ITCH locate past the last asset is discarded, also locate 256 whose low byte is
//        asset 0. T8 UserRefNum rises by one
//   T8b  almost full holds two orders, each is booked once. A mid move of 800 trades
//   T9   bad FCS (T9, T9c) or bad UDP checksum (T9b) drops the order, good FCS (T9d) sends it
//   T11  latency probe, per stage ([LAT] lines), with bounds on the stages. Runs before T10
//   T12  status LEDs the other tests never light, TX FIFO overflow, order drop and heartbeat
//   T13  16-bit counters stop at 65535, timestamp wrap, bad-frame LED falls. Runs before T10
//   T10  kill switch (FS-10) suppresses the outbound path
//   T14  reset key pressed mid-run clears every counter, flag, the book and the order table,
//        then the chip trades as it did after power-up
//   T15  a link drop after the chip was in use keeps trading off until the reset key (T15c), a
//        drop before that (T15a) does not. T15d the kill key keeps it off after it is released
//   T16  a kill key held through a reset blocks orders as soon as packets can arrive, and
//        after it is released. T16b a tap of the key while the link is down blocks them too
//
// It runs about 0.5 ms of simulated time. With run_tb.py --synth it runs the real primitives
// with the same short timers, time not measured. A watchdog stops it at 200 ms.
// See TODO.md, "Latency measurement on the board" and "Speed up the chip".
//==============================================================================

`timescale 1ns/1ps

module commontrader_top_tb
  import ct_pkg::*;
;

  import ct_tb_pkg::*;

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

  bit rx_clock_on = 1'b1;  // cleared by T15 to drop the link

  always #4 begin  // 125 MHz RGMII
    if (rx_clock_on) begin
      rgmii_rx_clk = ~rgmii_rx_clk;
    end
  end

  // DUT pins
  logic [3:0] rgmii_rxd;
  logic       rgmii_rx_ctl;
  logic       rgmii_tx_clk;
  logic [3:0] rgmii_txd;
  logic       rgmii_tx_ctl;
  logic       hw_kill_switch_n;  // the board key idles high
  logic       eth_phy_rst_n;
  logic       led_heartbeat_n;
  logic       led_kill_n;
  logic       led_drop_n;
  logic       led_overflow_n;
  logic       led_rx_bad;

  // Telemetry read from inside the DUT
  logic [15:0] order_drop_count;
  logic        tx_fifo_overflow;
  logic        ts_wrapped;

  // A locally administered destination MAC, so the dst MAC check in check_order_frame proves
  // that the DST_MAC parameter reaches the TX MAC. tx_mac_core_tb covers the default.
  localparam logic [47:0] TB_DST_MAC = 48'h02_C0_FF_EE_00_01;

  // Kill key debounce time with the fast timers, which apply with the real primitives too.
  // RESET_HOLD_NS is a reset key press over its debounce. LINK_TIMEOUT_NS bounds a wait
  // for the resets after a key press or a link drop.
  localparam int KILL_DEBOUNCE_NS = 5_000;
  localparam int RESET_HOLD_NS    = 10_000;
  localparam int LINK_TIMEOUT_NS  = 100_000;

  commontrader_top #(
    .ENGINE_RATE_LIMIT(0),
    .DST_MAC(TB_DST_MAC),
    .SIM_FAST_TIMERS(1'b1)  // reset and kill timers in microseconds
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

  // CRC-32 (IEEE 802.3, reflected), one byte at a time
  function automatic logic [31:0] crc32_byte(input logic [31:0] c_in,
                                             input logic [7:0]  d);
    logic [31:0] c;
    c = c_in ^ {24'h0, d};
    for (int i = 0; i < 8; i++) begin
      c = c[0] ? ((c >> 1) ^ 32'hEDB88320) : (c >> 1);
    end
    return c;
  endfunction

  // Ingress packet builder. Host 192.168.0.2 sends ITCH to the FPGA 192.168.0.1 on UDP port
  // 50001, because the parser's packet filter drops anything else.
  localparam logic [31:0] SRC_IP   = 32'hC0A8_0002;
  localparam logic [31:0] DST_IP   = 32'hC0A8_0001;
  localparam logic [15:0] SRC_PORT = 16'd1234;
  localparam logic [15:0] DST_PORT = 16'd50001;

  logic [7:0] pkt [0:1023];  // IPv4 packet being built
  int         pkt_len;       // bytes in pkt

  task automatic put8(input logic [7:0] v);
    pkt[pkt_len] = v;
    pkt_len++;
  endtask

  task automatic put16(input logic [15:0] v);
    put8(v[15:8]);
    put8(v[7:0]);
  endtask

  task automatic put32(input logic [31:0] v);
    put16(v[31:16]);
    put16(v[15:0]);
  endtask

  task automatic put48(input logic [47:0] v);
    put16(v[47:32]);
    put32(v[31:0]);
  endtask

  task automatic put64(input logic [63:0] v);
    put32(v[63:32]);
    put32(v[31:0]);
  endtask

  // IPv4, UDP and MoldUDP64 headers. finalize_packet fills in the lengths and the UDP checksum.
  task automatic build_encap(input logic [15:0] num_msgs);
    pkt_len = 0;
    put8(8'h45);
    put8(8'h00);
    put16(16'd0);                // total length
    put16(16'd0);                // identification
    put16(16'h4000);             // DF
    put8(8'd64);                 // TTL
    put8(8'd17);                 // protocol UDP
    put16(16'd0);                // IP checksum, the DUT does not check it
    put32(SRC_IP);
    put32(DST_IP);
    put16(SRC_PORT);
    put16(DST_PORT);
    put16(16'd0);                // UDP length
    put16(16'd0);                // UDP checksum
    for (int i = 0; i < 10; i++) begin
      put8(8'h20);               // MoldUDP64 session, spaces
    end
    put64(64'd1);                // sequence number
    put16(num_msgs);             // message count
  endtask

  task automatic itch_add(input logic [15:0] locate, input logic [63:0] ref_num,
                          input logic [7:0]  side_ch, input logic [31:0] shares,
                          input logic [63:0] stock,  input logic [31:0] price);
    put16(16'd36);
    put8("A");
    put16(locate);
    put16(16'd0);
    put48(48'd0);
    put64(ref_num);
    put8(side_ch);
    put32(shares);
    put64(stock);
    put32(price);
  endtask

  // Patch the length fields and compute the UDP checksum over the pseudo-header and datagram
  task automatic finalize_packet();
    int unsigned sum;
    int          udp_len;
    logic [15:0] csum;
    logic [7:0]  high_byte;
    logic [7:0]  low_byte;

    pkt[2]  = 8'(pkt_len >> 8);
    pkt[3]  = 8'(pkt_len);
    udp_len = pkt_len - 20;
    pkt[24] = 8'(udp_len >> 8);
    pkt[25] = 8'(udp_len);
    pkt[26] = 8'h00;
    pkt[27] = 8'h00;

    sum  = 0;
    sum += 32'(SRC_IP[31:16]);
    sum += 32'(SRC_IP[15:0]);
    sum += 32'(DST_IP[31:16]);
    sum += 32'(DST_IP[15:0]);
    sum += 32'h0000_0011;
    sum += 32'(udp_len);
    for (int i = 20; i < pkt_len; i += 2) begin
      high_byte = pkt[i];
      low_byte  = (i + 1 < pkt_len) ? pkt[i+1] : 8'h00;
      sum      += 32'({high_byte, low_byte});
    end
    sum  = (sum & 32'h0000_FFFF) + (sum >> 16);
    sum  = (sum & 32'h0000_FFFF) + (sum >> 16);
    csum = ~sum[15:0];
    if (csum == 16'h0000) begin
      csum = 16'hFFFF;  // RFC 768
    end
    pkt[26] = csum[15:8];
    pkt[27] = csum[7:0];
  endtask

  // RGMII ingress driver. Each nibble changes in the middle of its half period, because a change
  // at the clock edge races the DUT's capture flops and simulators resolve that race differently.
  localparam int RXB_MAX = 1400;

  real rx_byte_time [0:RXB_MAX-1];  // time each byte was complete on the RX pins
  int  rx_byte_count = 0;           // bytes sent since this counter was last cleared

  task automatic send_byte(input logic [7:0] data, input logic err = 1'b0);
    @(negedge rgmii_rx_clk);
    #2;                           // settle inside the low phase
    rgmii_rxd    = data[3:0];     // sampled by the DUT on the rising edge
    rgmii_rx_ctl = 1'b1;
    @(posedge rgmii_rx_clk);
    #2;                           // settle inside the high phase
    rgmii_rxd    = data[7:4];     // sampled on the falling edge
    rgmii_rx_ctl = 1'b1 ^ err;    // the falling edge carries RXDV ^ RXER

    // The byte is complete on the pins at the falling edge that samples its high nibble.
    // The latency probe (T11) uses this time for tIND and tLI.
    if (rx_byte_count < RXB_MAX) begin
      rx_byte_time[rx_byte_count] = $realtime + 2.0;
    end
    rx_byte_count++;
  endtask

  // Wrap the built packet in an Ethernet frame and clock it in
  task automatic send_frame(input bit corrupt_fcs = 1'b0);
    logic [7:0]  frame [0:1279];
    int          frame_len;
    logic [31:0] crc;

    // The 14-byte L2 header, then the IP packet
    for (int i = 0; i < 6; i++) begin
      frame[i] = 8'hAA;  // dst MAC
    end
    for (int i = 6; i < 12; i++) begin
      frame[i] = 8'hBB;  // src MAC
    end
    frame[12] = 8'h08;  // ethertype IPv4
    frame[13] = 8'h00;
    for (int i = 0; i < pkt_len; i++) begin
      frame[14 + i] = pkt[i];
    end
    frame_len = 14 + pkt_len;

    crc = 32'hFFFF_FFFF;
    for (int i = 0; i < frame_len; i++) begin
      crc = crc32_byte(crc, frame[i]);
    end
    crc = ~crc;
    if (corrupt_fcs) begin
      crc = ~crc;  // deliberately wrong
    end

    for (int i = 0; i < 7; i++) begin
      send_byte(8'h55);
    end
    send_byte(8'hD5);
    for (int i = 0; i < frame_len; i++) begin
      send_byte(frame[i]);
    end
    send_byte(crc[7:0]);
    send_byte(crc[15:8]);
    send_byte(crc[23:16]);
    send_byte(crc[31:24]);

    @(negedge rgmii_rx_clk);
    #2;
    rgmii_rx_ctl = 1'b0;
    rgmii_rxd    = 4'h0;
    repeat (12) @(posedge rgmii_rx_clk);  // inter-frame gap
  endtask

  // RGMII egress monitor. Rebuilds each frame from the pins on the transmit clock, as the PHY does.
  // TX_CTL is high on the rising edge of a byte, and low on its falling edge when it has TX_ER.
  logic [7:0] captured_frame [0:511];  // last completed frame
  int         captured_len;            // its length in bytes
  int         captured_error_bytes;    // its bytes with TX_ER
  int         tx_frame_count;          // frames completed so far

  logic [7:0] assembling [0:511];  // frame being received
  int         assembling_len;      // its length so far
  logic       assembling_active;   // a frame is open
  int         assembling_errors;   // bytes with TX_ER so far

  initial begin
    captured_len         = 0;
    captured_error_bytes = 0;
    tx_frame_count       = 0;
    assembling_len       = 0;
    assembling_active    = 1'b0;
    assembling_errors    = 0;

    forever begin
      logic [3:0] low_nibble;
      logic [3:0] high_nibble;
      logic       tx_en;
      logic       ctl_fall;

      @(posedge rgmii_tx_clk);
      #1;
      low_nibble = rgmii_txd;
      tx_en      = rgmii_tx_ctl;

      @(negedge rgmii_tx_clk);
      #1;
      high_nibble = rgmii_txd;
      ctl_fall    = rgmii_tx_ctl;

      if (tx_en) begin
        if (!ctl_fall) begin
          assembling_errors++;
        end
        if (assembling_len < 512) begin
          assembling[assembling_len] = {high_nibble, low_nibble};
          assembling_len++;
        end
        assembling_active = 1'b1;
      end else if (assembling_active) begin
        for (int i = 0; i < assembling_len; i++) begin
          captured_frame[i] = assembling[i];
        end
        captured_len         = assembling_len;
        captured_error_bytes = assembling_errors;
        tx_frame_count++;
        assembling_len    = 0;
        assembling_active = 1'b0;
        assembling_errors = 0;
      end
    end
  end

  // Block until another frame lands, or give up
  task automatic wait_tx_frame(input int timeout_cycles, output bit got);
    int start_count;
    start_count = tx_frame_count;
    got = 1'b0;
    for (int i = 0; i < timeout_cycles; i++) begin
      @(posedge rgmii_rx_clk);
      if (tx_frame_count > start_count) begin
        got = 1'b1;
        repeat (2) @(posedge rgmii_rx_clk);  // let captured_frame settle
        break;
      end
    end
  endtask

  // Big-endian field extraction from the captured frame
  function automatic logic [31:0] captured32(input int off);
    return {captured_frame[off], captured_frame[off+1], captured_frame[off+2],
            captured_frame[off+3]};
  endfunction

  function automatic logic [63:0] captured64(input int off);
    return {captured_frame[off],   captured_frame[off+1], captured_frame[off+2],
            captured_frame[off+3], captured_frame[off+4], captured_frame[off+5],
            captured_frame[off+6], captured_frame[off+7]};
  endfunction

  // Egress frame geometry, see the byte map in outbound_tx_generator.sv
  //   0 to 7     preamble and SFD
  //   8 to 21    L2 header
  //   22 to 98   IP (20), UDP (8), OUCH (47) and telemetry (2), a 77-byte payload
  //   99 to 102  FCS
  localparam int L2_OFF    = 8;
  localparam int PAY_OFF   = 22;  // first IPv4 byte
  localparam int OUCH_OFF  = PAY_OFF + 28;
  localparam int TELEM_OFF = PAY_OFF + 75;
  localparam int FRAME_LEN = 103;

  // Flow-control monitors. These paths cannot absorb back-pressure, so one stall is a failure.
  // They are counters because a flag set here may not reach the test under every optimiser.
  int rx_fifo_stall_count;  // RX CDC FIFO refused a byte the RX MAC had to write
  int book_stall_count;     // Order Book lowered tready on the parser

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

  // Frame verdicts, alpha orders and TX Generator handshakes for T9 to T9d, with the cycle of the
  // latest of each. Sampled on the falling edge so a one-cycle pulse counts once.
  int cycle_count;       // core_clk cycles since reset
  int frame_bad_count;   // parser frame_bad pulses
  int frame_good_count;  // parser frame_good pulses
  int order_count;       // cycles with an order at the gateway input
  int handshake_count;   // orders the TX Generator took
  int bad_cycle;         // cycle of the latest frame_bad, -1 for never
  int good_cycle;        // cycle of the latest frame_good, -1 for never
  int order_cycle;       // cycle of the latest order, -1 for never
  int handshake_cycle;   // cycle of the latest handshake, -1 for never

  initial begin
    cycle_count      = 0;
    frame_bad_count  = 0;
    frame_good_count = 0;
    order_count      = 0;
    handshake_count  = 0;
    bad_cycle        = -1;
    good_cycle       = -1;
    order_cycle      = -1;
    handshake_cycle  = -1;
  end

  always @(negedge dut.core_clk) begin
    if (dut.core_rst_n) begin
      cycle_count++;
      if (dut.frame_bad) begin
        frame_bad_count++;
        bad_cycle = cycle_count;
      end
      if (dut.frame_good) begin
        frame_good_count++;
        good_cycle = cycle_count;
      end
      if (dut.order_tvalid) begin
        order_count++;
        order_cycle = cycle_count;
      end
      if (dut.tx_tvalid && dut.trade_tready) begin
        handshake_count++;
        handshake_cycle = cycle_count;
      end
    end
  end

  // Field checks over a captured OUCH order frame
  task automatic check_order_frame(input string       label,
                                   input logic [7:0]  exp_side,
                                   input logic [31:0] exp_qty,
                                   input logic [63:0] exp_symbol,
                                   input logic [31:0] exp_price,
                                   input logic [31:0] exp_userref);
    logic [31:0] residue;
    bit          preamble_ok;

    check_int({label, " frame length"}, captured_len, FRAME_LEN);
    check_int({label, " no byte with TX_ER"}, captured_error_bytes, 0);

    preamble_ok = 1'b1;
    for (int i = 0; i < 7; i++) begin
      if (captured_frame[i] !== 8'h55) begin
        preamble_ok = 1'b0;
      end
    end
    if (captured_frame[7] !== 8'hD5) begin
      preamble_ok = 1'b0;
    end
    check_int({label, " preamble + SFD"}, int'(preamble_ok), 1);

    // Ethernet
    check_hex({label, " dst MAC"}, {16'h0, captured_frame[L2_OFF+0], captured_frame[L2_OFF+1],
              captured_frame[L2_OFF+2], captured_frame[L2_OFF+3], captured_frame[L2_OFF+4],
              captured_frame[L2_OFF+5]},
              {16'h0, TB_DST_MAC});
    check_hex({label, " src MAC"}, {16'h0, captured_frame[L2_OFF+6], captured_frame[L2_OFF+7],
              captured_frame[L2_OFF+8], captured_frame[L2_OFF+9], captured_frame[L2_OFF+10],
              captured_frame[L2_OFF+11]},
              64'h0000_000A_3501_0203);
    check_hex({label, " ethertype"}, 64'({captured_frame[L2_OFF+12], captured_frame[L2_OFF+13]}),
              64'h0800);

    // IPv4
    check_hex({label, " IP version/IHL"}, 64'(captured_frame[PAY_OFF]), 64'h45);
    check_int({label, " IP total length"},
              int'({captured_frame[PAY_OFF+2], captured_frame[PAY_OFF+3]}), 77);
    check_int({label, " IP protocol (UDP)"}, int'(captured_frame[PAY_OFF+9]), 17);

    // UDP
    check_int({label, " UDP src port"},
              int'({captured_frame[PAY_OFF+20], captured_frame[PAY_OFF+21]}), 50000);
    check_int({label, " UDP dst port"},
              int'({captured_frame[PAY_OFF+22], captured_frame[PAY_OFF+23]}), 50001);
    check_int({label, " UDP length"},
              int'({captured_frame[PAY_OFF+24], captured_frame[PAY_OFF+25]}), 57);

    // OUCH 5.0 Enter Order
    check_hex({label, " OUCH type 'O'"},   64'(captured_frame[OUCH_OFF]),   64'h4F);
    check_int({label, " OUCH UserRefNum"}, int'(captured32(OUCH_OFF+1)),   int'(exp_userref));
    check_hex({label, " OUCH side"},       64'(captured_frame[OUCH_OFF+5]), 64'(exp_side));
    check_int({label, " OUCH quantity"},   int'(captured32(OUCH_OFF+6)),   int'(exp_qty));
    check_hex({label, " OUCH symbol"},     captured64(OUCH_OFF+10),        exp_symbol);
    check_hex({label, " OUCH price hi 4B (zero-ext)"},
              64'(captured32(OUCH_OFF+18)), 64'h0);
    check_int({label, " OUCH price"},      int'(captured32(OUCH_OFF+22)),  int'(exp_price));

    // 802.3 FCS residue over the L2 header, the payload and the FCS
    residue = 32'hFFFF_FFFF;
    for (int i = L2_OFF; i < captured_len; i++) begin
      residue = crc32_byte(residue, captured_frame[i]);
    end
    check_hex({label, " FCS residue (802.3)"}, 64'(residue), 64'hDEBB20E3);
  endtask

  // Latency probe (T11), with the STAC-T0 names. ACTIONABLE is tFO - tIND and LIFO is tFO - tLI.
  //   tIND  last byte of the ITCH message that makes the order, on the RX pins
  //   tLI   last FCS byte of the inbound frame, on the RX pins
  //   tFO   first preamble nibble of the order frame, on the TX pins (TX_CTL up)
  localparam int LAT_REPS = 10;  // two rounds of the 5 RX start phases
  localparam int LAT_EVS  = 11;  // events per repetition

  // Bounds on the stages outside the core, in ns. A FIFO crossing varies by up to one read clock
  // period with the phase between the clocks. A synchroniser stage less or more is out of bounds.
  localparam real RX_MAC_MIN_NS     = 11.9;   // 2->3, a fixed number of RX cycles after the pins
  localparam real RX_MAC_MAX_NS     = 12.1;
  localparam real RX_FIFO_MIN_NS    = 16.8;   // 3->4, one RX clock, then the third core edge
  localparam real RX_FIFO_MAX_NS    = 21.4;
  localparam real TX_FIFO_MIN_NS    = 20.4;   // 9->10, one core clock, then the third TX edge
  localparam real TX_FIFO_MAX_NS    = 28.5;
  localparam real TX_MAC_MIN_NS     = 15.9;   // 10->11, a fixed number of TX cycles
  localparam real TX_MAC_MAX_NS     = 16.1;
  localparam real ACTIONABLE_MIN_NS = 203.9;  // 1->11, tIND to tFO, the sum of all stages
  localparam real ACTIONABLE_MAX_NS = 220.1;

  real lat_time     [1:LAT_EVS];        // events of the repetition in flight
  real lat_rep_time [0:LAT_REPS*16-1];  // all repetitions, indexed rep * 16 + event
  int  lat_armed      = 0;              // events are recorded while 1
  real core_edge_time = 0.0;            // latest core_clk rising edge
  real rx_edge_time   = 0.0;            // latest RX clock rising edge
  int  rx_edge_count  = 0;              // RX clock rising edges since time 0

  initial begin
    for (int event_idx = 1; event_idx <= LAT_EVS; event_idx++) begin
      lat_time[event_idx] = -1.0;
    end
  end

  // Records the time of an event, first hit only
  task automatic lat_hit(input int event_idx, input real when);
    if (lat_armed != 0 && lat_time[event_idx] < 0.0) begin
      lat_time[event_idx] = when;
    end
  endtask

  always @(posedge dut.core_clk) begin
    core_edge_time = $realtime;
  end

  always @(posedge rgmii_rx_clk) begin
    rx_edge_time = $realtime;
    rx_edge_count++;
  end

  // Events 3 to 10 are seen on a falling edge and stamped with the rising edge before it, so two
  // events of one clock domain differ by whole cycles.
  always @(negedge rgmii_rx_clk) if (sys_rst_n) begin
    // The tlast beat of the RX MAC carries the last payload byte. For a one-message frame
    // that is the last byte of the message.
    if (dut.mac_tvalid && dut.mac_tlast) begin
      lat_hit(3, rx_edge_time);  // RX MAC last message byte
    end

    // The TX MAC sends the preamble and L2 header itself, and raises tready for the payload
    // about 20 cycles after tFO. So tvalid alone marks the event.
    if (dut.tx_mac_tvalid) begin
      lat_hit(10, rx_edge_time);  // TX FIFO has a byte for the TX MAC
    end
  end

  always @(negedge dut.core_clk) if (dut.core_rst_n) begin
    if (dut.rx_fifo_tvalid && dut.rx_fifo_tready && dut.rx_fifo_tlast) begin
      lat_hit(4, core_edge_time);  // parser takes the last message byte from the RX FIFO
    end
    if (dut.upd_tvalid) begin
      lat_hit(5, core_edge_time);  // book update presented
    end
    if (dut.tob_updated[0]) begin
      lat_hit(6, core_edge_time);  // top of book updated
    end
    if (dut.order_tvalid) begin
      lat_hit(7, core_edge_time);  // alpha order
    end
    if (dut.tx_tvalid && dut.trade_tready) begin
      lat_hit(8, core_edge_time);  // gateway to TX Generator handshake
    end
    if (dut.tx_byte_tvalid) begin
      lat_hit(9, core_edge_time);  // first byte into the TX FIFO
    end
  end

  always @(posedge rgmii_tx_ctl) begin
    lat_hit(11, $realtime);  // tFO
  end

  // Minimum, median and maximum over the repetitions of (event b - event a)
  task automatic lat_stats(input int a, input int b,
                           output real min_ns, output real median_ns, output real max_ns);
    real d [0:LAT_REPS-1];
    real swap;
    for (int r = 0; r < LAT_REPS; r++) begin
      d[r] = lat_rep_time[r*16 + b] - lat_rep_time[r*16 + a];
    end
    for (int i = 0; i < LAT_REPS - 1; i++) begin
      for (int j = 0; j < LAT_REPS - 1 - i; j++) begin
        if (d[j] > d[j+1]) begin
          swap   = d[j];
          d[j]   = d[j+1];
          d[j+1] = swap;
        end
      end
    end
    min_ns    = d[0];
    max_ns    = d[LAT_REPS-1];
    median_ns = (d[LAT_REPS/2 - 1] + d[LAT_REPS/2]) / 2.0;
  endtask

  // Prints one [LAT] row, with core cycles for the stages in the core domain
  task automatic lat_row(input string name, input int a, input int b, input bit core);
    real min_ns;
    real median_ns;
    real max_ns;
    lat_stats(a, b, min_ns, median_ns, max_ns);
    if (core) begin
      $display("[LAT] %-34s | %0.1f / %0.1f / %0.1f | %0.1f / %0.1f / %0.1f",
               name, min_ns, median_ns, max_ns,
               min_ns / CORE_PERIOD_NS, median_ns / CORE_PERIOD_NS, max_ns / CORE_PERIOD_NS);
    end else begin
      $display("[LAT] %-34s | %0.1f / %0.1f / %0.1f | -", name, min_ns, median_ns, max_ns);
    end
  endtask

  // Every repetition must show exactly exp core cycles for this stage
  task automatic lat_check_cycles(input string name, input int a, input int b,
                                  input int exp);
    real min_ns;
    real median_ns;
    real max_ns;
    lat_stats(a, b, min_ns, median_ns, max_ns);
    check_int({name, " min cycles"}, $rtoi(min_ns / CORE_PERIOD_NS + 0.5), exp);
    check_int({name, " max cycles"}, $rtoi(max_ns / CORE_PERIOD_NS + 0.5), exp);
  endtask

  // Every repetition of this stage must lie within the bounds
  task automatic lat_check_ns(input string name, input int a, input int b,
                              input real low_ns, input real high_ns);
    real min_ns;
    real median_ns;
    real max_ns;
    lat_stats(a, b, min_ns, median_ns, max_ns);
    $display("[LAT] %s min %0.1f ns, max %0.1f ns, bounds %0.1f to %0.1f ns",
             name, min_ns, max_ns, low_ns, high_ns);
    check_int({name, " within bounds"}, int'(min_ns >= low_ns && max_ns <= high_ns), 1);
  endtask

  // Sends one-message frames, each a higher bid on asset 0. The mid stays far above the EMA, so
  // the engine sells every time. With no engine cooldown, the gateway token bucket is checked.
  task automatic run_latency_probe();
    int  phase;
    int  order_before;
    int  frames_before;
    int  missing;
    int  wrong_frames;
    int  wrong_orders;
    bit  got_l;
    int  aligned;
    int  misaligned;
    real spread;
    real act_min;
    real act_median;
    real act_max;

    wrong_frames = 0;
    wrong_orders = 0;
    missing      = 0;
    misaligned   = 0;

    $display("[LAT] token bucket before the probe: %0d (need %0d)",
             int'(dut.u_risk.token_bucket), LAT_REPS);
    check_int("T11 token bucket covers every repetition",
              int'(int'(dut.u_risk.token_bucket) >= LAT_REPS), 1);

    for (int rep = 0; rep < LAT_REPS; rep++) begin
      phase = rep % 5;
      repeat (100) @(posedge rgmii_rx_clk);  // TX idle, no frame open

      // Start on RX edge "phase" of the 40 ns pattern, where 5 RX periods equal 9 core periods.
      // The MAC samples on RX edges, so these 5 starts are the only distinct phases.
      aligned = 0;
      for (int tries = 0; tries < 6 && aligned == 0; tries++) begin
        @(negedge rgmii_rx_clk);
        if (((rx_edge_count - 1) % 5) == phase) begin
          aligned = 1;
        end
      end
      if (aligned == 0) begin
        misaligned++;
      end

      for (int event_idx = 1; event_idx <= LAT_EVS; event_idx++) begin
        lat_time[event_idx] = -1.0;
      end
      order_before  = order_count;
      frames_before = tx_frame_count;
      rx_byte_count = 0;
      lat_armed     = 1;

      build_encap(16'd1);
      itch_add(16'd0, 64'd100 + 64'(rep), "B", 32'd500, "AAPL    ", 32'd9000 + 32'(10 * rep));
      finalize_packet();
      send_frame();
      lat_time[2] = rx_byte_time[rx_byte_count - 1];  // tLI, the last FCS byte
      lat_time[1] = rx_byte_time[rx_byte_count - 5];  // tIND, the last message byte
      wait_tx_frame(2000, got_l);
      repeat (50) @(posedge dut.core_clk);
      lat_armed = 0;

      if (tx_frame_count - frames_before != 1) begin
        wrong_frames++;
      end
      if (order_count - order_before != 1) begin
        wrong_orders++;
      end
      for (int event_idx = 1; event_idx <= LAT_EVS; event_idx++) begin
        lat_rep_time[rep*16 + event_idx] = lat_time[event_idx];
        if (lat_time[event_idx] < 0.0) begin
          missing++;
        end
      end
      $display("[LAT] rep %0d phase %0d: ACTIONABLE %0.1f ns, LIFO %0.1f ns",
               rep, phase, lat_time[11] - lat_time[1], lat_time[11] - lat_time[2]);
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

    // Each core stage takes the cycles its RTL header gives. Event 5 is the book's IDLE accept
    // cycle, as tready is high in IDLE, so the book reads 10, IDLE through STORE.
    lat_check_cycles("T11 parser (4->5)",  4, 5, 2);
    lat_check_cycles("T11 book (5->6)",    5, 6, 10);
    lat_check_cycles("T11 alpha (6->7)",   6, 7, 4);
    lat_check_cycles("T11 gateway (7->8)", 7, 8, 6);

    // The other stages cross clocks or sit in the MACs. The real primitives have their own
    // delays, so the bounds hold for the behavioural models only.
`ifndef SYNTHESIS
    lat_check_ns("T11 RX MAC (2->3)",    2,  3, RX_MAC_MIN_NS,     RX_MAC_MAX_NS);
    lat_check_ns("T11 RX FIFO (3->4)",   3,  4, RX_FIFO_MIN_NS,    RX_FIFO_MAX_NS);
    lat_check_ns("T11 TX FIFO (9->10)",  9, 10, TX_FIFO_MIN_NS,    TX_FIFO_MAX_NS);
    lat_check_ns("T11 TX MAC (10->11)", 10, 11, TX_MAC_MIN_NS,     TX_MAC_MAX_NS);
    lat_check_ns("T11 ACTIONABLE (1->11)", 1, 11, ACTIONABLE_MIN_NS, ACTIONABLE_MAX_NS);
`endif

    lat_stats(1, 11, act_min, act_median, act_max);
    spread = act_max - act_min;
    $display("[LAT] ACTIONABLE spread (max - min) %0.1f ns, bound 56.0 ns", spread);
    check_int("T11 ACTIONABLE spread below 40 ns + 16 ns margin",
              int'(spread < 56.0), 1);
  endtask

  // Makes the TX FIFO write side report not ready for the first bytes of the next frame. The
  // FIFO itself stays ready, so the frame is intact, only the overflow flag sees a refused byte.
  bit overflow_probe = 1'b0;

  always @(posedge dut.tx_byte_tvalid) begin
    if (overflow_probe) begin
      overflow_probe = 1'b0;
      force dut.tx_fifo_wr_ready = 1'b0;
      repeat (2) @(posedge dut.core_clk);
      release dut.tx_fifo_wr_ready;
    end
  end

  // Waits for the PHY reset pin and both domain resets to be released, then a few core clocks.
  // The waits sample sys_clk_p, which runs while the RX clock is stopped.
  task automatic wait_link_up(input string label);
    bit up;
    up = 1'b0;
    for (int i = 0; i < LINK_TIMEOUT_NS / 5; i++) begin
      @(posedge sys_clk_p);
      if (eth_phy_rst_n && dut.core_rst_n && dut.phy_rst_n) begin
        up = 1'b1;
        break;
      end
    end
    check_int({label, ": resets released"}, int'(up), 1);

    // Nothing after this can work on a chip that stays in reset
    if (!up) begin
      $display("  commontrader_top_tb : %0d checks, %0d failures", checks, errors);
      $display("  RESULT: the chip did not leave reset");
      $finish;
    end
    repeat (10) @(posedge dut.core_clk);
  endtask

  // Stops the RX clock until the core is in reset, then brings the link back. tap_kill presses
  // and releases the kill key while the link is down.
  task automatic drop_link(input bit tap_kill = 1'b0);
    bit down;
    down = 1'b0;
    @(negedge rgmii_rx_clk);
    rx_clock_on = 1'b0;
    for (int i = 0; i < LINK_TIMEOUT_NS / 5; i++) begin
      @(posedge sys_clk_p);
      if (!dut.core_rst_n) begin
        down = 1'b1;
        break;
      end
    end
    check_int("link drop: core reset asserted", int'(down), 1);
    #2_000;
    if (tap_kill) begin
      hw_kill_switch_n = 1'b0;
      #(2 * KILL_DEBOUNCE_NS);
      hw_kill_switch_n = 1'b1;
      #(2 * KILL_DEBOUNCE_NS);
      check_int("T16b LED2 lit while the link is down", int'(led_kill_n), 0);
    end
    rx_clock_on = 1'b1;
    wait_link_up("link drop");
  endtask

  // Holds the reset key over its debounce and waits for the chip to come back up
  task automatic press_reset();
    @(negedge dut.core_clk);
    sys_rst_n = 1'b0;
    #(RESET_HOLD_NS);
    check_int("reset key: PHY reset pin low", int'(eth_phy_rst_n), 0);
    sys_rst_n = 1'b1;
    wait_link_up("reset key");
  endtask

  // One packet with two bids on asset 4, sent to an empty book. The first primes the average with
  // no ask and the second moves the mid by 300, over THRESHOLD, so the engine sells at it.
  localparam logic [31:0] MOVE_FIRST_BID = 32'd5000;
  localparam logic [31:0] MOVE_STEP      = 32'd600;
  logic [63:0] move_ref = 64'd1000;  // next unused order reference

  task automatic move_market();
    build_encap(16'd2);
    itch_add(16'd4, move_ref,         "B", 32'd100, "TSLA    ", MOVE_FIRST_BID);
    itch_add(16'd4, move_ref + 64'd1, "B", 32'd100, "TSLA    ", MOVE_FIRST_BID + MOVE_STEP);
    move_ref = move_ref + 64'd2;
    finalize_packet();
    send_frame();
  endtask

  // Book and order table entries and top of book values that are not 0, an unknown value counts
  localparam int NUM_SIDES = 2;  // bid, ask

  function automatic int used_state();
    int count;
    count = 0;
    for (int unsigned asset = 0; asset < NUM_ASSETS; asset++) begin
      for (int unsigned side = 0; side < NUM_SIDES; side++) begin
        for (int unsigned level = 0; level < NUM_LEVELS; level++) begin
          if (dut.u_order_book.book[asset][side][level] !== '0) begin
            count++;
          end
        end
      end
      if (dut.tob_bid_qty[asset] !== '0) begin
        count++;
      end
      if (dut.tob_ask_qty[asset] !== '0) begin
        count++;
      end
      if (dut.tob_bid_price[asset] !== '0) begin
        count++;
      end
      if (dut.tob_ask_price[asset] !== '0) begin
        count++;
      end
    end
    for (int unsigned entry = 0; entry < NUM_LIVE_ORDERS; entry++) begin
      if (dut.u_parser.ref_table[entry] !== '0) begin
        count++;
      end
    end
    return count;
  endfunction

  // Test sequence
  bit          got;             // the last wait_tx_frame saw a frame
  int          frames_before;
  int          corrupt_before;
  int          rxbad_before;
  int          bad_before;
  int          good_before;
  int          order_before;
  longint      cash_before;
  int          handshake_before;
  logic [15:0] latency;         // FS-12 trailer of the captured frame

  initial begin
    $display("\n==============================================================");
    $display(" CommonTrader full-chip integration testbench");
    $display("==============================================================");

    sys_rst_n        = 1'b0;
    rgmii_rxd        = 4'h0;
    rgmii_rx_ctl     = 1'b0;
    hw_kill_switch_n = 1'b1;  // active low, so the kill is not asserted

    #10_000;                  // the reset key is held 10 us, over the 5 us SIM_FAST_TIMERS debounce
    sys_rst_n = 1'b1;

    // phy_rst_n for the RX and TX MACs is released after core_rst_n, so this waits for both
    wait_link_up("T1 power-up");

    // T1. After reset no frame is sent and the telemetry is clear
    $display("\n[T1] Reset and idle");
    check_int("T1 no TX frames while idle",   tx_frame_count,         0);
    check_int("T1 TX FIFO overflow clear",    int'(tx_fifo_overflow), 0);
    check_int("T1 order drop count zero",     int'(order_drop_count), 0);
    check_int("T1 timestamp has not wrapped", int'(ts_wrapped),       0);
    check_int("T1 core reset released",       int'(dut.core_rst_n),   1);
    check_int("T1 bad-frame count zero",      int'(dut.rx_bad_frame_count), 0);
    check_int("T1 bad-frame LED off",         int'(led_rx_bad),       0);

    // T2. Two ITCH Adds produce one OUCH order
    // Add 1 primes the EMA at 2500, as the ask is still 0. Add 2 moves the mid to 5050, more than
    // THRESHOLD above it, so the engine sells LOT_SIZE at the bid 5000, under MAX_ORDER_VAL.
    $display("\n[T2] End-to-end: two ITCH Adds produce one OUCH order");
    build_encap(16'd2);
    itch_add(16'd0, 64'd1, "B", 32'd500, "AAPL    ", 32'd5000);
    itch_add(16'd0, 64'd2, "S", 32'd500, "AAPL    ", 32'd5100);
    finalize_packet();

    send_frame();
    wait_tx_frame(2000, got);
    check_int("T2 order frame emitted", int'(got), 1);
    check_int("T2 exactly one frame",   tx_frame_count, 1);

    // T3 and T4. Every field of the order frame is correct, and so is its FCS
    $display("\n[T3/T4] Egress frame decode and FCS");
    check_order_frame("T3", 8'h53 /* 'S' */, 32'd100, "AAPL    ",
                      32'd5000, 32'd1 /* first UserRefNum */);

    // T5. The FS-12 latency trailer is above 0 and far below its wrap
    // It spans parser stamp to TX Generator accept, so the book, alpha and risk stages add to it.
    $display("\n[T5] FS-12 latency telemetry");
    latency = {captured_frame[TELEM_OFF], captured_frame[TELEM_OFF+1]};
    $display("  measured latency = %0d ticks (%0.1f ns @ %0.3f ns/tick)",
             latency, real'(latency) * CORE_PERIOD_NS, CORE_PERIOD_NS);
    check_int("T5 latency non-zero",         int'(latency > 16'd0),    1);
    check_int("T5 latency below 1000 ticks", int'(latency < 16'd1000), 1);
    check_int("T5 timestamp did not wrap",   int'(ts_wrapped),         0);

    // T6. No FIFO stalled or overflowed, no order was dropped and no good frame counted as bad
    $display("\n[T6] Flow control");
    check_int("T6 RX CDC FIFO never back-pressured", rx_fifo_stall_count,     0);
    check_int("T6 Order Book never stalled parser",  book_stall_count,        0);
    check_int("T6 TX CDC FIFO never overflowed",     int'(tx_fifo_overflow),  0);
    check_int("T6 no orders dropped",                int'(order_drop_count),  0);
    check_int("T6 good frames left bad-frame count at 0", int'(dut.rx_bad_frame_count), 0);
    check_int("T6 good frames left bad-frame LED off",    int'(led_rx_bad),             0);

    // T7. An ITCH Stock Locate of NUM_ASSETS or more is discarded
    // Locate 6 is past the last asset, so the Order Book drops both updates.
    $display("\n[T7] ITCH Stock Locate >= NUM_ASSETS is discarded");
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

    // Locate 256 has the low byte of asset 0, so it must not reach that book
    begin
      logic [PRICE_W-1:0] bid_before;
      bid_before    = dut.tob_bid_price[0];
      frames_before = tx_frame_count;
      build_encap(16'd2);
      itch_add(16'd256, 64'd12, "B", 32'd500, "ZZZZ    ", 32'd9000);
      itch_add(16'd256, 64'd13, "S", 32'd500, "ZZZZ    ", 32'd9100);
      finalize_packet();

      send_frame();
      repeat (600) @(posedge rgmii_rx_clk);
      check_int("T7 locate 256 does not reach asset 0: no order",
                tx_frame_count - frames_before, 0);
      check_int("T7 locate 256 does not reach asset 0: bid unchanged",
                int'(dut.tob_bid_price[0]), int'(bid_before));
    end

    // T8. A second packet makes a correct order with the next UserRefNum
    // Add 1 primes the asset 1 EMA at 4000. Add 2 moves the mid to 8100, so the engine sells
    // LOT_SIZE at the bid 8000, under MAX_ORDER_VAL.
    $display("\n[T8] Sustained operation and UserRefNum allocation");
    frames_before = tx_frame_count;
    build_encap(16'd2);
    itch_add(16'd1, 64'd20, "B", 32'd400, "MSFT    ", 32'd8000);
    itch_add(16'd1, 64'd21, "S", 32'd400, "MSFT    ", 32'd8200);
    finalize_packet();

    send_frame();
    wait_tx_frame(2000, got);
    check_int("T8 second order frame emitted", int'(got), 1);
    check_order_frame("T8", 8'h53 /* 'S' */, 32'd100, "MSFT    ",
                      32'd8000, 32'd2 /* UserRefNum increments */);

    // T8b. Two orders in one packet while the TX FIFO reports almost full
    // The orders wait, then leave one after the other. The second waits at the portfolio too,
    // and is booked once. Asset 3 has a mid move of 800, above the default THRESHOLD 100 and
    // below 1000, so it also pins ENGINE_THRESHOLD. Each order sells LOT_SIZE.
    $display("\n[T8b] Almost full holds the orders, each is booked once");
    frames_before = tx_frame_count;
    cash_before   = dut.portfolio.available_cash;
    force dut.tx_fifo_almost_full = 1'b1;
    build_encap(16'd3);
    itch_add(16'd3, 64'd22, "B", 32'd200, "GOOG    ", 32'd1000);
    itch_add(16'd3, 64'd23, "S", 32'd200, "GOOG    ", 32'd1600);
    itch_add(16'd1, 64'd24, "B", 32'd400, "MSFT    ", 32'd9000);
    finalize_packet();

    send_frame();
    repeat (800) @(posedge rgmii_rx_clk);
    check_int("T8b no frame while the TX FIFO is almost full", tx_frame_count - frames_before, 0);
    release dut.tx_fifo_almost_full;
    wait_tx_frame(2000, got);
    check_int("T8b first order frame emitted", int'(got), 1);
    wait_tx_frame(2000, got);
    check_int("T8b second order frame emitted", int'(got), 1);
    repeat (800) @(posedge rgmii_rx_clk);
    check_int("T8b exactly two frames", tx_frame_count - frames_before, 2);
    check_int("T8b each order booked once in the portfolio",
              int'(dut.portfolio.available_cash - cash_before), 100 * 1000 + 100 * 9000);

    // T9. Ingress FCS error, frame_bad, and the Risk Gateway drops the order
    // The order waits in the gateway while the frame is open, so frame_bad can drop and count it.
    $display("\n[T9] Ingress FCS error -> frame_bad -> order dropped by the Risk Gateway");
    frames_before  = tx_frame_count;
    corrupt_before = int'(dut.u_risk.corrupt_drop_count);
    rxbad_before   = int'(dut.rx_bad_frame_count);
    bad_before     = frame_bad_count;
    good_before    = frame_good_count;
    order_before   = order_count;
    build_encap(16'd2);
    itch_add(16'd2, 64'd30, "B", 32'd300, "AMZN    ", 32'd6000);
    itch_add(16'd2, 64'd31, "S", 32'd300, "AMZN    ", 32'd6300);
    finalize_packet();

    send_frame(1'b1);  // corrupt FCS
    wait_tx_frame(2000, got);

    check_int("T9 frame_bad pulsed once", frame_bad_count - bad_before, 1);
    check_int("T9 no frame_good", frame_good_count - good_before, 0);
    check_int("T9 alpha engine produced an order", (order_count > order_before) ? 1 : 0, 1);
    check_int("T9 order from the corrupt frame dropped (no OUCH frame)",
              int'(got), 0);
    check_int("T9 no TX frame counted", tx_frame_count - frames_before, 0);
    check_int("T9 corrupt_drop_count incremented by one",
              int'(dut.u_risk.corrupt_drop_count) - corrupt_before, 1);
    check_int("T9 bad-frame count up by one",
              int'(dut.rx_bad_frame_count) - rxbad_before, 1);
    check_int("T9 bad-frame LED lit", int'(led_rx_bad), 1);

    // T9b. Bad UDP checksum, frame_bad, and the Risk Gateway drops the order
    // Same shape as T9 on the unused asset 4, with a good FCS and one bit of the UDP checksum
    // flipped. Only the parser's checksum check fires.
    $display("\n[T9b] Bad UDP checksum -> frame_bad -> order dropped by the Risk Gateway");
    frames_before  = tx_frame_count;
    corrupt_before = int'(dut.u_risk.corrupt_drop_count);
    rxbad_before   = int'(dut.rx_bad_frame_count);
    bad_before     = frame_bad_count;
    good_before    = frame_good_count;
    order_before   = order_count;
    build_encap(16'd2);
    itch_add(16'd4, 64'd35, "B", 32'd300, "NVDA    ", 32'd4000);
    itch_add(16'd4, 64'd36, "S", 32'd300, "NVDA    ", 32'd4300);
    finalize_packet();
    pkt[27] = pkt[27] ^ 8'h01;  // corrupt the UDP checksum

    send_frame();  // good FCS
    wait_tx_frame(2000, got);

    check_int("T9b frame_bad pulsed once", frame_bad_count - bad_before, 1);
    check_int("T9b no frame_good", frame_good_count - good_before, 0);
    check_int("T9b alpha engine produced an order", (order_count > order_before) ? 1 : 0, 1);
    check_int("T9b order from the bad-checksum frame dropped (no OUCH frame)",
              int'(got), 0);
    check_int("T9b no TX frame counted", tx_frame_count - frames_before, 0);
    check_int("T9b corrupt_drop_count incremented by one",
              int'(dut.u_risk.corrupt_drop_count) - corrupt_before, 1);
    check_int("T9b bad UDP checksum not counted as bad frame",
              int'(dut.rx_bad_frame_count) - rxbad_before, 0);

    // T9c. A bad frame drops the order its first message made, so no OUCH frame leaves
    // First a good frame whose update the book discards (locate 6, as in T7), so the last
    // verdict before T9c is good and only the hold can drop the order.
    $display("\n[T9c] Two messages, FIRST makes an order, bad FCS -> no OUCH frame");
    build_encap(16'd1);
    itch_add(16'd6, 64'd49, "B", 32'd100, "ZZZZ    ", 32'd9000);
    finalize_packet();
    good_before = frame_good_count;
    send_frame();
    repeat (300) @(posedge dut.core_clk);
    check_int("T9c clearing frame_good pulsed once", frame_good_count - good_before, 1);

    // Asset 2 has bid 6000 and ask 6300 from T9. Message 1 adds a better ask, so the engine
    // sells at once. Message 2 adds a bid below the best bid, so it makes no second order.
    frames_before    = tx_frame_count;
    corrupt_before   = int'(dut.u_risk.corrupt_drop_count);
    bad_before       = frame_bad_count;
    good_before      = frame_good_count;
    order_before     = order_count;
    handshake_before = handshake_count;
    build_encap(16'd2);
    itch_add(16'd2, 64'd50, "S", 32'd300, "AMZN    ", 32'd5000);
    itch_add(16'd2, 64'd51, "B", 32'd300, "AMZN    ", 32'd5500);
    finalize_packet();

    send_frame(1'b1);  // corrupt FCS
    wait_tx_frame(2000, got);
    repeat (50) @(posedge dut.core_clk);

    check_int("T9c alpha engine produced exactly one order", order_count - order_before, 1);
    check_int("T9c order came before the frame verdict", (order_cycle < bad_cycle) ? 1 : 0, 1);
    check_int("T9c frame_bad pulsed once", frame_bad_count - bad_before, 1);
    check_int("T9c no frame_good", frame_good_count - good_before, 0);
    check_int("T9c no OUCH frame left", int'(got), 0);
    check_int("T9c no TX frame counted", tx_frame_count - frames_before, 0);
    check_int("T9c TX Generator took no order", handshake_count - handshake_before, 0);
    check_int("T9c corrupt_drop_count incremented by one",
              int'(dut.u_risk.corrupt_drop_count) - corrupt_before, 1);

    // T9d. The same two-message frame with a good FCS, the order leaves after frame_good
    // Asset 4 has bid 4000 and ask 4300 from T9b. Message 1 adds an ask at 3000, so the engine
    // sells at the bid. Message 2 adds a bid below the best bid.
    $display("\n[T9d] Same two-message frame, good FCS -> order leaves after frame_good");
    frames_before    = tx_frame_count;
    corrupt_before   = int'(dut.u_risk.corrupt_drop_count);
    rxbad_before     = int'(dut.rx_bad_frame_count);
    bad_before       = frame_bad_count;
    good_before      = frame_good_count;
    order_before     = order_count;
    handshake_before = handshake_count;
    build_encap(16'd2);
    itch_add(16'd4, 64'd60, "S", 32'd300, "TSLA    ", 32'd3000);
    itch_add(16'd4, 64'd61, "B", 32'd300, "TSLA    ", 32'd3500);
    finalize_packet();

    send_frame();  // good FCS
    wait_tx_frame(2000, got);

    check_int("T9d alpha engine produced exactly one order", order_count - order_before, 1);
    check_int("T9d frame_good pulsed once", frame_good_count - good_before, 1);
    check_int("T9d no frame_bad", frame_bad_count - bad_before, 0);
    check_int("T9d order came before the frame verdict", (order_cycle < good_cycle) ? 1 : 0, 1);
    check_int("T9d TX Generator took the order after frame_good",
              (handshake_count - handshake_before == 1 && handshake_cycle > good_cycle) ? 1 : 0,
              1);
    check_int("T9d OUCH frame left", int'(got), 1);
    check_int("T9d one TX frame counted", tx_frame_count - frames_before, 1);
    check_int("T9d corrupt_drop_count unchanged",
              int'(dut.u_risk.corrupt_drop_count) - corrupt_before, 0);
    check_int("T9d good frame after bad ones not counted",
              int'(dut.rx_bad_frame_count) - rxbad_before, 0);

    // T11. Latency probe, tIND and tLI to tFO per stage
    // It runs before T10 because the kill switch latches until reset.
    $display("\n[T11] Latency probe: tIND/tLI to tFO, per stage, 10 repetitions");
    run_latency_probe();

    // T12. The overflow, drop and heartbeat conditions never happen on their own in a short run.
    // Each is forced where it starts, and the check is on the LED pin.
    // Runs before T10 because the kill switch latches until reset, and the overflow flag does too.
    $display("\n[T12] TX overflow, order drop and heartbeat LEDs");
    check_int("T12 overflow LED off before", int'(led_overflow_n), 1);
    check_int("T12 drop LED off before",     int'(led_drop_n),     1);

    // A refused byte on a real frame sets the sticky flag, and the LED follows it
    frames_before  = tx_frame_count;
    overflow_probe = 1'b1;
    build_encap(16'd1);
    itch_add(16'd0, 64'd500, "B", 32'd500, "AAPL    ", 32'd9990);
    finalize_packet();
    send_frame();
    wait_tx_frame(2000, got);
    repeat (10) @(posedge dut.core_clk);
    check_int("T12 frame still left intact",  tx_frame_count - frames_before, 1);
    check_int("T12 overflow flag set",        int'(tx_fifo_overflow), 1);
    check_int("T12 overflow LED lit",         int'(led_overflow_n),   0);

    // One lost order lights the drop LED and counts once
    @(negedge dut.core_clk);
    force dut.queue_drop = 1'b1;
    @(negedge dut.core_clk);
    force dut.queue_drop = 1'b0;  // xsim holds a released net until its driver next changes, so force the idle value first
    release dut.queue_drop;
    repeat (4) @(posedge dut.core_clk);
    check_int("T12 drop count is 1",          int'(order_drop_count), 1);
    check_int("T12 drop LED lit",             int'(led_drop_n),       0);

    // The heartbeat toggles every half second, so the counter is forced to its last count.
    // The forced edge flips the LED.
    begin
      int led_before;
      led_before = int'(led_heartbeat_n);
      @(negedge dut.core_clk);
      force dut.heartbeat_count_q = 27'(dut.HEARTBEAT_HALF_CYCLES - 1);  // the counter is 27 bits
      @(posedge dut.core_clk);
      #1;
      check_int("T12 heartbeat LED flips at the half period", int'(led_heartbeat_n), 1 - led_before);
      release dut.heartbeat_count_q;
    end

    // T13. The 16-bit counters stop at 65535, and the timestamp wraps.
    // Nothing reaches 65535 events or 65536 cycles in a short run, so each is forced to its
    // last value first. A force held for one cycle leaves the register at that value.
    // Runs before T10 because the kill switch latches until reset.
    $display("\n[T13] Saturating counters, timestamp wrap and the bad-frame LED falling");

    // The drop counter is full, one more lost order must leave it at 65535
    @(negedge dut.core_clk);
    force dut.order_drop_count = 16'hFFFF;
    @(negedge dut.core_clk);
    release dut.order_drop_count;
    repeat (2) @(posedge dut.core_clk);
    check_int("T13 drop count forced to 65535", int'(order_drop_count), 65535);
    @(negedge dut.core_clk);
    force dut.queue_drop = 1'b1;
    @(negedge dut.core_clk);
    force dut.queue_drop = 1'b0;  // xsim holds a released net until its driver next changes, so force the idle value first
    release dut.queue_drop;
    repeat (4) @(posedge dut.core_clk);
    check_int("T13 drop count stays at 65535", int'(order_drop_count), 65535);

    // The bad-frame counter is full, one more corrupt frame must leave it at 65535
    @(negedge dut.core_clk);
    force dut.rx_bad_frame_count = 16'hFFFF;
    @(negedge dut.core_clk);
    release dut.rx_bad_frame_count;
    repeat (2) @(posedge dut.core_clk);
    check_int("T13 bad-frame count forced to 65535", int'(dut.rx_bad_frame_count), 65535);
    bad_before = frame_bad_count;
    build_encap(16'd1);
    itch_add(16'd2, 64'd70, "B", 32'd100, "AMZN    ", 32'd5500);
    finalize_packet();
    send_frame(1'b1);  // corrupt FCS
    repeat (1500) @(posedge rgmii_rx_clk);
    check_int("T13 corrupt frame was seen", frame_bad_count - bad_before, 1);
    check_int("T13 bad-frame count stays at 65535", int'(dut.rx_bad_frame_count), 65535);

    // The bad-frame LED flashes 100 ms, so its counter is forced to the last count to end the flash
    check_int("T13 bad-frame LED lit", int'(led_rx_bad), 1);
    @(negedge dut.core_clk);
    force dut.rx_bad_flash_count_q = 1;
    @(negedge dut.core_clk);
    release dut.rx_bad_flash_count_q;
    repeat (4) @(posedge dut.core_clk);
    check_int("T13 bad-frame LED off after the flash", int'(led_rx_bad), 0);

    // The timestamp is forced to just below 0x8000, then just below the wrap at 0xFFFF
    @(negedge dut.core_clk);
    force dut.u_timestamp.timestamp_now = 16'h7FF8;
    @(negedge dut.core_clk);
    release dut.u_timestamp.timestamp_now;
    repeat (20) @(posedge dut.core_clk);
    check_int("T13 timestamp passed 0x8000", int'(dut.timestamp_now >= 16'h8000 && dut.timestamp_now < 16'hC000), 1);
    check_int("T13 timestamp has not wrapped yet", int'(ts_wrapped), 0);
    @(negedge dut.core_clk);
    force dut.u_timestamp.timestamp_now = 16'hFFF8;
    @(negedge dut.core_clk);
    release dut.u_timestamp.timestamp_now;
    repeat (20) @(posedge dut.core_clk);
    check_int("T13 timestamp wrapped to a small value", int'(dut.timestamp_now < 16'h0100), 1);
    check_int("T13 wrapped flag set", int'(ts_wrapped), 1);

    // T10. The kill switch (FS-10) acts only after its debounce, lights its LED and blocks orders
    // kill_switch_violation latches until reset, so this test runs last.
    $display("\n[T10] Hardware kill switch (FS-10)");
    hw_kill_switch_n = 1'b0;  // active low, so this presses the key and asserts the kill

    // Check at 0.9x and 2x the kill debounce time
    #(KILL_DEBOUNCE_NS * 9 / 10);
    check_int("T10 kill not active before the debounce time", int'(led_kill_n), 1);
    #(KILL_DEBOUNCE_NS * 11 / 10);

    // The kill switch LED is active low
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

    // T14. A reset key press in the middle of a run. The PHY reset pin and the core reset fall,
    // every counter, flag, latch and memory clears, and the chip then works again.
    // The reset key is the only way to make eth_phy_rst_n and sys_rst_n fall after power-up.
    $display("\n[T14] Reset key pressed mid-run");
    hw_kill_switch_n = 1'b1;  // release the kill key first, or the hold stays set
    check_int("T14 book and table not empty before the reset", (used_state() > 0) ? 1 : 0, 1);
    @(negedge dut.core_clk);
    sys_rst_n = 1'b0;
    #(RESET_HOLD_NS);
    check_int("T14 PHY reset pin low",  int'(eth_phy_rst_n),     0);
    check_int("T14 core reset asserted", int'(dut.core_rst_n),    0);
    sys_rst_n = 1'b1;
    wait_link_up("T14 reset key");
    check_int("T14 drop count cleared",       int'(order_drop_count),         0);
    check_int("T14 bad-frame count cleared",  int'(dut.rx_bad_frame_count),   0);
    check_int("T14 timestamp wrapped flag cleared", int'(ts_wrapped),         0);
    check_int("T14 overflow flag cleared",    int'(tx_fifo_overflow),         0);
    check_int("T14 overflow LED off",         int'(led_overflow_n),           1);
    check_int("T14 bad-frame LED off",        int'(led_rx_bad),               0);
    check_int("T14 book and table cleared",   used_state(),                   0);

    // The chip behaves as after power-up, so the two Adds of T2 give the same order
    good_before   = frame_good_count;
    bad_before    = frame_bad_count;
    frames_before = tx_frame_count;
    build_encap(16'd2);
    itch_add(16'd0, 64'd1, "B", 32'd500, "AAPL    ", 32'd5000);
    itch_add(16'd0, 64'd2, "S", 32'd500, "AAPL    ", 32'd5100);
    finalize_packet();
    send_frame();
    wait_tx_frame(2000, got);
    repeat (1500) @(posedge rgmii_rx_clk);
    check_int("T14 good frame after the reset: frame_good", frame_good_count - good_before, 1);
    check_int("T14 good frame after the reset: no frame_bad", frame_bad_count - bad_before, 0);
    check_int("T14 one order frame after the reset", tx_frame_count - frames_before, 1);
    check_order_frame("T14", 8'h53 /* 'S' */, 32'd100, "AAPL    ",
                      32'd5000, 32'd1 /* first UserRefNum */);

    // T15. A link drop after the chip was in use keeps trading off until the reset key.
    // The same two bids give an order every time only because each reset and link drop empties
    // the book.
    $display("\n[T15] Trading stays off after a link drop");

    // T15a. A drop before any packet does not stop trading
    press_reset();
    drop_link();
    check_int("T15a LED2 off after a drop before any packet", int'(led_kill_n), 1);
    move_market();
    wait_tx_frame(2000, got);
    check_int("T15a order frame left", int'(got), 1);

    // T15b. The chip is now in use, so the next drop stops trading
    drop_link();
    check_int("T15b link drop clears the book and table", used_state(), 0);
    check_int("T15b LED2 lit after a drop in use", int'(led_kill_n), 0);
    frames_before = tx_frame_count;
    order_before  = order_count;
    move_market();
    repeat (1500) @(posedge rgmii_rx_clk);
    check_int("T15b alpha engine produced an order", (order_count > order_before) ? 1 : 0, 1);
    check_int("T15b no order frame left", tx_frame_count - frames_before, 0);

    // T15c. The reset key lets trading start again
    press_reset();
    check_int("T15c LED2 off after the reset key", int'(led_kill_n), 1);
    move_market();
    wait_tx_frame(2000, got);
    check_int("T15c order frame left", int'(got), 1);
    check_int("T15c first UserRefNum", int'(captured32(OUCH_OFF+1)), 1);

    // T15d. The kill key sets the hold as well, and it survives a drop.
    press_reset();
    hw_kill_switch_n = 1'b0;
    #(2 * KILL_DEBOUNCE_NS);
    hw_kill_switch_n = 1'b1;
    #(2 * KILL_DEBOUNCE_NS);
    check_int("T15d LED2 lit after the kill key is released", int'(led_kill_n), 0);
    drop_link();
    check_int("T15d LED2 lit after a drop", int'(led_kill_n), 0);
    frames_before = tx_frame_count;
    order_before  = order_count;
    move_market();
    repeat (1500) @(posedge rgmii_rx_clk);
    check_int("T15d alpha engine produced an order", (order_count > order_before) ? 1 : 0, 1);
    check_int("T15d no order frame left", tx_frame_count - frames_before, 0);

    // T16. The kill key is held through a reset. Packets can arrive as soon as the resets are
    // released, so the kill must act by then.
    $display("\n[T16] Kill key held through a reset");
    hw_kill_switch_n = 1'b0;
    press_reset();
    check_int("T16 LED2 lit as soon as packets can arrive", int'(led_kill_n), 0);
    frames_before = tx_frame_count;
    order_before  = order_count;
    move_market();
    repeat (1500) @(posedge rgmii_rx_clk);
    check_int("T16 alpha engine produced an order", (order_count > order_before) ? 1 : 0, 1);
    check_int("T16 no order frame left", tx_frame_count - frames_before, 0);

    // Releasing the key does not restart trading, only the reset key does
    hw_kill_switch_n = 1'b1;
    #(2 * KILL_DEBOUNCE_NS);
    check_int("T16 LED2 still lit after the key is released", int'(led_kill_n), 0);
    frames_before = tx_frame_count;
    order_before  = order_count;
    move_market();
    repeat (1500) @(posedge rgmii_rx_clk);
    check_int("T16 alpha engine produced an order after the release",
              (order_count > order_before) ? 1 : 0, 1);
    check_int("T16 no order frame left after the release", tx_frame_count - frames_before, 0);

    // T16b. The kill key is tapped while the link is down. It must still stop trading.
    press_reset();
    check_int("T16b LED2 off after the reset key", int'(led_kill_n), 1);
    drop_link(1'b1);
    check_int("T16b LED2 lit once the link is back", int'(led_kill_n), 0);
    frames_before = tx_frame_count;
    order_before  = order_count;
    move_market();
    repeat (1500) @(posedge rgmii_rx_clk);
    check_int("T16b alpha engine produced an order", (order_count > order_before) ? 1 : 0, 1);
    check_int("T16b no order frame left", tx_frame_count - frames_before, 0);

    // A reset with the key released trades again
    press_reset();
    frames_before = tx_frame_count;
    move_market();
    wait_tx_frame(2000, got);
    repeat (1500) @(posedge rgmii_rx_clk);
    check_int("T16 one order frame after a reset with the key released",
              tx_frame_count - frames_before, 1);
    check_int("T16 first UserRefNum", int'(captured32(OUCH_OFF+1)), 1);

    $display("\n==============================================================");
    $display("  commontrader_top_tb : %0d checks, %0d failures", checks, errors);
    if (errors == 0) begin
      $display("  RESULT: ALL TESTS PASSED");
    end else begin
      $display("  RESULT: %0d FAILURE(S)", errors);
    end
    $display("==============================================================\n");
    $finish;
  end

  // Global watchdog
  initial begin
    #200_000_000;
    $display("  [FAIL] watchdog timeout -- the chip stopped making progress");
    $display("  commontrader_top_tb : %0d checks, %0d failures", checks, errors + 1);
    $display("  RESULT: TIMEOUT");
    $finish;
  end

endmodule
