//==============================================================================
// ct_tb_pkg
//
// Shared testbench code. It has the check functions and counters every bench uses,
// and the models and frame checks that several benches share.
//
// It holds these pieces.
//   check, check_int, check_hex, check_min, and the counters checks and errors.
//   CRC-32 (IEEE 802.3, reflected), one byte at a time.
//   ref_book, a reference price-level book written as a plain sorted list.
//   The layout of an OUCH Enter Order frame at the RGMII TX pins, and
//   check_egress_frame, which decodes one captured frame and reports each bad field.
//   egress_frame, the object rgmii_tx_monitor hands to the test.
//   lat_tracker, the per-order latency bound.
//   order_scoreboard, which follows each accepted order to its frame and keeps the cash
//   and positions those orders leave.
//
// ref_book does not copy the comparator of order_book_array. It works on a plain
// sorted list, so a mistake in the RTL search cannot be copied into the model.
//
// Every bench uses the checks. The other pieces serve order_book_crv_tb, commontrader_crv_tb,
// commontrader_replay_tb, commontrader_board_mirror_tb and rgmii_tx_monitor.
// Testbench only, never listed in synth.f.
//==============================================================================

`timescale 1ns/1ps

package ct_tb_pkg;
  import ct_pkg::*;

  // Check counters of the bench. Every bench prints them in its summary line.
  int unsigned checks = 0;  // checks done
  int unsigned errors = 0;  // checks that failed

  // A condition that must hold
  function automatic void check(input string name, input bit ok, input string detail = "");
    checks++;
    if (ok) begin
      $display("  [ ok ] %s %s", name, detail);
    end else begin
      errors++;
      $display("  [FAIL] %s %s", name, detail);
    end
  endfunction

  // An int value against the expected one
  function automatic void check_int(input string name, input int got, input int exp);
    checks++;
    if (got !== exp) begin
      errors++;
      $display("  [FAIL] %-46s got %0d, expected %0d", name, got, exp);
    end else begin
      $display("  [ ok ] %-46s %0d", name, got);
    end
  endfunction

  // A value of up to 64 bits against the expected one, printed in hex
  function automatic void check_hex(input string name, input logic [63:0] got,
                                    input logic [63:0] exp);
    checks++;
    if (got !== exp) begin
      errors++;
      $display("  [FAIL] %-46s got 0x%0h, expected 0x%0h", name, got, exp);
    end else begin
      $display("  [ ok ] %-46s 0x%0h", name, got);
    end
  endfunction

  // A count that must reach a minimum
  function automatic void check_min(input string name, input int got, input int lo);
    checks++;
    if (got < lo) begin
      errors++;
      $display("  [FAIL] %-46s got %0d, expected >= %0d", name, got, lo);
    end else begin
      $display("  [ ok ] %-46s %0d", name, got);
    end
  endfunction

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

  localparam logic [31:0] CRC32_RESIDUE = 32'hDEBB20E3;  // CRC over a correct frame with its FCS

  // One level of the reference book
  typedef struct packed {
    logic [PRICE_W-1:0] level_price;
    logic [QTY_W-1:0]   qty;
  } lvl_t;

  // What an operation did to the reference book
  typedef enum int {
    ADD_NEW,    // new level, nothing evicted
    ADD_AGG,    // aggregated into an existing level
    ADD_EVICT,  // new level on a full book, worst level pushed out
    ADD_DROP,   // worse than every level of a full book, discarded
    MOD_HIT,    // quantity changed, level kept
    DEL_HIT,    // level removed
    OP_MISS     // price not in the list
  } book_out_e;

  // Reference book of one asset and side. Rebuilt with push_back, because on xsim 2025.2 an
  // insert() at the tail of a queue of packed structs that had deletes can store a stale element.
  class ref_book;
    bit   side;       // SIDE_BID or SIDE_ASK
    lvl_t levels[$];  // best price first, at most NUM_LEVELS long

    function new(bit s);
      side = s;
    endfunction

    // Price a ranks ahead of price b on this side
    function bit better(logic [PRICE_W-1:0] a, logic [PRICE_W-1:0] b);
      return (side == SIDE_BID) ? (a > b) : (a < b);
    endfunction

    function int depth();
      return levels.size();
    endfunction

    // Level index of a price, -1 if it is not in the list
    function int find(logic [PRICE_W-1:0] level_price);
      for (int i = 0; i < levels.size(); i++) begin
        if (levels[i].level_price == level_price) begin
          return i;
        end
      end
      return -1;
    endfunction

    // Level i as the DUT stores it, an empty level reads as {0, 0}
    function lvl_t level(int i);
      lvl_t empty_level;
      empty_level = '0;
      return (i < levels.size()) ? levels[i] : empty_level;
    endfunction

    function bit has(logic [PRICE_W-1:0] level_price);
      return find(level_price) >= 0;
    endfunction

    // A level pushed past NUM_LEVELS is forgotten, so a later reduce() of its price misses, as in
    // the RTL. idx is the level the operation landed on or hit, -1 if none.
    function book_out_e add(logic [PRICE_W-1:0] level_price, logic [QTY_W-1:0] qty,
                            output int idx);
      int   pos;
      lvl_t n;
      idx = find(level_price);
      if (idx >= 0) begin
        levels[idx].qty = levels[idx].qty + qty;
        return ADD_AGG;
      end
      pos = levels.size();
      for (int i = 0; i < levels.size(); i++) begin
        if (better(level_price, levels[i].level_price)) begin
          pos = i;
          break;
        end
      end
      if (pos >= NUM_LEVELS) begin
        idx = -1;
        return ADD_DROP;
      end
      n.level_price = level_price;
      n.qty         = qty;
      begin
        lvl_t rebuilt[$];
        bit   evict;
        for (int i = 0; i < pos; i++) begin
          rebuilt.push_back(levels[i]);
        end
        rebuilt.push_back(n);
        for (int i = pos; i < levels.size(); i++) begin
          rebuilt.push_back(levels[i]);
        end
        evict = (rebuilt.size() > NUM_LEVELS);
        if (evict) begin
          void'(rebuilt.pop_back());
        end
        levels = rebuilt;
        idx    = pos;
        sane();
        return evict ? ADD_EVICT : ADD_NEW;
      end
    endfunction

    // Sets the quantity of a level. Not a DUT operation, and no bench calls it.
    function book_out_e modify(logic [PRICE_W-1:0] level_price, logic [QTY_W-1:0] qty,
                               output int idx);
      idx = find(level_price);
      if (idx < 0) begin
        return OP_MISS;
      end
      levels[idx].qty = qty;
      return MOD_HIT;
    endfunction

    // MSG_REDUCE. The level is removed when its quantity is <= qty.
    function book_out_e reduce(logic [PRICE_W-1:0] level_price, logic [QTY_W-1:0] qty,
                               output int idx);
      idx = find(level_price);
      if (idx < 0) begin
        return OP_MISS;
      end
      if (levels[idx].qty <= qty) begin
        return remove(level_price, idx);
      end
      levels[idx].qty = levels[idx].qty - qty;
      return MOD_HIT;
    endfunction

    // Removes a level. reduce() calls it when a REDUCE empties the level.
    function book_out_e remove(logic [PRICE_W-1:0] level_price, output int idx);
      lvl_t rebuilt[$];
      idx = find(level_price);
      if (idx < 0) begin
        return OP_MISS;
      end
      for (int i = 0; i < levels.size(); i++) begin
        if (i != idx) begin
          rebuilt.push_back(levels[i]);
        end
      end
      levels = rebuilt;
      sane();
      return DEL_HIT;
    endfunction

    // Model self-check. Prices strictly ordered, no empty levels, bounded depth.
    function void sane();
      if (levels.size() > NUM_LEVELS) begin
        $fatal(1, "ref_book: %0d levels", levels.size());
      end
      for (int i = 0; i < levels.size(); i++) begin
        if (levels[i].qty == 0) begin
          $fatal(1, "ref_book: level %0d has qty 0", i);
        end
        if (i > 0 && !better(levels[i-1].level_price, levels[i].level_price)) begin
          $fatal(1, "ref_book: level %0d px %0d not better than level %0d px %0d",
                 i-1, levels[i-1].level_price, i, levels[i].level_price);
        end
      end
    endfunction
  endclass

  // Egress frame as captured at the RGMII TX pins. Byte offsets are
  //   0 to 6    preamble 0x55         42 to 49   UDP header
  //   7         SFD 0xD5              50 to 96   OUCH 5.0 Enter Order, 47 bytes
  //   8 to 21   Ethernet header       97 to 98   FS-12 latency in core ticks
  //   22 to 41  IPv4 header           99 to 102  FCS
  localparam int EGRESS_LEN = 103;  // frame length in bytes
  localparam int OFF_ETH    = 8;    // Ethernet header
  localparam int OFF_IP     = 22;   // IPv4 header
  localparam int OFF_UDP    = 42;   // UDP header
  localparam int OFF_OUCH   = 50;   // OUCH Enter Order
  localparam int OFF_LAT    = 97;   // latency trailer

  // Addresses and ports of outbound_tx_generator and tx_mac_core
  localparam logic [47:0] FPGA_MAC  = 48'h00_0A_35_01_02_03;  // SRC_MAC of tx_mac_core
  localparam logic [31:0] FPGA_IP   = 32'hC0A8_0001;          // 192.168.0.1
  localparam logic [31:0] HOST_IP   = 32'hC0A8_0002;          // 192.168.0.2
  localparam logic [15:0] FPGA_PORT = 16'd50000;              // SRC_PORT of the TX Generator
  localparam logic [15:0] HOST_PORT = 16'd50001;              // DST_PORT of the TX Generator

  localparam int LOT_SIZE = 100;  // LOT_SIZE of alpha_engine_core, an order is 1 to LOT_SIZE shares

  // FS-12 latency window in core ticks, from the parser timestamp to the TX Generator accept.
  // A free-flowing order measures about 21 ticks. lat_tracker bounds the orders that wait longer.
  localparam int LAT_MIN = 16;
  localparam int LAT_MAX = 32;

  // Ticker of an asset, as in alpha_engine_core
  function automatic logic [63:0] ticker_of(int a);
    case (a)
      0:       return "AAPL    ";
      1:       return "MSFT    ";
      2:       return "AMZN    ";
      3:       return "GOOG    ";
      4:       return "TSLA    ";
      default: return "        ";
    endcase
  endfunction

  // Asset index of a ticker, -1 if it is not one of ours
  function automatic int asset_of(logic [63:0] sym);
    for (int a = 0; a < NUM_ASSETS; a++) begin
      if (sym == ticker_of(a)) begin
        return a;
      end
    end
    return -1;
  endfunction

  // One captured frame
  class egress_frame;
    logic [7:0] b[$];         // every byte from the preamble to the FCS
    realtime    t_end;        // time the last byte left the pins
    int         error_bytes;  // bytes sent with TX_ER
  endclass

  // The fields a bench reads from a decoded egress frame
  typedef struct {
    logic [47:0] dst_mac;
    logic [7:0]  side;
    logic [31:0] qty;
    logic [63:0] symbol;
    logic [63:0] price;
    logic [31:0] userref;
    logic [15:0] latency;
  } ouch_enter_t;

  // Decodes one frame and checks each field with a fixed or required value. The bench and
  // order_scoreboard check the rest. Returns the number of checks, one errs line per failure.
  function automatic int check_egress_frame(input  egress_frame  fr,
                                            input  logic [47:0]  exp_dst_mac,
                                            output ouch_enter_t  o,
                                            output string        errs[$]);
    int          n;
    logic [31:0] sum;
    logic [31:0] crc;
    logic [7:0]  f[$];

    n    = 0;
    errs = {};
    o    = '{default: '0};
    f    = fr.b;

    // A frame of the wrong length is reported once and not decoded further
    n++;
    if (f.size() != EGRESS_LEN) begin
      errs.push_back($sformatf("length %0d bytes, expected %0d", f.size(), EGRESS_LEN));
      return n;
    end

    // Preamble and SFD
    n++;
    for (int i = 0; i < 7; i++) begin
      if (f[i] !== 8'h55) begin
        errs.push_back($sformatf("preamble byte %0d = %02h", i, f[i]));
        break;
      end
    end
    n++;
    if (f[7] !== 8'hD5) begin
      errs.push_back($sformatf("SFD = %02h", f[7]));
    end

    // Ethernet
    o.dst_mac = {f[8], f[9], f[10], f[11], f[12], f[13]};
    n++;
    if (o.dst_mac !== exp_dst_mac) begin
      errs.push_back($sformatf("dst MAC %012h, expected %012h", o.dst_mac, exp_dst_mac));
    end
    n++;
    if ({f[14], f[15], f[16], f[17], f[18], f[19]} !== FPGA_MAC) begin
      errs.push_back("src MAC is not the FPGA's");
    end
    n++;
    if ({f[20], f[21]} !== 16'h0800) begin
      errs.push_back($sformatf("EtherType %04h", {f[20], f[21]}));
    end

    // IPv4
    n++;
    if (f[OFF_IP] !== 8'h45) begin
      errs.push_back($sformatf("IP version/IHL %02h", f[OFF_IP]));
    end
    n++;
    if ({f[OFF_IP+2], f[OFF_IP+3]} !== 16'd77) begin
      errs.push_back($sformatf("IP total length %0d, expected 77", {f[OFF_IP+2], f[OFF_IP+3]}));
    end
    n++;
    if (f[OFF_IP+6] !== 8'h40 || f[OFF_IP+7] !== 8'h00) begin
      errs.push_back("IP flags/fragment not DF/0");
    end
    n++;
    if (f[OFF_IP+8] !== 8'd64) begin
      errs.push_back($sformatf("IP TTL %0d", f[OFF_IP+8]));
    end
    n++;
    if (f[OFF_IP+9] !== 8'd17) begin
      errs.push_back($sformatf("IP protocol %0d", f[OFF_IP+9]));
    end
    n++;
    if ({f[OFF_IP+12], f[OFF_IP+13], f[OFF_IP+14], f[OFF_IP+15]} !== FPGA_IP ||
        {f[OFF_IP+16], f[OFF_IP+17], f[OFF_IP+18], f[OFF_IP+19]} !== HOST_IP) begin
      errs.push_back("IP addresses are not FPGA -> host");
    end

    // IP header checksum. The ones-complement sum of all ten words is 0xFFFF.
    n++;
    sum = 0;
    for (int i = 0; i < 20; i += 2) begin
      sum += {16'h0, f[OFF_IP+i], f[OFF_IP+i+1]};
    end
    sum = (sum & 32'hFFFF) + (sum >> 16);
    sum = (sum & 32'hFFFF) + (sum >> 16);
    if (sum[15:0] !== 16'hFFFF) begin
      errs.push_back($sformatf("IP header checksum bad (sum %04h)", sum[15:0]));
    end

    // UDP
    n++;
    if ({f[OFF_UDP], f[OFF_UDP+1]} !== FPGA_PORT || {f[OFF_UDP+2], f[OFF_UDP+3]} !== HOST_PORT) begin
      errs.push_back($sformatf("UDP ports %0d -> %0d", {f[OFF_UDP], f[OFF_UDP+1]},
                               {f[OFF_UDP+2], f[OFF_UDP+3]}));
    end
    n++;
    if ({f[OFF_UDP+4], f[OFF_UDP+5]} !== 16'd57) begin
      errs.push_back($sformatf("UDP length %0d, expected 57", {f[OFF_UDP+4], f[OFF_UDP+5]}));
    end
    n++;
    if ({f[OFF_UDP+6], f[OFF_UDP+7]} !== 16'h0000) begin
      errs.push_back("UDP checksum not 0 (tx_gen sends none)");
    end

    // OUCH Enter Order
    o.userref = {f[OFF_OUCH+1], f[OFF_OUCH+2], f[OFF_OUCH+3], f[OFF_OUCH+4]};
    o.side    = f[OFF_OUCH+5];
    o.qty     = {f[OFF_OUCH+6], f[OFF_OUCH+7], f[OFF_OUCH+8], f[OFF_OUCH+9]};
    for (int i = 0; i < 8; i++) begin
      o.symbol = {o.symbol[55:0], f[OFF_OUCH+10+i]};
    end
    for (int i = 0; i < 8; i++) begin
      o.price = {o.price[55:0], f[OFF_OUCH+18+i]};
    end
    o.latency = {f[OFF_LAT], f[OFF_LAT+1]};

    n++;
    if (f[OFF_OUCH] !== 8'h4F) begin
      errs.push_back($sformatf("OUCH type %02h, expected 'O'", f[OFF_OUCH]));
    end
    n++;
    if (o.side !== 8'h42 && o.side !== 8'h53) begin
      errs.push_back($sformatf("OUCH side %02h, expected 'B' or 'S'", o.side));
    end
    n++;
    if (o.qty == 0) begin
      errs.push_back("OUCH quantity 0");
    end
    n++;
    if (asset_of(o.symbol) < 0) begin
      errs.push_back($sformatf("OUCH symbol %016h is not a known ticker", o.symbol));
    end
    n++;
    if (o.price[63:32] != 0 || o.price == 0) begin
      errs.push_back($sformatf("OUCH price %0d (zero, or above 32 bits)", o.price));
    end
    n++;
    for (int i = 26; i <= 30; i++) begin
      if (f[OFF_OUCH+i] !== 8'h00) begin
        errs.push_back($sformatf("OUCH byte %0d (TIF..CrossType) = %02h", i, f[OFF_OUCH+i]));
        break;
      end
    end
    n++;
    for (int i = 31; i <= 44; i++) begin
      if (f[OFF_OUCH+i] !== 8'h20) begin
        errs.push_back($sformatf("OUCH ClOrdID byte %0d = %02h, expected space", i, f[OFF_OUCH+i]));
        break;
      end
    end
    n++;
    if ({f[OFF_OUCH+45], f[OFF_OUCH+46]} !== 16'h0000) begin
      errs.push_back("OUCH appendage length not 0");
    end

    // No byte may carry TX_ER
    n++;
    if (fr.error_bytes != 0) begin
      errs.push_back($sformatf("%0d bytes with TX_ER", fr.error_bytes));
    end

    // FCS. The CRC runs over the Ethernet header, the payload and the FCS itself.
    n++;
    crc = 32'hFFFF_FFFF;
    for (int i = OFF_ETH; i < EGRESS_LEN; i++) begin
      crc = crc32_byte(crc, f[i]);
    end
    if (crc !== CRC32_RESIDUE) begin
      errs.push_back($sformatf("FCS residue %08h, expected %08h", crc, CRC32_RESIDUE));
    end

    return n;
  endfunction

  // Constants of lat_tracker. Each margin covers the largest need report() prints in unmutated runs.
  localparam int      LAT_END_C        = 27;     // RX MAC, CDC FIFO and parser verdict. Largest need 25.
  localparam int      LAT_TX_SPAN      = 210;    // TX Generator accept to accept. Largest need 208.
  localparam realtime LAT_OWN_START_NS = 400.0;  // an update needs over 700 ns of its frame first

  // Latency bound of each order, from the parser stamp of its update to its TX Generator accept.
  // It bounds the wait, and order_scoreboard checks the exact value of the trailer.
  //   latency <= max(LAT_MAX,
  //                  [it waits for the verdict of its whole frame]
  //                    ticks(stamp to end of its frame at the RX pins) + LAT_END_C,
  //                  [if it waited for the TX Generator]
  //                    ticks(stamp to accept of the previous order) + LAT_TX_SPAN)
  class lat_tracker;
    realtime frame_start[$];         // start of every frame sent
    realtime frame_end[$];           // end of every frame sent
    realtime accept_time[$];         // time of every order accept
    int      accept_wait[$];         // cycles each order waited for the TX Generator
    int      wait_cycles   = 0;      // cycles waited by the order now at the gateway
    realtime last_accept   = -1.0;   // accept time of the previous checked order
    int      order_count   = 0;      // orders checked
    int      bound_count   = 0;      // orders not free-flowing (frame or TX term in use)
    int      end_need_max  = -1000;  // largest LAT_END_C any order needed (no TX wait)
    int      span_need_max = -1000;  // largest LAT_TX_SPAN an order needed (TX wait)

    // Called for every frame sent, with its start and end times at the RX pins, preamble included
    function void frame(realtime t_start, realtime t_end);
      frame_start.push_back(t_start);
      frame_end.push_back(t_end);
    endfunction

    // Called every core clock with the gateway output handshake, dut.tx_tvalid and dut.trade_tready
    function void clk(bit valid, bit ready, realtime now);
      if (valid && ready) begin
        accept_time.push_back(now);
        accept_wait.push_back(wait_cycles);
        wait_cycles = 0;
      end else if (valid) begin
        wait_cycles++;
      end
    endfunction

    // Called instead of check for an egress frame that failed to decode. It drops that order,
    // so the next frame is still compared with its own accept time.
    function void skip();
      if (accept_time.size() != 0) begin
        void'(accept_time.pop_front());
        void'(accept_wait.pop_front());
      end
    endfunction

    // Called once per decoded egress frame, in order. Returns "" within the bound, else a message.
    function string check(int lat);
      realtime accept_at, stamp_at;
      int      w, i, ticks, since, chain, bound;
      bit      have_prev;
      if (accept_time.size() == 0) begin
        return "no accepted order for this egress frame";
      end
      accept_at = accept_time.pop_front();
      w         = accept_wait.pop_front();
      stamp_at  = accept_at - real'(lat) * CORE_PERIOD_NS;

      // The owning frame is the latest one that started LAT_OWN_START_NS or more before the stamp
      for (i = frame_start.size() - 1; i >= 0; i--) begin
        if (frame_start[i] + LAT_OWN_START_NS <= stamp_at) begin
          break;
        end
      end
      if (i < 0) begin
        return $sformatf("no frame found for the order (latency %0d)", lat);
      end

      ticks       = int'($ceil((frame_end[i] - stamp_at) / CORE_PERIOD_NS));
      have_prev   = (w > 0 && last_accept >= 0.0);
      since       = have_prev ? int'($ceil((last_accept - stamp_at) / CORE_PERIOD_NS)) : 0;
      chain       = have_prev ? since + LAT_TX_SPAN : 0;
      last_accept = accept_at;
      order_count++;
      bound = (ticks + LAT_END_C > LAT_MAX) ? ticks + LAT_END_C : LAT_MAX;
      if (w == 0 && lat > LAT_MAX) begin
        bound_count++;
        if (lat - ticks > end_need_max) begin
          end_need_max = lat - ticks;
        end
      end

      // Span needed by an order the frame term does not cover
      if (have_prev && lat > bound) begin
        bound_count++;
        if (lat - since > span_need_max) begin
          span_need_max = lat - since;
        end
      end

      if (chain > bound) begin
        bound = chain;
      end
      if (lat > bound) begin
        return $sformatf("latency %0d above its bound %0d (stamp %0d ticks before frame end, tx wait %0d cycles)",
                         lat, bound, ticks, w);
      end
      return "";
    endfunction

    function string report();
      return $sformatf("per-order latency: %0d orders not free-flowing; frame-end allowance needed %0d (LAT_END_C %0d), TX accept span needed %0d (LAT_TX_SPAN %0d)",
                       bound_count, end_need_max, LAT_END_C, span_need_max, LAT_TX_SPAN);
    endfunction
  endclass

  // Follows each order from the TX Generator accept to its frame at the pins, and keeps the
  // cash and positions these orders must leave
  class order_scoreboard;
    ouch_enter_t expected[$];            // accepted orders whose frame is still to come
    int unsigned accepted_count = 0;     // orders accepted since the last restart
    longint      start_cash;             // cash after a reset
    longint      cash;                   // cash the accepted orders leave
    int          position [NUM_ASSETS];  // net position the accepted orders leave

    function new(longint initial_cash);
      start_cash = initial_cash;
      restart();
    endfunction

    // After a chip reset. Forgets the orders, with cash and positions as at the start.
    function void restart();
      expected       = {};
      accepted_count = 0;
      cash           = start_cash;
      for (int unsigned asset = 0; asset < NUM_ASSETS; asset++) begin
        position[asset] = 0;
      end
    endfunction

    // Called for each TX Generator accept. timestamp_now is the value the DUT samples then.
    function void accept(trade_t trade, bit is_buy, logic [TIMESTAMP_W-1:0] timestamp_now);
      ouch_enter_t            order;
      logic [TIMESTAMP_W-1:0] age;
      int                     asset;  // -1 for an unknown ticker
      longint                 value;
      order         = '{default: '0};
      age           = timestamp_now - trade.timestamp;
      order.side    = is_buy ? 8'h42 : 8'h53;
      order.qty     = trade.quantity;
      order.symbol  = trade.ticker;
      order.price   = 64'(trade.price);
      accepted_count++;
      order.userref = accepted_count;
      order.latency = 16'(age);
      expected.push_back(order);

      asset = asset_of(trade.ticker);
      if (asset >= 0) begin
        value = longint'(trade.price) * longint'(trade.quantity);
        if (is_buy) begin
          position[asset] += int'(trade.quantity);
          cash            -= value;
        end else begin
          position[asset] -= int'(trade.quantity);
          cash            += value;
        end
      end
    endfunction

    // Compares a decoded frame with the oldest order. Returns "" or every field that differs.
    function string check(ouch_enter_t order);
      ouch_enter_t want;
      string       msg;
      if (expected.size() == 0) begin
        return "no accepted order for this frame";
      end
      want = expected.pop_front();
      msg  = "";
      if (order.side !== want.side) begin
        msg = {msg, $sformatf(" side %02h, expected %02h.", order.side, want.side)};
      end
      if (order.qty !== want.qty) begin
        msg = {msg, $sformatf(" quantity %0d, expected %0d.", order.qty, want.qty)};
      end
      if (order.symbol !== want.symbol) begin
        msg = {msg, $sformatf(" symbol %016h, expected %016h.", order.symbol, want.symbol)};
      end
      if (order.price !== want.price) begin
        msg = {msg, $sformatf(" price %0d, expected %0d.", order.price, want.price)};
      end
      if (order.userref !== want.userref) begin
        msg = {msg, $sformatf(" UserRefNum %0d, expected %0d.", order.userref, want.userref)};
      end
      if (order.latency !== want.latency) begin
        msg = {msg, $sformatf(" latency %0d, expected %0d.", order.latency, want.latency)};
      end
      if (msg != "") begin
        msg = {"order differs from the accepted one.", msg};
      end
      return msg;
    endfunction

    // Called for a frame that did not decode. It drops that order.
    function void skip();
      if (expected.size() != 0) begin
        void'(expected.pop_front());
      end
    endfunction

    // Accepted orders without a frame
    function int waiting();
      return expected.size();
    endfunction

    // "" or the first difference in cash or a net position
    function string portfolio_error(portfolio_state_t portfolio);
      if (portfolio.available_cash !== cash) begin
        return $sformatf("cash %0d, expected %0d", portfolio.available_cash, cash);
      end
      for (int unsigned asset = 0; asset < NUM_ASSETS; asset++) begin
        if (portfolio.assets[asset].net_position !== position[asset]) begin
          return $sformatf("asset %0d position %0d, expected %0d", asset,
                           portfolio.assets[asset].net_position, position[asset]);
        end
      end
      return "";
    endfunction
  endclass

endpackage
