//==============================================================================
// commontrader_top
//
// Top level of the CommonTrader board. It wires the whole design together and
// owns the clocks, the kill switch input, the LEDs and the telemetry counters.
//
//   PHY -> RX MAC -> [RX CDC FIFO] -> Parser -> Order Book -> Alpha Engine
//                                                                   |
//                    PHY <- TX MAC <- [TX CDC FIFO] <- TX Gen <- Risk Gateway
//
// The logic relies on three rules.
//   The two CDC FIFOs are the only crossings for stream data. The bad-frame
//   flag (tuser) of the RX MAC travels through the RX FIFO with its byte.
//   Outside clk_rst_gen, the only other crossings are the 2-flop synchronisers of the kill
//   switch and of trading_hold. core_used crosses to board_clk inside clk_rst_gen.
//   The parser and the TX Generator read the same timestamp counter, so the
//   latency subtraction has one time origin.
//
// rgmii_rx_clk (125 MHz) clocks both MACs and the PHY side of both FIFOs. board_clk
// (200 MHz) runs only the reset sequencing, the link watchdog and the IDELAYCTRL.
// core_clk (225 MHz) clocks everything else. clk_rst_gen makes it from rgmii_rx_clk with
// an MMCM, so the core runs only with a gigabit link. The Risk Gateway holds each order
// until the parser reports whether its frame was good, so no order from a bad frame
// leaves. The gateway also waits for the TX Generator (tready).
//
// Clock is core_clk unless a section says otherwise.
// See setup/README.md, "Ethernet pin timing".
//==============================================================================

module commontrader_top
  import ct_pkg::*;
#(
  // Settings for the alpha engine, the risk gateway and the portfolio tracker
  parameter int          ENGINE_THRESHOLD  = 100,
  parameter int          ENGINE_SKEW_SHIFT = 0,
  parameter int          ENGINE_RATE_LIMIT = 25_000,
  parameter int          RISK_RATE_TOKENS  = 16,
  parameter int          RISK_RATE_PERIOD  = CORE_CLK_HZ / 1000,  // 1 ms token refill
  parameter logic [63:0] TOP_INITIAL_CASH  = INITIAL_CASH,

  // Destination MAC of every OUCH frame. The board has no ARP, so this is the host NIC's MAC.
  // The default is the USB dongle used for bring-up. Broadcast would send orders to every host.
  parameter logic [47:0] DST_MAC           = 48'h8C_51_09_20_8A_75,

  // IDELAYE2 taps on the five RGMII RX inputs (78 ps each). Sets where the IDDR samples
  // inside the RX data eye. Used only when SYNTHESIS is defined.
  parameter int          RX_IDELAY_TAPS    = 11,

  // Simulation only. 1 gives microsecond-scale reset and kill timers so system benches
  // reach traffic quickly. Ignored when SYNTHESIS is defined.
  parameter bit          SIM_FAST_TIMERS   = 1'b0
)
(
  // Board clock and reset
  input  logic       sys_clk_p,         // 200 MHz differential board clock
  input  logic       sys_clk_n,
  input  logic       sys_rst_n,

  // RGMII to and from the onboard PHY
  input  logic       rgmii_rx_clk,
  input  logic [3:0] rgmii_rxd,
  input  logic       rgmii_rx_ctl,
  output logic       rgmii_tx_clk,
  output logic [3:0] rgmii_txd,
  output logic       rgmii_tx_ctl,

  // Physical kill switch, active low at the pin because the board key idles high
  input  logic       hw_kill_switch_n,

  // PHY hardware reset. The PHY holds its RGMII RX clock off until it is released.
  output logic       eth_phy_rst_n,

  // Status LEDs, active low except led_rx_bad
  output logic       led_heartbeat_n,
  output logic       led_kill_n,
  output logic       led_drop_n,
  output logic       led_overflow_n,
  output logic       led_rx_bad         // active high, flashes on a bad FCS or PHY error
);

  // Telemetry and status, for an ILA or a future status register
  logic [15:0] order_drop_count;    // orders lost to a full gateway queue
  logic [15:0] rx_bad_frame_count;  // frames received with a bad FCS or PHY error
  logic        tx_fifo_overflow;    // sticky, the TX CDC FIFO overran
  logic        ts_wrapped;          // sticky, the timestamp counter rolled over

  // Clock buffers for the PHY receive clock
  logic rgmii_rx_clk_io;    // for the IDDR inputs
  logic rgmii_rx_clk_bufg;  // for the 125 MHz logic

