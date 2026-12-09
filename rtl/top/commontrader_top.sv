//==============================================================================
// CommonTrader Top Level
//
// Wires the hardware acceleration engine together:
//
//   PHY -> RX MAC -> [RX CDC FIFO] -> Parser -> Order Book -> Alpha Engine
//                                                                   |
//                    PHY <- TX MAC <- [TX CDC FIFO] <- TX Gen <- Risk Gateway
//
// CLOCK DOMAINS
//   rgmii_rx_clk  125 MHz   RX MAC, TX MAC, both FIFO PHY-side ports
//   core_clk      225 MHz   parser, book, alpha, risk, TX gen
//
// The two CDC FIFOs are the ONLY legal crossings for stream data. The RX MAC's
// bad-frame flag (tuser) travels through the RX FIFO with its byte. The one
// single-bit control signal that also crosses (hw_kill_switch) goes through the
// explicit 2-flop synchroniser below -- never straight into logic.
//
// Bad frames: the parser reports frame_open / frame_good / frame_bad. The Risk
// Gateway holds orders in a small queue until the frame's verdict is known, so
// no order from a bad frame leaves. The gateway also waits for the TX Generator (tready).
//
// This module owns the SINGLE timestamp_counter instance shared by the parser
// and the TX Generator. Both must read the SAME counter, or the latency
// subtraction has no common time origin and FS-12 is meaningless.
//==============================================================================

module commontrader_top
  import ct_pkg::*;
#(
  parameter int ENGINE_THRESHOLD  = 100,
  parameter int ENGINE_SKEW_SHIFT = 0,
  parameter int ENGINE_RATE_LIMIT = 25_000,
  parameter int RISK_RATE_TOKENS  = 16,
  parameter int RISK_RATE_PERIOD  = CORE_CLK_HZ / 1000,   // 1 ms token refill
  parameter logic [63:0] TOP_INITIAL_CASH = INITIAL_CASH,
  // Destination MAC of every outbound OUCH frame. The board has no ARP, so this
  // must be the MAC of the host NIC the board is cabled to. The default is the
  // USB Ethernet dongle used for bring-up (8C:51:09:20:8A:75); override it for
  // any other host. Broadcast (FF:FF:FF:FF:FF:FF) is useful for a board test
  // but is not a default: every host on the segment would receive the orders.
  parameter logic [47:0] DST_MAC  = 48'h8C_51_09_20_8A_75,
  // IDELAYE2 tap count on the five RGMII RX inputs (78 ps per tap with the
  // 200 MHz IDELAYCTRL reference). Sets where the IDDR samples inside the RX
  // data eye; chosen from STA (see rx_mac_core and the TODO item "RGMII timing
  // margin"). Hardware only, no effect in sim.
  parameter int          RX_IDELAY_TAPS = 11,
  // SIMULATION ONLY. 1 = microsecond-scale reset and kill-switch timers
  // (debounce 5 us, PHY reset 10 us, RX clock stable 1 us, lock timeout 1 us,
  // kill debounce 5 us) so system benches reach traffic quickly. Ignored when
  // SYNTHESIS is defined: a bitstream always gets the real millisecond timers.
  parameter bit          SIM_FAST_TIMERS = 1'b0
)
(
  // --- Board clocks / reset -------------------------------------------------
  // 200 MHz differential system clock from the board
  input  logic       sys_clk_p,
  input  logic       sys_clk_n,
  input  logic       sys_rst_n,

  // --- RGMII to/from the onboard PHY ----------------------------------------
  input  logic       rgmii_rx_clk,
  input  logic [3:0] rgmii_rxd,
  input  logic       rgmii_rx_ctl,
  output logic       rgmii_tx_clk,
  output logic [3:0] rgmii_txd,
  output logic       rgmii_tx_ctl,

  // --- Physical kill switch (FS-10) -----------------------------------------
  // ACTIVE-LOW at the pin: the AX7A200B user keys idle HIGH (pull-up) and pull
  // LOW when pressed, so pressing the key asserts the kill. Inverted to the
  // internal active-high convention below. (_n suffix = active-low, matching
  // sys_rst_n / core_rst_n / phy_rst_n.)  [FIX: board-polarity mismatch]
  input  logic       hw_kill_switch_n,

  // --- Ethernet PHY hardware reset (active-low, to JL2121 on the board) ------
  // The PHY holds its RGMII RX clock in reset until this is released. That RX
  // clock drives the MACs and the MMCM that derives core_clk; the 200 MHz
  // board clock only runs reset sequencing and the link-flap watchdog. See
  // clk_rst_gen.
  output logic       eth_phy_rst_n,

  // --- Status LEDs ----------------------------------------------------------
  output logic       led_heartbeat_n,
  output logic       led_kill_n,
  output logic       led_drop_n,
  output logic       led_overflow_n,
  // Core board user LED, ACTIVE HIGH: flashes when a received frame had a bad
  // FCS or a PHY receive error (shows whether the RGMII RX pins capture cleanly).
  output logic       led_rx_bad

);

  // --- Telemetry / status (ILA or status register; not board pins) ----------
  logic [15:0] order_drop_count;   // orders lost to a full gateway queue
  logic [15:0] rx_bad_frame_count; // frames received with a bad FCS or PHY error
  logic        tx_fifo_overflow;   // sticky: TX CDC FIFO overran
  logic        ts_wrapped;         // sticky: timestamp counter rolled over


  //--------------------------------------------------------------------------
  // Clocking and reset
  //--------------------------------------------------------------------------
  logic rgmii_rx_clk_io;
  logic rgmii_rx_clk_bufg;

