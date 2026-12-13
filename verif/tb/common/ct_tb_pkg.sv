//==============================================================================
// ct_tb_pkg  -  shared testbench helpers for the full-chip benches
//
// Used by commontrader_crv_tb (integration_crv) and commontrader_replay_tb
// (replay). It holds what both benches must agree on:
//   - CRC-32 (IEEE 802.3, reflected), one byte at a time
//   - ref_book, a price-level reference book written as a plain sorted list
//     (it does not copy order_book_array's comparator; see the class note)
//   - the layout of an OUCH Enter Order frame as it leaves the RGMII TX pins,
//     and check_egress_frame(), which decodes one captured frame and reports
//     every field that is wrong
//   - egress_frame, the object rgmii_tx_monitor hands to the test
//
// Testbench only: listed in the bench filelists, never in synth.f.
//==============================================================================

`timescale 1ns/1ps

package ct_tb_pkg;
  import ct_pkg::*;

  //--------------------------------------------------------------------------
  // CRC-32 (IEEE 802.3, reflected)
  //--------------------------------------------------------------------------
  function automatic logic [31:0] crc32_byte(input logic [31:0] c_in,
                                             input logic [7:0]  d);
    logic [31:0] c;
    c = c_in ^ {24'h0, d};
    for (int i = 0; i < 8; i++)
      c = c[0] ? ((c >> 1) ^ 32'hEDB88320) : (c >> 1);
    return c;
  endfunction

  // Residue of a correct frame when the CRC runs over data + FCS.
  localparam logic [31:0] CRC32_RESIDUE = 32'hDEBB20E3;

  //--------------------------------------------------------------------------
  // Reference price-level book for ONE {asset, side}.
  //
  // A sorted list of {price, qty}, best price first, at most NUM_LEVELS long.
  // It is deliberately written as list operations (find, insert, delete,
  // truncate) rather than as the DUT's "first exact match, else first level
  // we out-rank" comparator, so a mistake in the RTL's search cannot be copied
  // into the model.
  //
  // reduce() is what order_book_array does for MSG_REDUCE: subtract, and remove
  // the level when its quantity <= N. A price not in the list is a no-op
  // (OP_MISS), as in the RTL. add() forgets a level pushed past NUM_LEVELS, so a later reduce()
  // of that price is a miss, like the RTL. modify() and remove() are older
  // helpers, not DUT operations any more; the top-level benches still call them.
  //
  // The list is rebuilt with push_back instead of using insert()/delete(i).
  // On xsim 2025.2, insert() at the tail of a queue of packed structs that has
  // had elements deleted can store a stale element instead of the new one;
  // rebuilding avoids it. sane() re-checks the ordering after every change.
  //--------------------------------------------------------------------------
  typedef struct packed {
    logic [PRICE_W-1:0] px;
    logic [QTY_W-1:0]   qty;
  } lvl_t;

  typedef enum int {
    ADD_NEW,      // new level, nothing evicted
    ADD_AGG,      // aggregated into an existing level
    ADD_EVICT,    // new level on a full book, worst level pushed out
    ADD_DROP,     // worse than every level of a full book, discarded
    MOD_HIT,
    DEL_HIT,
    OP_MISS       // modify/remove of a price that is not in the list
  } book_out_e;

  class ref_book;
    bit   side;               // SIDE_BID or SIDE_ASK
    lvl_t lv[$];              // best first

    function new(bit s);
      side = s;
    endfunction

    function bit better(logic [PRICE_W-1:0] a, logic [PRICE_W-1:0] b);
      return (side == SIDE_BID) ? (a > b) : (a < b);
    endfunction

    function int depth();
      return lv.size();
    endfunction

    function int find(logic [PRICE_W-1:0] px);
      for (int i = 0; i < lv.size(); i++)
        if (lv[i].px == px) return i;
      return -1;
    endfunction

    // Level i as the DUT stores it: empty levels read as {0, 0}.
    function lvl_t level(int i);
      lvl_t z;
      z = '0;
      return (i < lv.size()) ? lv[i] : z;
    endfunction

    function bit has(logic [PRICE_W-1:0] px);
      return find(px) >= 0;
    endfunction

    // idx: level the operation landed on or hit, -1 if none.
    function book_out_e add(logic [PRICE_W-1:0] px, logic [QTY_W-1:0] qty,
                            output int idx);
      int   pos;
      lvl_t n;
      idx = find(px);
      if (idx >= 0) begin
        lv[idx].qty = lv[idx].qty + qty;
        return ADD_AGG;
      end
      pos = lv.size();
      for (int i = 0; i < lv.size(); i++)
        if (better(px, lv[i].px)) begin pos = i; break; end
      if (pos >= NUM_LEVELS) begin
        idx = -1;
        return ADD_DROP;
      end
      n.px  = px;
      n.qty = qty;
      begin
        lvl_t nq[$];
        bit   evict;
        for (int i = 0; i < pos; i++)         nq.push_back(lv[i]);
        nq.push_back(n);
        for (int i = pos; i < lv.size(); i++) nq.push_back(lv[i]);
        evict = (nq.size() > NUM_LEVELS);
        if (evict) void'(nq.pop_back());
        lv  = nq;
        idx = pos;
        sane();
        return evict ? ADD_EVICT : ADD_NEW;
      end
    endfunction

    function book_out_e modify(logic [PRICE_W-1:0] px, logic [QTY_W-1:0] qty,
                               output int idx);
      idx = find(px);
      if (idx < 0) return OP_MISS;
      lv[idx].qty = qty;
      return MOD_HIT;
    endfunction

    // MSG_REDUCE. MOD_HIT: level kept with less quantity. DEL_HIT: level
    // removed (quantity <= qty). OP_MISS: price not in the list.
    function book_out_e reduce(logic [PRICE_W-1:0] px, logic [QTY_W-1:0] qty,
                               output int idx);
      idx = find(px);
      if (idx < 0) return OP_MISS;
      if (lv[idx].qty <= qty) return remove(px, idx);
      lv[idx].qty = lv[idx].qty - qty;
      return MOD_HIT;
    endfunction

    function book_out_e remove(logic [PRICE_W-1:0] px, output int idx);
      lvl_t nq[$];
      idx = find(px);
      if (idx < 0) return OP_MISS;
      for (int i = 0; i < lv.size(); i++)
        if (i != idx) nq.push_back(lv[i]);
      lv = nq;
      sane();
      return DEL_HIT;
    endfunction

    // Model self-check: strictly price-ordered, no empty levels, bounded.
    function void sane();
      if (lv.size() > NUM_LEVELS)
        $fatal(1, "ref_book: %0d levels", lv.size());
      for (int i = 0; i < lv.size(); i++) begin
        if (lv[i].qty == 0) $fatal(1, "ref_book: level %0d has qty 0", i);
        if (i > 0 && !better(lv[i-1].px, lv[i].px))
          $fatal(1, "ref_book: level %0d px %0d not better than level %0d px %0d",
                 i-1, lv[i-1].px, i, lv[i].px);
      end
    endfunction
  endclass

  //--------------------------------------------------------------------------
  // Egress frame as captured at the RGMII TX pins
  //
  //   [0..6]    preamble 0x55          [42..49]  UDP header
  //   [7]       SFD 0xD5               [50..96]  OUCH 5.0 Enter Order (47 B)
  //   [8..21]   Ethernet header        [97..98]  FS-12 latency (core ticks)
  //   [22..41]  IPv4 header            [99..102] FCS
  //
  // Constants match outbound_tx_generator.sv and tx_mac_core.sv.
  //--------------------------------------------------------------------------
  localparam int EGRESS_LEN = 103;
  localparam int OFF_ETH    = 8;
  localparam int OFF_IP     = 22;
  localparam int OFF_UDP    = 42;
  localparam int OFF_OUCH   = 50;
  localparam int OFF_LAT    = 97;

  localparam logic [47:0] FPGA_MAC  = 48'h00_0A_35_01_02_03;  // tx_mac_core SRC_MAC
  localparam logic [31:0] FPGA_IP   = 32'hC0A8_0001;          // 192.168.0.1
  localparam logic [31:0] HOST_IP   = 32'hC0A8_0002;          // 192.168.0.2
  localparam logic [15:0] FPGA_PORT = 16'd50000;              // tx_gen SRC_PORT
  localparam logic [15:0] HOST_PORT = 16'd50001;              // tx_gen DST_PORT

  // alpha_engine_core LOT_SIZE default: every order is 1..LOT_SIZE shares.
  localparam int LOT_SIZE = 100;

  // FS-12 latency telemetry window, in core ticks (parser timestamp to TX
  // Generator accept). Every frame in integration, replay and integration_crv
  // measured 20 ticks (88.9 ns); the window allows a few cycles either way.
  localparam int LAT_MIN = 16;
  localparam int LAT_MAX = 32;

  // alpha_engine_core ticker_of()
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

  // Asset index of a ticker, -1 if it is not one of ours.
  function automatic int asset_of(logic [63:0] sym);
    for (int a = 0; a < NUM_ASSETS; a++)
      if (sym == ticker_of(a)) return a;
    return -1;
  endfunction

  class egress_frame;
    logic [7:0] b[$];
    realtime    t_end;        // time the frame's last byte left the pins
  endclass

  typedef struct {
    logic [47:0] dst_mac;
    logic [7:0]  side;
    logic [31:0] qty;
    logic [63:0] symbol;
    logic [63:0] price;
    logic [31:0] userref;
    logic [15:0] latency;
  } ouch_enter_t;

  //--------------------------------------------------------------------------
  // check_egress_frame: decode one captured frame and check every field that
  // has a fixed or structurally required value. Policy checks that need bench
  // state (quantity limit, UserRefNum order, latency window) stay in the bench.
  //
  // Returns the number of checks made; each failed one appends a line to errs.
  // A frame of the wrong length is reported once and not decoded further.
  //--------------------------------------------------------------------------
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

    n++;
    if (f.size() != EGRESS_LEN) begin
      errs.push_back($sformatf("length %0d bytes, expected %0d", f.size(), EGRESS_LEN));
      return n;
    end

    // Preamble, SFD
    n++;
    for (int i = 0; i < 7; i++)
      if (f[i] !== 8'h55) begin
        errs.push_back($sformatf("preamble byte %0d = %02h", i, f[i]));
        break;
      end
    n++;
    if (f[7] !== 8'hD5) errs.push_back($sformatf("SFD = %02h", f[7]));

    // Ethernet
    o.dst_mac = {f[8], f[9], f[10], f[11], f[12], f[13]};
    n++;
    if (o.dst_mac !== exp_dst_mac)
      errs.push_back($sformatf("dst MAC %012h, expected %012h", o.dst_mac, exp_dst_mac));
    n++;
    if ({f[14], f[15], f[16], f[17], f[18], f[19]} !== FPGA_MAC)
      errs.push_back("src MAC is not the FPGA's");
    n++;
    if ({f[20], f[21]} !== 16'h0800)
      errs.push_back($sformatf("EtherType %04h", {f[20], f[21]}));

    // IPv4
    n++;
    if (f[OFF_IP] !== 8'h45) errs.push_back($sformatf("IP version/IHL %02h", f[OFF_IP]));
    n++;
    if ({f[OFF_IP+2], f[OFF_IP+3]} !== 16'd77)
      errs.push_back($sformatf("IP total length %0d, expected 77", {f[OFF_IP+2], f[OFF_IP+3]}));
    n++;
    if (f[OFF_IP+6] !== 8'h40 || f[OFF_IP+7] !== 8'h00)
      errs.push_back("IP flags/fragment not DF/0");
    n++;
    if (f[OFF_IP+8] !== 8'd64) errs.push_back($sformatf("IP TTL %0d", f[OFF_IP+8]));
    n++;
    if (f[OFF_IP+9] !== 8'd17) errs.push_back($sformatf("IP protocol %0d", f[OFF_IP+9]));
    n++;
    if ({f[OFF_IP+12], f[OFF_IP+13], f[OFF_IP+14], f[OFF_IP+15]} !== FPGA_IP ||
        {f[OFF_IP+16], f[OFF_IP+17], f[OFF_IP+18], f[OFF_IP+19]} !== HOST_IP)
      errs.push_back("IP addresses are not FPGA -> host");
    // Header checksum: one's-complement sum of all ten words is 0xFFFF.
    n++;
    sum = 0;
    for (int i = 0; i < 20; i += 2) sum += {16'h0, f[OFF_IP+i], f[OFF_IP+i+1]};
    sum = (sum & 32'hFFFF) + (sum >> 16);
    sum = (sum & 32'hFFFF) + (sum >> 16);
    if (sum[15:0] !== 16'hFFFF)
      errs.push_back($sformatf("IP header checksum bad (sum %04h)", sum[15:0]));

    // UDP
    n++;
    if ({f[OFF_UDP], f[OFF_UDP+1]} !== FPGA_PORT || {f[OFF_UDP+2], f[OFF_UDP+3]} !== HOST_PORT)
      errs.push_back($sformatf("UDP ports %0d -> %0d", {f[OFF_UDP], f[OFF_UDP+1]},
                               {f[OFF_UDP+2], f[OFF_UDP+3]}));
    n++;
    if ({f[OFF_UDP+4], f[OFF_UDP+5]} !== 16'd57)
      errs.push_back($sformatf("UDP length %0d, expected 57", {f[OFF_UDP+4], f[OFF_UDP+5]}));
    n++;
    if ({f[OFF_UDP+6], f[OFF_UDP+7]} !== 16'h0000)
      errs.push_back("UDP checksum not 0 (tx_gen sends none)");

    // OUCH Enter Order
    o.userref = {f[OFF_OUCH+1], f[OFF_OUCH+2], f[OFF_OUCH+3], f[OFF_OUCH+4]};
    o.side    = f[OFF_OUCH+5];
    o.qty     = {f[OFF_OUCH+6], f[OFF_OUCH+7], f[OFF_OUCH+8], f[OFF_OUCH+9]};
    for (int i = 0; i < 8; i++) o.symbol = {o.symbol[55:0], f[OFF_OUCH+10+i]};
    for (int i = 0; i < 8; i++) o.price  = {o.price[55:0],  f[OFF_OUCH+18+i]};
    o.latency = {f[OFF_LAT], f[OFF_LAT+1]};

    n++;
    if (f[OFF_OUCH] !== 8'h4F) errs.push_back($sformatf("OUCH type %02h, expected 'O'", f[OFF_OUCH]));
    n++;
    if (o.side !== 8'h42 && o.side !== 8'h53)
      errs.push_back($sformatf("OUCH side %02h, expected 'B' or 'S'", o.side));
    n++;
    if (o.qty == 0) errs.push_back("OUCH quantity 0");
    n++;
    if (asset_of(o.symbol) < 0)
      errs.push_back($sformatf("OUCH symbol %016h is not a known ticker", o.symbol));
    n++;
    if (o.price[63:32] != 0 || o.price == 0)
      errs.push_back($sformatf("OUCH price %0d (zero, or above 32 bits)", o.price));
    n++;
    for (int i = 26; i <= 30; i++)
      if (f[OFF_OUCH+i] !== 8'h00) begin
        errs.push_back($sformatf("OUCH byte %0d (TIF..CrossType) = %02h", i, f[OFF_OUCH+i]));
        break;
      end
    n++;
    for (int i = 31; i <= 44; i++)
      if (f[OFF_OUCH+i] !== 8'h20) begin
        errs.push_back($sformatf("OUCH ClOrdID byte %0d = %02h, expected space", i, f[OFF_OUCH+i]));
        break;
      end
    n++;
    if ({f[OFF_OUCH+45], f[OFF_OUCH+46]} !== 16'h0000)
      errs.push_back("OUCH appendage length not 0");

    // FCS over the Ethernet header, payload and FCS itself.
    n++;
    crc = 32'hFFFF_FFFF;
    for (int i = OFF_ETH; i < EGRESS_LEN; i++) crc = crc32_byte(crc, f[i]);
    if (crc !== CRC32_RESIDUE)
      errs.push_back($sformatf("FCS residue %08h, expected %08h", crc, CRC32_RESIDUE));

    return n;
  endfunction

  //--------------------------------------------------------------------------
  // lat_tracker: latency bound per order, from the order's own frame.
  //
  // The trailer counts core ticks from the parser's stamp of the causing book
  // update to the order's accept by the TX Generator. An order made from a
  // message inside a multi-message frame waits in the gateway until the frame's
  // verdict, so its latency grows with the rest of its frame. An order that had
  // to wait for the TX Generator (valid at the gateway output while the
  // generator was not ready) also waits behind the order accepted before it.
  // The bound is
  //
  //   latency <= max(LAT_MAX,
  //                  ticks(stamp -> end of its frame at the RX pins) + LAT_END_C,
  //                  [it waited for the TX Generator]
  //                    ticks(stamp -> previous order's accept) + LAT_TX_SPAN)
  //
  // The bench feeds the tracker:
  //   frame(t_start, t_end)   every frame it sends: first preamble byte, end of
  //                           last byte, at the pins
  //   clk(valid, ready, now)  every core clock, from the gateway output
  //                           (dut.tx_tvalid, dut.trade_tready)
  // and calls check(latency) once per decoded egress frame, in order. The stamp
  // time is the accept time minus the latency, so a late order cannot move it.
  // The owning frame is the latest one that started at least LAT_OWN_START_NS
  // before the stamp (an update needs > 700 ns of its frame's bytes first).
  //
  // LAT_END_C covers the RX MAC, the CDC FIFO and the parser's verdict. The
  // largest value an order needed in unmutated runs (see report()) was 25, so
  // LAT_END_C = 27. LAT_TX_SPAN is the ticks the TX Generator needs from one
  // accept to the next (largest seen 208), so 210.
  //--------------------------------------------------------------------------
  localparam int      LAT_END_C        = 27;
  localparam int      LAT_TX_SPAN      = 210;
  localparam realtime LAT_OWN_START_NS = 400.0;

  class lat_tracker;
    realtime f_start[$];
    realtime f_end[$];
    realtime acc_t[$];
    int      acc_wait[$];
    int      wait_cnt = 0;
    realtime last_acc = -1.0;    // accept time of the previous checked order
    int      n_orders = 0;
    int      n_bound  = 0;       // orders not free-flowing (frame or TX term in use)
    int      need_max = -1000;   // largest LAT_END_C any order needed (no TX wait)
    int      span_max = -1000;   // largest LAT_TX_SPAN an order needed (TX wait)

    function void frame(realtime t_start, realtime t_end);
      f_start.push_back(t_start);
      f_end.push_back(t_end);
    endfunction

    function void clk(bit valid, bit ready, realtime now);
      if (valid && ready) begin
        acc_t.push_back(now);
        acc_wait.push_back(wait_cnt);
        wait_cnt = 0;
      end else if (valid) begin
        wait_cnt++;
      end
    endfunction

    // "" when the order is within its bound, else a message.
    function string check(int lat);
      realtime t_acc, t_st;
      int      w, i, ticks, since, chain, bound;
      bit      have_prev;
      if (acc_t.size() == 0) return "no accepted order for this egress frame";
      t_acc = acc_t.pop_front();
      w     = acc_wait.pop_front();
      t_st  = t_acc - real'(lat) * CORE_PERIOD_NS;
      for (i = f_start.size() - 1; i >= 0; i--)
        if (f_start[i] + LAT_OWN_START_NS <= t_st) break;
      if (i < 0) return $sformatf("no frame found for the order (latency %0d)", lat);
      ticks = int'($ceil((f_end[i] - t_st) / CORE_PERIOD_NS));
      have_prev = (w > 0 && last_acc >= 0.0);
      since     = have_prev ? int'($ceil((last_acc - t_st) / CORE_PERIOD_NS)) : 0;
      chain     = have_prev ? since + LAT_TX_SPAN : 0;
      last_acc  = t_acc;
      n_orders++;
      bound = (ticks + LAT_END_C > LAT_MAX) ? ticks + LAT_END_C : LAT_MAX;
      if (w == 0 && lat > LAT_MAX) begin
        n_bound++;
        if (lat - ticks > need_max) need_max = lat - ticks;
      end
      // Span needed by an order the frame term does not cover.
      if (have_prev && lat > bound) begin
        n_bound++;
        if (lat - since > span_max) span_max = lat - since;
      end
      if (chain > bound) bound = chain;
      if (lat > bound)
        return $sformatf("latency %0d above its bound %0d (stamp %0d ticks before frame end, tx wait %0d cycles)",
                         lat, bound, ticks, w);
      return "";
    endfunction

    function string report();
      return $sformatf("per-order latency: %0d orders not free-flowing; frame-end allowance needed %0d (LAT_END_C %0d), TX accept span needed %0d (LAT_TX_SPAN %0d)",
                       n_bound, need_max, LAT_END_C, span_max, LAT_TX_SPAN);
    endfunction
  endclass

endpackage