`ifdef SYNTHESIS
  logic rgmii_rx_clk_ibuf;
  IBUF  u_ibuf_rx_clk  (.I(rgmii_rx_clk),      .O(rgmii_rx_clk_ibuf));
  BUFIO u_bufio_rx_clk (.I(rgmii_rx_clk_ibuf), .O(rgmii_rx_clk_io));
  BUFG  u_bufg_rx_clk  (.I(rgmii_rx_clk_ibuf), .O(rgmii_rx_clk_bufg));
`else
  assign rgmii_rx_clk_io   = rgmii_rx_clk;
  assign rgmii_rx_clk_bufg = rgmii_rx_clk;
`endif

  // Clocks and resets
  logic core_clk;
  logic core_rst_n;
  logic phy_rst_n;  // reset of the rgmii_rx_clk domain, not the PHY chip
  logic board_clk;
  logic core_used_q;   // the chip was in use since its last reset
  logic trading_hold;  // on board_clk, a link drop while in use keeps trading off
  logic table_ready;   // the parser's order table is clear
  logic core_ready;    // the table is clear and the kill key was read, so frames may arrive

`ifdef SYNTHESIS
  logic board_clk_ibuf;
  IBUFGDS u_ibufg_sys_clk (
    .I  (sys_clk_p),
    .IB (sys_clk_n),
    .O  (board_clk_ibuf)
  );

  // board_clk is also the IDELAYCTRL reference clock, which must come from a BUFG
  BUFG u_bufg_board (.I(board_clk_ibuf), .O(board_clk));

  // IDELAYCTRL calibrates the rx_mac_core IDELAYE2 taps. A power-on counter holds RST for 63
  // board_clk cycles (the IDELAYCTRL needs at least 52 ns). RDY is unused, calibration ends
  // long before the first frame.
  logic [5:0] idelayctrl_rst_count_q = '0;
  logic       idelayctrl_rst_q       = 1'b1;

  always_ff @(posedge board_clk) begin
    if (idelayctrl_rst_count_q != '1) begin
      idelayctrl_rst_count_q <= idelayctrl_rst_count_q + 1'b1;
    end
    idelayctrl_rst_q <= (idelayctrl_rst_count_q != '1);
  end

  IDELAYCTRL u_idelayctrl (
    .REFCLK (board_clk),
    .RST    (idelayctrl_rst_q),
    .RDY    ()
  );
`else
  assign board_clk = sys_clk_p;
`endif

  // The fast timers never reach a bitstream
`ifdef SYNTHESIS
  localparam bit FAST_TIMERS = 1'b0;
`else
  localparam bit FAST_TIMERS = SIM_FAST_TIMERS;
`endif

  localparam int BOARD_HZ = 200_000_000;  // board_clk

  // Clock and reset generator. Each trailing comment gives the fast time, then the real one.
  clk_rst_gen #(
    .BOARD_CLK_HZ        (BOARD_HZ),
    .DEBOUNCE_CYCLES     (FAST_TIMERS ? BOARD_HZ / 200_000   : BOARD_HZ / 200),   // 5 us, 5 ms
    .PHY_RST_CYCLES      (FAST_TIMERS ? BOARD_HZ / 100_000   : BOARD_HZ / 100),   // 10 us, 10 ms
    .CLK_STABLE_CYCLES   (FAST_TIMERS ? BOARD_HZ / 1_000_000 : BOARD_HZ / 1000),  // 1 us, 1 ms
    .LOCK_TIMEOUT_CYCLES (FAST_TIMERS ? BOARD_HZ / 1_000_000 : BOARD_HZ / 1000)   // 1 us, 1 ms
  ) u_clk_rst (
    .board_clk     (board_clk),
    .sys_rst_n     (sys_rst_n),
    .rgmii_rx_clk  (rgmii_rx_clk_bufg),
    .core_used     (core_used_q),
    .core_ready    (core_ready),
    .core_clk      (core_clk),
    .core_rst_n    (core_rst_n),
    .phy_rst_n     (phy_rst_n),
    .eth_phy_rst_n (eth_phy_rst_n),
    .trading_hold  (trading_hold)
  );

  // Timestamp counter, shared by the parser and the TX Generator
  logic [TIMESTAMP_W-1:0] timestamp_now;

  timestamp_counter #(
    .WIDTH (TIMESTAMP_W)
  ) u_timestamp (
    .clk           (core_clk),
    .rst_n         (core_rst_n),
    .timestamp_now (timestamp_now),
    .wrapped       (ts_wrapped)
  );

  // Kill switch synchroniser and debounce. A new level of the active-low pin must hold for 5 ms
  // (5 us with fast timers). Frames stay out until the first level after a core reset has held
  // that long, so a key held through a reset blocks the first order. trading_hold stops it too.
  localparam int KILL_DEBOUNCE_CYCLES = FAST_TIMERS ? CORE_CLK_HZ / 200_000 : CORE_CLK_HZ / 200;
  localparam int KILL_DEBOUNCE_W      = $clog2(KILL_DEBOUNCE_CYCLES + 1);

  logic                       kill_meta;              // first synchroniser stage
  logic                       kill_sync;              // second synchroniser stage
  logic                       kill_sync_q;            // kill_sync one cycle ago
  logic                       kill_debounced_q;       // the kill the design uses
  logic [KILL_DEBOUNCE_W-1:0] kill_debounce_count_q;  // cycles the new level has held
  logic                       kill_settled_q;         // the key was read since the core reset
  (* ASYNC_REG = "TRUE" *) logic trading_hold_meta;   // first synchroniser stage
  (* ASYNC_REG = "TRUE" *) logic trading_hold_sync;   // second synchroniser stage
  logic                       stop_trading;           // the gateway's kill input

  assign stop_trading = kill_debounced_q | trading_hold_sync;
  assign core_ready   = table_ready && kill_settled_q;

  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      trading_hold_meta     <= 1'b0;
      trading_hold_sync     <= 1'b0;
      kill_meta             <= 1'b0;
      kill_sync             <= 1'b0;
      kill_sync_q           <= 1'b0;
      kill_debounced_q      <= 1'b0;
      kill_debounce_count_q <= '0;
      kill_settled_q        <= 1'b0;
    end else begin
      trading_hold_meta <= trading_hold;
      trading_hold_sync <= trading_hold_meta;

      kill_meta   <= ~hw_kill_switch_n;
      kill_sync   <= kill_meta;
      kill_sync_q <= kill_sync;

      if (!kill_settled_q && kill_sync != kill_sync_q) begin
        kill_debounce_count_q <= '0;  // the first level must hold for the whole count too
      end else if (kill_sync != kill_debounced_q || !kill_settled_q) begin
        kill_debounce_count_q <= kill_debounce_count_q + 1'b1;
        if (kill_debounce_count_q == KILL_DEBOUNCE_W'(KILL_DEBOUNCE_CYCLES)) begin
          kill_debounced_q      <= kill_sync;
          kill_settled_q        <= 1'b1;
          kill_debounce_count_q <= '0;
        end
      end else begin
        kill_debounce_count_q <= '0;
      end
    end
  end

  // RX MAC, 125 MHz PHY domain
  logic [7:0] mac_tdata;
  logic       mac_tvalid;
  logic       mac_tlast;
  logic       mac_tuser;  // 1 on the tlast beat of a bad frame

  rx_mac_core #(
    .RX_IDELAY_TAPS (RX_IDELAY_TAPS)
  ) u_rx_mac (
    .rgmii_rx_clk_io (rgmii_rx_clk_io),
    .rgmii_rx_clk    (rgmii_rx_clk_bufg),
    .rgmii_rst_n     (phy_rst_n),
    .rgmii_rxd       (rgmii_rxd),
    .rgmii_rx_ctl    (rgmii_rx_ctl),
    .m_axis_tdata    (mac_tdata),
    .m_axis_tvalid   (mac_tvalid),
    .m_axis_tlast    (mac_tlast),
    .m_axis_tuser    (mac_tuser)
  );

  // RX CDC FIFO, 125 MHz to 225 MHz. The read side is faster, so it only absorbs startup skew.
  // The PHY cannot be paused, so the write side tready is not used and must never go low.
  logic [7:0] rx_fifo_tdata;
  logic       rx_fifo_tuser;
  logic       rx_fifo_tvalid;
  logic       rx_fifo_tlast;
  logic       rx_fifo_tready;
  logic       rx_fifo_wr_ready;
  logic [8:0] rx_fifo_rd_word;

  assign {rx_fifo_tuser, rx_fifo_tdata} = rx_fifo_rd_word;

  axis_cdc_fifo #(
    .DATA_W (9),  // {tuser, tdata}, so the bad-frame flag crosses with its byte
    .ADDR_W (5)   // 32 entries
  ) u_rx_fifo (
    .s_axis_aclk        (rgmii_rx_clk_bufg),
    .s_axis_aresetn     (phy_rst_n),
    .s_axis_tdata       ({mac_tuser, mac_tdata}),
    .s_axis_tvalid      (mac_tvalid),
    .s_axis_tlast       (mac_tlast),
    .s_axis_tready      (rx_fifo_wr_ready),
    .s_axis_almost_full (),

    .m_axis_aclk        (core_clk),
    .m_axis_aresetn     (core_rst_n),
    .m_axis_tdata       (rx_fifo_rd_word),
    .m_axis_tvalid      (rx_fifo_tvalid),
    .m_axis_tlast       (rx_fifo_tlast),
    .m_axis_tready      (rx_fifo_tready)
  );

  // Cut-through stream parser
  logic [BOOK_UPDATE_W-1:0] upd_tdata;
  logic                     upd_tvalid;
  logic                     upd_tready;  // high while the order book is idle

  // frame_open is high while an accepted packet is in flight. Then frame_good or
  // frame_bad pulses once for it. A bad frame has a bad FCS, a PHY error or a bad UDP checksum.
  logic                     frame_open;
  logic                     frame_good;
  logic                     frame_bad;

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
    .r_valid       (),  // unused, the gateway takes the verdict from frame_good and frame_bad
    .frame_open    (frame_open),
    .frame_good    (frame_good),
    .frame_bad     (frame_bad),
    .table_ready   (table_ready)
  );

  // Core in use. Set by the first accepted frame or by the kill switch. A link drop after
  // that keeps trading off (clk_rst_gen).
  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      core_used_q <= 1'b0;
    end else if (frame_open || kill_debounced_q) begin
      core_used_q <= 1'b1;
    end
  end

  // Order book array
  logic [PRICE_W-1:0]      tob_bid_price [NUM_ASSETS];
  logic [QTY_W-1:0]        tob_bid_qty   [NUM_ASSETS];
  logic [PRICE_W-1:0]      tob_ask_price [NUM_ASSETS];
  logic [QTY_W-1:0]        tob_ask_qty   [NUM_ASSETS];
  logic [TIMESTAMP_W-1:0]  tob_timestamp [NUM_ASSETS];
  logic [NUM_ASSETS-1:0]   tob_updated;
  logic [NUM_ASSETS-1:0]   book_busy;
  logic [MISS_COUNT_W-1:0] reduce_miss_count;  // no port yet, for a future register file

  logic [DEPTH_ADDR_W-1:0] depth_rd_addr;
  logic                    depth_rd_en;
  logic [LEVEL_W-1:0]      depth_rd_data;

  order_book_array u_order_book (
    .core_clk          (core_clk),
    .core_rst_n        (core_rst_n),
    .s_axis_tdata      (upd_tdata),
    .s_axis_tvalid     (upd_tvalid),
    .s_axis_tready     (upd_tready),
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

  // Alpha engine, the user strategy region
  logic [TRADE_W-1:0] order_tdata;
  logic               order_tuser;
  logic               order_tvalid;
  portfolio_state_t   portfolio;

  alpha_engine_core #(
    .THRESHOLD  (ENGINE_THRESHOLD),
    .SKEW_SHIFT (ENGINE_SKEW_SHIFT),
    .RATE_LIMIT (ENGINE_RATE_LIMIT)
  ) u_alpha (
    .core_clk            (core_clk),
    .core_rst_n          (core_rst_n),
    .tob_bid_price       (tob_bid_price),
    .tob_bid_qty         (tob_bid_qty),
    .tob_ask_price       (tob_ask_price),
    .tob_ask_qty         (tob_ask_qty),
    .tob_timestamp       (tob_timestamp),
    .tob_updated         (tob_updated),
    .book_busy           (book_busy),
    .depth_rd_addr       (depth_rd_addr),
    .depth_rd_en         (depth_rd_en),
    .depth_rd_data       (depth_rd_data),
    .portfolio_state     (portfolio),
    .m_axis_order_tdata  (order_tdata),
    .m_axis_order_tuser  (order_tuser),
    .m_axis_order_tvalid (order_tvalid)
  );

  // Pre-trade risk gateway. Orders wait in its queue while the parser's frame is open, then a
  // good frame releases them and a bad one drops them. tx_tvalid holds until trade_tready.
  logic [TRADE_W-1:0] tx_tdata;
  logic               tx_tuser;
  logic               tx_tvalid;
  logic               trade_tready;  // from the TX Generator, declared here for the gateway
  logic               queue_drop;    // 1 cycle pulse, an order was lost to a full queue

  pre_trade_risk_gateway #(
    .RATE_TOKENS (RISK_RATE_TOKENS),
    .RATE_PERIOD (RISK_RATE_PERIOD)
  ) u_risk (
    .core_clk            (core_clk),
    .rst_n               (core_rst_n),
    .s_axis_order_tdata  (order_tdata),
    .s_axis_order_tuser  (order_tuser),
    .s_axis_order_tvalid (order_tvalid),
    .hw_kill_switch      (stop_trading),
    .frame_open          (frame_open),
    .frame_good          (frame_good),
    .frame_bad           (frame_bad),
    .m_axis_tx_tdata     (tx_tdata),
    .m_axis_tx_tuser     (tx_tuser),
    .m_axis_tx_tvalid    (tx_tvalid),
    .m_axis_tx_tready    (trade_tready),
    .queue_drop          (queue_drop)
  );

  // Portfolio state tracker. It sees only orders the TX Generator takes, so the position
  // never counts an order that was held back.
  portfolio_state #(
    .PORTFOLIO_INITIAL_CASH (TOP_INITIAL_CASH)
  ) u_portfolio (
    .core_clk          (core_clk),
    .rst_n             (core_rst_n),
    .s_axis_tx_tdata   (tx_tdata),
    .s_axis_tx_tuser   (tx_tuser),
    .s_axis_tx_tvalid  (tx_tvalid && trade_tready),
    .m_portfolio_state (portfolio)
  );

  // Outbound TX generator
  logic [7:0] tx_byte_tdata;
  logic       tx_byte_tvalid;
  logic       tx_byte_tlast;
  logic       tx_fifo_almost_full;  // from the TX CDC FIFO write side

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

  localparam logic [15:0] COUNT_SATURATED = 16'hFFFF;  // top value of the 16-bit drop counters

  // Counts orders lost to a full gateway queue (not bad-frame drops). A frame takes 920 ns on
  // the wire, so above about 1.09 M orders a second the queue fills and orders are lost.
  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      order_drop_count <= 16'd0;
    end else if (queue_drop && order_drop_count != COUNT_SATURATED) begin
      order_drop_count <= order_drop_count + 16'd1;
    end
  end

  // TX CDC FIFO, 225 MHz to 125 MHz. The generator writes a frame nearly 3 times faster than
  // the wire and cannot pause in it, so it starts one only when the FIFO can hold all of it.
  localparam int TX_FRAME_BYTES = 77;  // outbound_tx_generator PKT_LEN

  logic       tx_fifo_wr_ready;
  logic [7:0] tx_mac_tdata;
  logic       tx_mac_tvalid;
  logic       tx_mac_tlast;
  logic       tx_mac_tready;

  axis_cdc_fifo #(
    .DATA_W             (8),
    .ADDR_W             (7),              // 128 entries, the least power of two holding a frame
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

  // TX FIFO overflow flag, sticky. The almost-full start gate should keep it clear, so a set
  // flag means the gate or the threshold is wrong and frames leave corrupted.
  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      tx_fifo_overflow <= 1'b0;
    end else if (tx_byte_tvalid && !tx_fifo_wr_ready) begin
      tx_fifo_overflow <= 1'b1;
    end
  end

  // TX MAC, 125 MHz PHY domain. gmii_tx_clk is the RGMII receive clock, because the PHY is
  // the clock master in both directions on this board.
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

  // Bad frame counter. Counts frames whose last byte carries the RX MAC error bit, at the RX
  // FIFO read side before the parser filters them. Saturates.
  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      rx_bad_frame_count <= 16'd0;
    // rx_fifo_tready is the always-high parser input, so it is never low when tvalid is high.
    // verilator coverage_off
    end else if (rx_fifo_tvalid && rx_fifo_tready && rx_fifo_tlast && rx_fifo_tuser &&
    // verilator coverage_on
                 rx_bad_frame_count != COUNT_SATURATED) begin
      rx_bad_frame_count <= rx_bad_frame_count + 16'd1;
    end
  end

  // Status LEDs. Times follow from CORE_CLK_HZ, so they stay right if the core clock changes.
  localparam int HEARTBEAT_HALF_CYCLES = CORE_CLK_HZ / 2;   // 0.5 s on, 0.5 s off
  localparam int FLASH_CYCLES          = CORE_CLK_HZ / 10;  // 100 ms, the LED3 and LED5 flash
  localparam int HEARTBEAT_W           = $clog2(HEARTBEAT_HALF_CYCLES);
  localparam int FLASH_W               = $clog2(FLASH_CYCLES + 1);

  // LED1 heartbeat, 1 Hz blink, shows the core clock runs and the core is out of reset
  logic [HEARTBEAT_W-1:0] heartbeat_count_q;
  logic                   heartbeat_q;

  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      heartbeat_count_q <= '0;
      heartbeat_q       <= 1'b0;
    end else if (heartbeat_count_q == HEARTBEAT_W'(HEARTBEAT_HALF_CYCLES - 1)) begin
      heartbeat_count_q <= '0;
      heartbeat_q       <= ~heartbeat_q;
    end else begin
      heartbeat_count_q <= heartbeat_count_q + 1'b1;
    end
  end

  assign led_heartbeat_n = ~heartbeat_q;

  // LED2 kill switch, lit while the key is held, and after a link drop until the reset key.
  // The gateway keeps the kill latched until reset.
  assign led_kill_n = ~stop_trading;

  // LED3 order dropped, lit for 100 ms each time order_drop_count increments
  logic [15:0]        last_drop_count_q;   // order_drop_count one cycle ago
  logic [FLASH_W-1:0] drop_flash_count_q;  // cycles of light left

  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      last_drop_count_q  <= 16'd0;
      drop_flash_count_q <= '0;
      led_drop_n         <= 1'b1;
    end else begin
      last_drop_count_q <= order_drop_count;

      if (order_drop_count != last_drop_count_q) begin
        drop_flash_count_q <= FLASH_W'(FLASH_CYCLES);
        led_drop_n         <= 1'b0;
      end else if (drop_flash_count_q != '0) begin
        drop_flash_count_q <= drop_flash_count_q - 1'b1;
        led_drop_n         <= 1'b0;
      end else begin
        led_drop_n         <= 1'b1;
      end
    end
  end

  // LED4 TX overflow, on until reset
  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      led_overflow_n <= 1'b1;
    end else if (tx_fifo_overflow) begin
      led_overflow_n <= 1'b0;
    end
  end

  // LED5 bad RX frame, active high, lit for 100 ms each time rx_bad_frame_count
  // increments. It shows whether the RGMII RX pins capture cleanly.
  logic [15:0]        last_rx_bad_count_q;   // rx_bad_frame_count one cycle ago
  logic [FLASH_W-1:0] rx_bad_flash_count_q;  // cycles of light left

  always_ff @(posedge core_clk or negedge core_rst_n) begin
    if (!core_rst_n) begin
      last_rx_bad_count_q  <= 16'd0;
      rx_bad_flash_count_q <= '0;
      led_rx_bad           <= 1'b0;
    end else begin
      last_rx_bad_count_q <= rx_bad_frame_count;

      if (rx_bad_frame_count != last_rx_bad_count_q) begin
        rx_bad_flash_count_q <= FLASH_W'(FLASH_CYCLES);
        led_rx_bad           <= 1'b1;
      end else if (rx_bad_flash_count_q != '0) begin
        rx_bad_flash_count_q <= rx_bad_flash_count_q - 1'b1;
        led_rx_bad           <= 1'b1;
      end else begin
        led_rx_bad           <= 1'b0;
      end
    end
  end

endmodule