`ifdef SYNTHESIS
  logic rgmii_rx_clk_ibuf;
  IBUF u_ibuf_rx_clk (.I(rgmii_rx_clk), .O(rgmii_rx_clk_ibuf));
  BUFIO u_bufio_rx_clk (.I(rgmii_rx_clk_ibuf), .O(rgmii_rx_clk_io));
  BUFG u_bufg_rx_clk (.I(rgmii_rx_clk_ibuf), .O(rgmii_rx_clk_bufg));
`else
  assign rgmii_rx_clk_io   = rgmii_rx_clk;
  assign rgmii_rx_clk_bufg = rgmii_rx_clk;
`endif

  logic core_clk;
  logic core_rst_n;
  logic phy_rst_n;

  logic board_clk;

`ifdef SYNTHESIS
  logic board_clk_ibuf;
  IBUFGDS u_ibufg_sys_clk (
    .I  (sys_clk_p),
    .IB (sys_clk_n),
    .O  (board_clk_ibuf)
  );
  // Explicit global buffer: board_clk is also the IDELAYCTRL reference clock,
  // which must come from a BUFG (Vivado used to insert this one by itself).
  BUFG u_bufg_board (.I(board_clk_ibuf), .O(board_clk));

  //--------------------------------------------------------------------------
  // IDELAYCTRL for the RGMII RX input delays (rx_mac_core). It calibrates the
  // IDELAYE2 taps against the 200 MHz board clock. RST must be pulsed once the
  // reference is running (>= 52 ns, DS181): a power-on counter holds it for 63
  // board_clk cycles (315 ns) after configuration. RDY is not needed in FIXED
  // mode: the first RX frame arrives milliseconds later (PHY reset alone is
  // 10 ms), long after calibration.
  //--------------------------------------------------------------------------
  logic [5:0] idelayctrl_rst_cnt = '0;
  logic       idelayctrl_rst     = 1'b1;
  always_ff @(posedge board_clk) begin
    if (idelayctrl_rst_cnt != '1) idelayctrl_rst_cnt <= idelayctrl_rst_cnt + 1'b1;
    idelayctrl_rst <= (idelayctrl_rst_cnt != '1);
  end
  IDELAYCTRL u_idelayctrl (
    .REFCLK (board_clk),
    .RST    (idelayctrl_rst),
    .RDY    ()
  );
`else
  assign board_clk = sys_clk_p;
`endif

  // SIM_FAST_TIMERS can never reach a bitstream.
`ifdef SYNTHESIS
  localparam bit FAST_TIMERS = 1'b0;
`else
  localparam bit FAST_TIMERS = SIM_FAST_TIMERS;
`endif
  localparam int BOARD_HZ = 200_000_000;   // board_clk

  clk_rst_gen #(
    .BOARD_CLK_HZ        (BOARD_HZ),
    .DEBOUNCE_CYCLES     (FAST_TIMERS ? BOARD_HZ / 200_000   : BOARD_HZ / 200),   // 5 us : 5 ms
    .PHY_RST_CYCLES      (FAST_TIMERS ? BOARD_HZ / 100_000   : BOARD_HZ / 100),   // 10 us : 10 ms
    .CLK_STABLE_CYCLES   (FAST_TIMERS ? BOARD_HZ / 1_000_000 : BOARD_HZ / 1000),  // 1 us : 1 ms
    .LOCK_TIMEOUT_CYCLES (FAST_TIMERS ? BOARD_HZ / 1_000_000 : BOARD_HZ / 1000)   // 1 us : 1 ms
  ) u_clk_rst (
    .board_clk    (board_clk),
    .sys_rst_n    (sys_rst_n),
    .rgmii_rx_clk (rgmii_rx_clk_bufg),
    .core_clk     (core_clk),
    .core_rst_n   (core_rst_n),
    .phy_rst_n    (phy_rst_n),
    .eth_phy_rst_n(eth_phy_rst_n)
  );

  //--------------------------------------------------------------------------
  // Shared free-running timestamp counter (FS-12)
  //--------------------------------------------------------------------------
  logic [TIMESTAMP_W-1:0] timestamp_now;

  timestamp_counter #(
    .WIDTH (TIMESTAMP_W)
  ) u_timestamp (
    .clk           (core_clk),
    .rst_n         (core_rst_n),
    .timestamp_now (timestamp_now),
    .wrapped       (ts_wrapped)
  );

  //--------------------------------------------------------------------------
  // Control-signal clock domain crossings
  //
  // hw_kill_switch_n is a physical input with no clock at all and MUST be
  // synchronised before it reaches logic. It is ACTIVE-LOW at the pin (the board
  // key idles high), so it is inverted here into the internal ACTIVE-HIGH kill
  // convention the Risk Gateway expects. [FIX: previously fed straight through,
  // which left the kill permanently asserted with the board's idle-high key.]
  //--------------------------------------------------------------------------
  logic kill_meta,     kill_sync;
  logic kill_debounced;
  // The kill key must hold a new level for 5 ms (5 us with FAST_TIMERS)
  // before it takes effect.
  localparam int KILL_DEBOUNCE_CYCLES = FAST_TIMERS ? CORE_CLK_HZ / 200_000   // 5 us
                                                   : CORE_CLK_HZ / 200;      // 5 ms
  localparam int KILL_DEB_W           = $clog2(KILL_DEBOUNCE_CYCLES + 1);
  logic [KILL_DEB_W-1:0] kill_debounce_cnt;

  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      kill_meta     <= 1'b0;
      kill_sync     <= 1'b0;
      kill_debounced <= 1'b0;
      kill_debounce_cnt <= '0;
    end else begin
      kill_meta     <= ~hw_kill_switch_n;   // active-low pin -> active-high kill
      kill_sync     <= kill_meta;

      if (kill_sync != kill_debounced) begin
        kill_debounce_cnt <= kill_debounce_cnt + 1'b1;
        if (kill_debounce_cnt == KILL_DEB_W'(KILL_DEBOUNCE_CYCLES)) begin
          kill_debounced <= kill_sync;
          kill_debounce_cnt <= '0;
        end
      end else begin
        kill_debounce_cnt <= '0;
      end
    end
  end

  //--------------------------------------------------------------------------
  // RX MAC (125 MHz PHY domain)
  //--------------------------------------------------------------------------
  logic [7:0] mac_tdata;
  logic       mac_tvalid, mac_tlast;
  logic       mac_tuser;      // 1 on the tlast beat of a bad frame

  rx_mac_core #(
    .RX_IDELAY_TAPS (RX_IDELAY_TAPS)
  ) u_rx_mac (
    .rgmii_rx_clk_io(rgmii_rx_clk_io),
    .rgmii_rx_clk  (rgmii_rx_clk_bufg),
    .rgmii_rst_n   (phy_rst_n),
    .rgmii_rxd     (rgmii_rxd),
    .rgmii_rx_ctl  (rgmii_rx_ctl),
    .m_axis_tdata  (mac_tdata),
    .m_axis_tvalid (mac_tvalid),
    .m_axis_tlast  (mac_tlast),
    .m_axis_tuser  (mac_tuser)
  );

  //--------------------------------------------------------------------------
  // RX CDC FIFO: 125 MHz -> 225 MHz
  //
  // The read side drains at twice the write rate, so this only has to absorb
  // reset/startup skew, not a sustained rate mismatch. 32 entries is ample.
  // The RX MAC has no tready (the PHY cannot be back-pressured), so
  // s_axis_tready is deliberately left unconsumed -- it must never go low, and
  // the integration testbench asserts exactly that.
  //
  // The FIFO is 9 bits wide: {tuser, tdata}. tuser (bad frame) rides with the
  // last byte so the parser sees it on its own clock.
  //--------------------------------------------------------------------------
  logic [7:0] rx_fifo_tdata;
  logic       rx_fifo_tuser;
  logic       rx_fifo_tvalid, rx_fifo_tlast, rx_fifo_tready;
  logic       rx_fifo_wr_ready;
  logic [8:0] rx_fifo_rd_word;

  assign {rx_fifo_tuser, rx_fifo_tdata} = rx_fifo_rd_word;

  axis_cdc_fifo #(
    .DATA_W (9),
    .ADDR_W (5)               // 32 entries
  ) u_rx_fifo (
    .s_axis_aclk    (rgmii_rx_clk_bufg),
    .s_axis_aresetn (phy_rst_n),
    .s_axis_tdata   ({mac_tuser, mac_tdata}),
    .s_axis_tvalid  (mac_tvalid),
    .s_axis_tlast   (mac_tlast),
    .s_axis_tready  (rx_fifo_wr_ready),
    .s_axis_almost_full (),   // unused here (Synth 8-7071)

    .m_axis_aclk    (core_clk),
    .m_axis_aresetn (core_rst_n),
    .m_axis_tdata   (rx_fifo_rd_word),
    .m_axis_tvalid  (rx_fifo_tvalid),
    .m_axis_tlast   (rx_fifo_tlast),
    .m_axis_tready  (rx_fifo_tready)
  );

  //--------------------------------------------------------------------------
  // Cut-through Stream Parser
  //--------------------------------------------------------------------------
  logic [BOOK_UPDATE_W-1:0] upd_tdata;
  logic                     upd_tvalid;
  // The Order Book ties tready high and the parser has no back-pressure input,
  // so this is monitoring only. The integration testbench asserts it stays high.
  logic                     upd_tready;
  // Parser checksum result. r_valid is a level (last packet's verdict) and is
  // left unconnected; the Risk Gateway uses the frame_* signals instead:
  // frame_open is high while an accepted packet is in flight, then frame_good
  // or frame_bad pulses once for it (bad FCS or bad UDP checksum).
  logic                     r_valid;
  logic                     frame_open, frame_good, frame_bad;

  cut_through_parser u_parser (
    .core_clk      (core_clk),
    .core_rst_n    (core_rst_n),
    .s_axis_tdata  (rx_fifo_tdata),
    .s_axis_tvalid (rx_fifo_tvalid),
    .s_axis_tlast  (rx_fifo_tlast),
    .s_axis_tuser  (rx_fifo_tuser),
    .s_axis_tready (rx_fifo_tready),
    .timestamp_now (timestamp_now),
    .m_axis_tdata  (upd_tdata),
    .m_axis_tvalid (upd_tvalid),
    .m_axis_tready (upd_tready),
    .r_valid       (r_valid),
    .frame_open    (frame_open),
    .frame_good    (frame_good),
    .frame_bad     (frame_bad)
  );

  //--------------------------------------------------------------------------
  // Order Book Array
  //--------------------------------------------------------------------------
  logic [PRICE_W-1:0]     tob_bid_price [NUM_ASSETS];
  logic [QTY_W-1:0]       tob_bid_qty   [NUM_ASSETS];
  logic [PRICE_W-1:0]     tob_ask_price [NUM_ASSETS];
  logic [QTY_W-1:0]       tob_ask_qty   [NUM_ASSETS];
  logic [TIMESTAMP_W-1:0] tob_timestamp [NUM_ASSETS];
  logic [NUM_ASSETS-1:0]  tob_updated;
  logic [NUM_ASSETS-1:0]  book_busy;
  // REDUCEs for a price not in the book. No port yet; for the future register file.
  logic [15:0]            reduce_miss_count;

  logic [DEPTH_ADDR_W-1:0] depth_rd_addr;
  logic                    depth_rd_en;
  logic [LEVEL_W-1:0]      depth_rd_data;

  order_book_array u_order_book (
    .core_clk      (core_clk),
    .core_rst_n    (core_rst_n),
    .s_axis_tdata  (upd_tdata),
    .s_axis_tvalid (upd_tvalid),
    .s_axis_tready (upd_tready),
    .tob_bid_price (tob_bid_price),
    .tob_bid_qty   (tob_bid_qty),
    .tob_ask_price (tob_ask_price),
    .tob_ask_qty   (tob_ask_qty),
    .tob_timestamp (tob_timestamp),
    .tob_updated   (tob_updated),
    .book_busy     (book_busy),
    .reduce_miss_count (reduce_miss_count),
    .depth_rd_addr (depth_rd_addr),
    .depth_rd_en   (depth_rd_en),
    .depth_rd_data (depth_rd_data)
  );

  //--------------------------------------------------------------------------
  // Alpha Engine (user sandbox region, FS-8/FS-9)
  //--------------------------------------------------------------------------
  logic [TRADE_W-1:0] order_tdata;
  logic               order_tuser, order_tvalid;
  portfolio_state_t   p_state;

  alpha_engine_core #(
    .THRESHOLD(ENGINE_THRESHOLD),
    .SKEW_SHIFT(ENGINE_SKEW_SHIFT),
    .RATE_LIMIT(ENGINE_RATE_LIMIT)
  ) u_alpha (
    .core_clk           (core_clk),
    .core_rst_n         (core_rst_n),
    .tob_bid_price      (tob_bid_price),
    .tob_bid_qty        (tob_bid_qty),
    .tob_ask_price      (tob_ask_price),
    .tob_ask_qty        (tob_ask_qty),
    .tob_timestamp      (tob_timestamp),
    .tob_updated        (tob_updated),
    .book_busy          (book_busy),
    .depth_rd_addr      (depth_rd_addr),
    .depth_rd_en        (depth_rd_en),
    .depth_rd_data      (depth_rd_data),
    .portfolio_state    (p_state),
    .m_axis_order_tdata (order_tdata),
    .m_axis_order_tuser (order_tuser),
    .m_axis_order_tvalid(order_tvalid)
  );

  //--------------------------------------------------------------------------
  // Pre-Trade Risk Gateway
  //
  // All six checks are live. Orders wait in the gateway's queue while the
  // parser's frame is open; frame_bad (bad FCS or bad UDP checksum) drops them
  // (viol_crc) and frame_good releases them. The output holds tvalid until the
  // TX Generator's tready. The blacklist is built in but empty by default
  // (BLACKLIST_N = 0); see the gateway header.
  //--------------------------------------------------------------------------
  logic [TRADE_W-1:0] tx_tdata;
  logic               tx_tuser, tx_tvalid;
  logic               trade_tready;     // from the TX Generator (declared here for the gateway)
  logic               queue_drop;       // 1-cycle pulse: order lost to a full queue

  pre_trade_risk_gateway #(
    .RATE_TOKENS(RISK_RATE_TOKENS),
    .RATE_PERIOD(RISK_RATE_PERIOD)
  ) u_risk (
    .core_clk            (core_clk),
    .rst_n               (core_rst_n),
    .s_axis_order_tdata  (order_tdata),
    .s_axis_order_tuser  (order_tuser),
    .s_axis_order_tvalid (order_tvalid),
    .hw_kill_switch      (kill_debounced),
    .frame_open          (frame_open),
    .frame_good         (frame_good),
    .frame_bad           (frame_bad),
    .m_axis_tx_tdata     (tx_tdata),
    .m_axis_tx_tuser     (tx_tuser),
    .m_axis_tx_tvalid    (tx_tvalid),
    .m_axis_tx_tready    (trade_tready),
    .queue_drop          (queue_drop)
  );

  //--------------------------------------------------------------------------
  // Portfolio State Tracker
  //
  // Sees only orders the TX Generator really takes (tvalid and tready), so the
  // position never counts an order that was held back.
  //--------------------------------------------------------------------------
  portfolio_state #(
    .PORTFOLIO_INITIAL_CASH(TOP_INITIAL_CASH)
  ) u_portfolio (
    .core_clk          (core_clk),
    .rst_n             (core_rst_n),
    .s_axis_tx_tdata   (tx_tdata),
    .s_axis_tx_tuser   (tx_tuser),
    .s_axis_tx_tvalid  (tx_tvalid && trade_tready),
    .m_portfolio_state (p_state)
  );

  //--------------------------------------------------------------------------
  // Outbound TX Generator
  //--------------------------------------------------------------------------
  logic [7:0] tx_byte_tdata;
  logic       tx_byte_tvalid, tx_byte_tlast;
  logic       tx_fifo_almost_full;    // from the TX CDC FIFO write side

  outbound_tx_generator u_tx_gen (
    .core_clk            (core_clk),
    .core_rst_n          (core_rst_n),
    .s_axis_trade_tdata  (tx_tdata),
    .s_axis_trade_tuser  (tx_tuser),
    .s_axis_trade_tvalid (tx_tvalid),
    .s_axis_trade_tready (trade_tready),
    .fifo_has_room       (~tx_fifo_almost_full),
    .timestamp_now       (timestamp_now),
    .m_axis_tdata        (tx_byte_tdata),
    .m_axis_tvalid       (tx_byte_tvalid),
    .m_axis_tlast        (tx_byte_tlast)
  );

  //--------------------------------------------------------------------------
  // Dropped-order telemetry
  //
  // Orders wait in the gateway's 8-entry queue while the TX Generator is busy.
  // trade_tready is low while the generator is serialising a frame AND while
  // the TX CDC FIFO cannot hold another frame. A drop now means the queue was
  // full: the gateway pulses queue_drop and the order is lost, counted here.
  // This is a real ceiling, not a bug to paper over: a full Ethernet frame
  // occupies the wire for 920 ns, so sustained order rates above ~1.09 M/s
  // cannot physically be carried. Counting the losses makes it observable.
  // (Orders dropped for a bad frame are not counted here; see the gateway's
  // corrupt_drop_count.)
  //--------------------------------------------------------------------------
  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n)                        order_drop_count <= 16'd0;
    else if (queue_drop &&
             order_drop_count != 16'hFFFF)  order_drop_count <= order_drop_count + 16'd1;
  end

  //--------------------------------------------------------------------------
  // TX CDC FIFO: 225 MHz -> 125 MHz
  //
  // The TX Generator produces bytes ~3x faster than the wire can carry them and
  // has no per-byte back-pressure, so this crossing is kept LOSSLESS by a START
  // GATE rather than by depth alone. s_axis_almost_full asserts once the FIFO can
  // no longer hold a whole outbound frame; the generator will not START a frame
  // while it is high (u_tx_gen.fifo_has_room). Excess orders then
  // wait in the gateway queue (dropped only if it fills, order_drop_count)
  // instead of being truncated mid-frame on the wire. (Previously the depth alone was load-bearing and a
  // second order 308-920 ns behind the first overran the FIFO; fixed by the start gate.)
  //
  // DEPTH must be >= one frame: the generator starts only with >= TX_FRAME_BYTES
  // free and then writes up to TX_FRAME_BYTES, so peak occupancy is bounded by
  // the depth. 128 (ADDR_W=7) is the smallest power of two >= 77.
  //--------------------------------------------------------------------------
  localparam int TX_FRAME_BYTES = 77;   // = outbound_tx_generator PKT_LEN

  logic tx_fifo_wr_ready;

  logic [7:0] tx_mac_tdata;
  logic       tx_mac_tvalid, tx_mac_tlast, tx_mac_tready;

  axis_cdc_fifo #(
    .DATA_W             (8),
    .ADDR_W             (7),              // 128 entries -- see note above
    .ALMOST_FULL_THRESH (TX_FRAME_BYTES)  // hold off a frame that would not fit
  ) u_tx_fifo (
    .s_axis_aclk        (core_clk),
    .s_axis_aresetn     (core_rst_n),
    .s_axis_tdata       (tx_byte_tdata),
    .s_axis_tvalid      (tx_byte_tvalid),
    .s_axis_tlast       (tx_byte_tlast),
    .s_axis_tready      (tx_fifo_wr_ready),
    .s_axis_almost_full (tx_fifo_almost_full),

    .m_axis_aclk        (rgmii_rx_clk_bufg),
    .m_axis_aresetn     (phy_rst_n),
    .m_axis_tdata       (tx_mac_tdata),
    .m_axis_tvalid      (tx_mac_tvalid),
    .m_axis_tlast       (tx_mac_tlast),
    .m_axis_tready      (tx_mac_tready)
  );

  // Sticky overflow flag: with the almost-full start gate above, this must never
  // assert. If it ever does, the gate or the threshold is wrong and frames are
  // going out corrupted -- pinned as a hard invariant (integration_crv C1).
  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n)                            tx_fifo_overflow <= 1'b0;
    else if (tx_byte_tvalid && !tx_fifo_wr_ready) tx_fifo_overflow <= 1'b1;
  end

  //--------------------------------------------------------------------------
  // TX MAC (125 MHz PHY domain)
  //
  // gmii_tx_clk is the RGMII receive clock: the PHY is clock master for both
  // directions on this board. See the note in clk_rst_gen if that ever changes.
  //--------------------------------------------------------------------------
  tx_mac_core #(
    .DST_MAC (DST_MAC)
  ) u_tx_mac (
    .gmii_tx_clk   (rgmii_rx_clk_bufg),
    .rst_n         (phy_rst_n),
    .s_axis_tdata  (tx_mac_tdata),
    .s_axis_tvalid (tx_mac_tvalid),
    .s_axis_tlast  (tx_mac_tlast),
    .s_axis_tready (tx_mac_tready),
    .rgmii_txc     (rgmii_tx_clk),
    .rgmii_txd     (rgmii_txd),
    .rgmii_tx_ctl  (rgmii_tx_ctl)
  );

  //--------------------------------------------------------------------------
  // Board Status LEDs (Active-Low)
  //--------------------------------------------------------------------------

  // Durations derived from ct_pkg::CORE_CLK_HZ, so they stay right if the
  // core clock changes.
  localparam int HEARTBEAT_HALF_CYCLES = CORE_CLK_HZ / 2;    // 0.5 s on, 0.5 s off
  localparam int DROP_FLASH_CYCLES     = CORE_CLK_HZ / 10;   // 100 ms
  localparam int HB_W                  = $clog2(HEARTBEAT_HALF_CYCLES);
  localparam int FLASH_W               = $clog2(DROP_FLASH_CYCLES + 1);

  // LED1: Heartbeat, 1 Hz blink, to prove the core clock is running and the
  // core domain is out of reset.
  logic [HB_W-1:0] heartbeat_cnt;
  logic            heartbeat;
  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      heartbeat_cnt <= '0;
      heartbeat     <= 1'b0;
    end else if (heartbeat_cnt == HB_W'(HEARTBEAT_HALF_CYCLES - 1)) begin
      heartbeat_cnt <= '0;
      heartbeat     <= ~heartbeat;
    end else begin
      heartbeat_cnt <= heartbeat_cnt + 1'b1;
    end
  end
  assign led_heartbeat_n = ~heartbeat;

  // LED2: Kill Switch (lit when active). Tied directly to the debounced kill signal.
  assign led_kill_n = ~kill_debounced;

  // LED3: Order Dropped (lit for 100 ms each time order_drop_count increments)
  logic [15:0]        last_drop_count;
  logic [FLASH_W-1:0] drop_flash_cnt;
  
  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      last_drop_count <= 16'd0;
      drop_flash_cnt <= '0;
      led_drop_n <= 1'b1; // idle off
    end else begin
      last_drop_count <= order_drop_count;
      
      if (order_drop_count != last_drop_count) begin
        drop_flash_cnt <= FLASH_W'(DROP_FLASH_CYCLES);
        led_drop_n <= 1'b0; // light up
      end else if (drop_flash_cnt != '0) begin
        drop_flash_cnt <= drop_flash_cnt - 1'b1;
        led_drop_n <= 1'b0;
      end else begin
        led_drop_n <= 1'b1;
      end
    end
  end

  // Frames whose last byte carries the RX MAC error bit (bad FCS or PHY error),
  // counted at the RX FIFO read side, before the parser's filter. Saturates.
  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) rx_bad_frame_count <= 16'd0;
    else if (rx_fifo_tvalid && rx_fifo_tready && rx_fifo_tlast && rx_fifo_tuser &&
             rx_bad_frame_count != 16'hFFFF)
      rx_bad_frame_count <= rx_bad_frame_count + 16'd1;
  end

  // LED5: Bad RX frame (ACTIVE HIGH, lit for 100 ms each time
  // rx_bad_frame_count increments). Same structure as LED3.
  logic [15:0]        last_rx_bad_count;
  logic [FLASH_W-1:0] rx_bad_flash_cnt;

  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      last_rx_bad_count <= 16'd0;
      rx_bad_flash_cnt  <= '0;
      led_rx_bad        <= 1'b0; // idle off
    end else begin
      last_rx_bad_count <= rx_bad_frame_count;

      if (rx_bad_frame_count != last_rx_bad_count) begin
        rx_bad_flash_cnt <= FLASH_W'(DROP_FLASH_CYCLES);
        led_rx_bad       <= 1'b1; // light up
      end else if (rx_bad_flash_cnt != '0) begin
        rx_bad_flash_cnt <= rx_bad_flash_cnt - 1'b1;
        led_rx_bad       <= 1'b1;
      end else begin
        led_rx_bad       <= 1'b0;
      end
    end
  end

  // LED4: TX Overflow (Latches ON until reset)
  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) led_overflow_n <= 1'b1;
    else if (tx_fifo_overflow) led_overflow_n <= 1'b0;
  end

endmodule
