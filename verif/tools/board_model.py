#!/usr/bin/env python3
"""
board_model.py -- a fast software model of the chip's decision path

    python verif/tools/board_model.py <mbo.bin> <out_orders.txt> [--skip K] [--count N]
                                      [--max-gap-us G] [--scale S] [--verbose]

Gives the OUCH orders the board sends for the ITCH frames the software would send, in seconds
instead of the hours the board_mirror bench needs. It writes one line per order in the format
of verif/board_mirror/golden.txt (verif/tools/ouch_decode.cpp), after a few '#' header lines.
Records are selected as verif/tools/itch_dump.cpp does (--skip K records, then --count N, all
the rest if N is left out). A record whose type protocol::to_itch() does not know is not sent
but its time still counts towards the next gap.

What it models, with the RTL's own integer arithmetic and widths
  to_itch       price = llround(price * 10000) and size = llround(size) as 32-bit wire integers,
                stock locate 1, so every message goes to asset 1 (MSFT).
                (sw/engine/network/src/protocol.cpp)
  parser        Add and Cancel. The order table has 1024 entries indexed by the low 10 bits of
                the order reference with no collision check. A later Add on the same index
                overwrites the entry. A Cancel is cut to the shares left in the entry and
                an entry with no shares left is invalid. (rtl/parser/cut_through_parser.sv)
  order book    16 levels per side, best first, empty means quantity 0. An insert past the 16th
                level is forgotten, a Reduce at a price not in the book is a miss, 32-bit
                wrap on the sums. The alpha engine sees level 0 of each side.
                (rtl/order_book/order_book_array.sv)
  alpha engine  EMA mean reversion (STRATEGY_SEL 0), EMA_SHIFT 4, THRESHOLD 100, SKEW_SHIFT 0,
                LOT_SIZE 100, 34 bit signed work width. The inventory is added to the delta.
                A buy needs ask quantity and cash above 0, a sell needs bid quantity. The
                per-asset cooldown is RATE_LIMIT + 4 = 25004 core cycles between the book
                updates that trigger orders. An order the gateway drops still starts it.
                (rtl/alpha_engine/alpha_engine_core.sv)
  risk gateway  quantity above 10000 and price * quantity above 1,000,000 are dropped
                (the value check is the one that fires). A token bucket of 16 refills one token
                per 225,000 core cycles. An order takes a token, and one dropped by a check
                other than the rate limit gives it back. The kill switch and the blacklist are
                off in the build. (rtl/risk_gateway/pre_trade_risk_gateway.sv)
  portfolio     cash (starts 10,000,000) and the net position per asset, which the alpha engine
                reads. Only approved orders change them. (rtl/portfolio_state/portfolio_state.sv)
  OUCH fields   ref counts approved orders from 1, side B or S, quantity, symbol MSFT, price.
                (rtl/tx_gen/outbound_tx_generator.sv)
  chip time     The bench (verif/tb/top/commontrader_board_mirror_tb.sv) idles the capped gap
                after each frame, then keeps idling while the token bucket is empty or a
                cooldown runs, until the software gap is used up. Time is kept in ticks, 9 per
                RGMII cycle (8 ns) and 5 per core cycle (4.444 ns), so the 9 to 5 clock ratio is
                exact. The bucket refills on a free running counter that starts when the bench
                starts the replay. in= is the frame that carried the order, as in the bench.

What it leaves out
  Only ITCH Add and Cancel (what the software sends), one message per frame. Executed, Delete
  and Replace are not modelled. Bad frames, the kill switch, the blacklist, a full order queue
  and the pairs strategy are not modelled. The TX path is assumed free for every order, which
  holds because frames are at least 12 bytes apart and an order frame is shorter than an
  ITCH frame. Times inside a frame are fixed offsets to within a few cycles. A cooldown or
  token decision that falls within a few cycles of its limit could differ from the chip.
  The count of decisions that close is printed with --verbose.

How it was proven. It must produce the same orders as the chip, every line, including in=.
  1  60 records, against verif/board_mirror/golden.txt
  2  5,000 records, against the chip's decoded orders of one 30 minute bench run
  3  records 20684 to 22683, the market open, the burstiest part of the file
  Run them with verif/tools/board_mirror.py model-check after a bench run.

Re-prove it after any change to the RTL decision path. The files are
  rtl/parser/cut_through_parser.sv, rtl/order_book/order_book_array.sv,
  rtl/alpha_engine/alpha_engine_core.sv, rtl/risk_gateway/pre_trade_risk_gateway.sv,
  rtl/portfolio_state/portfolio_state.sv, rtl/tx_gen/outbound_tx_generator.sv,
  rtl/top/commontrader_top.sv (parameters) and rtl/common/ct_pkg.sv (sizes).
A change to sw/engine/network/src/protocol.cpp or the bench pacing needs it too.

Standard library only.
"""

import argparse
import math
import struct
import sys

# Sizes and parameters, from ct_pkg.sv and commontrader_top.sv
NUM_ASSETS = 5
NUM_LEVELS = 16
NUM_LIVE_ORDERS = 1024
INITIAL_CASH = 10_000_000
THRESHOLD = 100
EMA_SHIFT = 4
SKEW_SHIFT = 0
LOT_SIZE = 100
RATE_LIMIT = 25_000
MAX_QTY = 10_000
MAX_ORDER_VAL = 1_000_000
RATE_TOKENS = 16
RATE_PERIOD = 225_000  # core cycles per token
WORK_W = 34
TICKERS = ["AAPL", "MSFT", "AMZN", "GOOG", "TSLA"]
STOCK_LOCATE = 1

M32 = 0xFFFFFFFF

# Time, in ticks. 1 RGMII cycle is 9 ticks and 1 core cycle is 5 ticks.
RG = 9
CO = 5
COOLDOWN_GAP = (RATE_LIMIT + 4) * CO  # least gap between two orders of an asset
COOLDOWN_END = (RATE_LIMIT + 3) * CO  # from an order's book update until the flag is high

# Fixed offsets, in cycles
ENCAP_BYTES = 8 + 14 + 20 + 8 + 20 + 2  # preamble, Ethernet, IP, UDP, MoldUDP64 header and length
RX_DELAY = 6                            # core cycles, RX MAC and CDC FIFO
BOOK_DELAY = 11                         # core cycles, book accept to the strobe
PARSE_ADD, PARSE_CANCEL = 2, 5          # core cycles, last byte to the book update
ORDER_DELAY = 5                         # core cycles, strobe to the gateway input
BUCKET_DELAY = 2                        # core cycles, refill tick to the bucket


def llround(x):
    return int(math.floor(x + 0.5)) if x >= 0 else -int(math.floor(-x + 0.5))


def sx(v, bits):
    """Wrap to a signed value of the given width."""
    v &= (1 << bits) - 1
    return v - (1 << bits) if v >> (bits - 1) else v


class Book:
    """The order book of one asset, 16 levels per side as [price, quantity]."""

    def __init__(self):
        self.side = [[[0, 0] for _ in range(NUM_LEVELS)] for _ in range(2)]  # 0 bid, 1 ask

    def top(self, s):
        return tuple(self.side[s][0])

    def update(self, s, price, qty, is_add):
        lv = self.side[s]
        is_bid = (s == 0)
        target = None
        tmatch = False
        will_empty = False
        for i in range(NUM_LEVELS):
            p, q = lv[i]
            match = q != 0 and p == price
            if match and q <= qty:
                will_empty = True
            if target is None:
                better = price > p if is_bid else price < p
                if match or q == 0 or better:
                    target = i
                    tmatch = match
        if target is None:
            return
        if is_add:
            if tmatch:
                lv[target] = [price, (lv[target][1] + qty) & M32]
            else:
                for i in range(NUM_LEVELS - 1, target, -1):
                    lv[i] = list(lv[i - 1])
                lv[target] = [price, qty]
        else:
            if not tmatch:
                return  # miss
            if will_empty:
                for i in range(target, NUM_LEVELS - 1):
                    lv[i] = list(lv[i + 1])
                lv[NUM_LEVELS - 1] = [0, 0]
            else:
                lv[target] = [price, (lv[target][1] - qty) & M32]


class Chip:
    def __init__(self):
        self.books = [Book() for _ in range(NUM_ASSETS)]
        self.table = {}  # order table, index -> [symbol, side, price, shares]
        self.ema_avg = [0] * NUM_ASSETS
        self.ema_primed = [False] * NUM_ASSETS
        self.cd_last = [None] * NUM_ASSETS  # strobe time of the asset's last order, in ticks
        self.cash = INITIAL_CASH
        self.pos = [0] * NUM_ASSETS
        self.bucket = RATE_TOKENS
        self.bucket_t = 0
        self.user_ref = 1
        self.close_calls = 0   # decisions within a few cycles of a limit
        self.rate_drops = 0
        self.cd_blocks = 0
        self.value_drops = 0

    # Token bucket, refilled by ticks at k * RATE_PERIOD core cycles from the start
    def _ticks_before(self, t):
        return max(0, (t - BUCKET_DELAY * CO) // (RATE_PERIOD * CO))

    def bucket_at(self, t):
        n = self._ticks_before(t) - self._ticks_before(self.bucket_t)
        if n > 0:
            self.bucket = min(RATE_TOKENS, self.bucket + n)
        self.bucket_t = t
        return self.bucket

    def next_refill(self, t):
        return (self._ticks_before(t) + 1) * RATE_PERIOD * CO + BUCKET_DELAY * CO

    # One ITCH message into the parser and the book. Returns the asset whose top changed or None.
    def message(self, typ, ref, side, shares, price):
        idx = ref & (NUM_LIVE_ORDERS - 1)
        if typ == 'A':
            sym = STOCK_LOCATE & 0xFF
            s = 0 if side == 'B' else 1
            self.table[idx] = [sym, s, price, shares]
            upd = (sym, s, price, shares, True)
        else:
            e = self.table.get(idx)
            if e is None or e[3] == 0:
                return None
            sym, s, price, have = e
            if have > shares:
                cut = shares
                e[3] = have - shares
            else:
                cut = have
                e[3] = 0
            upd = (sym, s, price, cut, False)
        sym, s, price, qty, is_add = upd
        if sym >= NUM_ASSETS:
            return None
        book = self.books[sym]
        before = book.top(s)
        book.update(s, price, qty, is_add)
        return sym if book.top(s) != before else None

    # The alpha engine, from the strobe of a top change. Returns (side, price, qty) or None.
    def alpha(self, asset, strobe):
        b = self.books[asset]
        bid_p, bid_q = b.top(0)
        ask_p, ask_q = b.top(1)
        mid = ((bid_p + ask_p) & ((1 << WORK_W) - 1)) >> 1
        delta = sx((bid_p + ask_p - 2 * self.ema_avg[asset]) >> 1, WORK_W)
        raw = sx(delta + (sx(self.pos[asset], 32) >> SKEW_SHIFT), WORK_W)
        signal = raw if self.ema_primed[asset] else 0
        has_cash = self.cash > 0
        last = self.cd_last[asset]
        cd_ok = last is None or strobe - last >= COOLDOWN_GAP
        if last is not None and abs(strobe - last - COOLDOWN_GAP) <= 20 * CO:
            self.close_calls += 1
        if not self.ema_primed[asset]:
            self.ema_avg[asset] = mid
            self.ema_primed[asset] = True
        else:
            self.ema_avg[asset] = sx(self.ema_avg[asset] + (delta >> EMA_SHIFT), WORK_W)
        do_buy = signal < -THRESHOLD
        do_sell = signal > THRESHOLD
        if do_buy:
            issue = ask_q != 0 and has_cash
            qty = min(ask_q, LOT_SIZE)
            price = ask_p
            side = 'B'
        elif do_sell:
            issue = bid_q != 0
            qty = min(bid_q, LOT_SIZE)
            price = bid_p
            side = 'S'
        else:
            return None
        if not issue:
            return None
        if not cd_ok:
            self.cd_blocks += 1
            return None
        self.cd_last[asset] = strobe
        return side, price, qty

    # The risk gateway and the portfolio. Returns the OUCH order or None when it is dropped.
    def gateway(self, asset, order, t):
        side, price, qty = order
        if self.bucket_at(t) == 0:
            self.rate_drops += 1
            return None
        self.bucket -= 1
        if qty > MAX_QTY or price * qty > MAX_ORDER_VAL:
            self.bucket = min(RATE_TOKENS, self.bucket + 1)
            self.value_drops += 1
            return None
        ref = self.user_ref
        self.user_ref += 1
        val = price * qty
        if side == 'B':
            self.cash = sx(self.cash - val, 64)
            self.pos[asset] = sx(self.pos[asset] + qty, 32)
        else:
            self.cash = sx(self.cash + val, 64)
            self.pos[asset] = sx(self.pos[asset] - qty, 32)
        return ref, side, qty, TICKERS[asset], price

    def cooldown_end(self):
        ends = [last + COOLDOWN_END for last in self.cd_last if last is not None]
        return max(ends) if ends else 0


def read_records(path, skip, count):
    recs = []
    idx = 0
    with open(path, 'rb') as f:
        while count is None or len(recs) < count:
            raw = f.read(34)
            if len(raw) < 34:
                break
            if idx >= skip:
                recs.append(struct.unpack('<QcQcdd', raw))
            idx += 1
    return recs


def run(recs, max_gap_us, scale, verbose):
    chip = Chip()
    max_gap_cyc = llround(max_gap_us * 1000.0 / 8.0)
    out = []
    t_end = 0
    pending_ns = 0.0
    have_prev = False
    prev_ts = 0
    frame = 0
    stretched = 0
    for ts, mtype, oid, side, price, size in recs:
        if have_prev and ts > prev_ts and scale > 0.0:
            pending_ns += float(ts - prev_ts) * scale
        prev_ts = ts
        have_prev = True
        mtype = mtype.decode('latin1')
        side = side.decode('latin1')
        if mtype not in ('A', 'X'):
            continue
        wire_qty = llround(size) & M32
        wire_px = llround(price * 10000.0) & M32 if mtype == 'A' else 0
        msg_len = 36 if mtype == 'A' else 23
        flen = 14 + 20 + 8 + 20 + 2 + msg_len + 4

        sw_cyc = pending_ns / 8.0
        sw_gap = 0xFFFFFFFF if sw_cyc >= 4294967295.0 else llround(sw_cyc)
        gap = max(sw_gap, 12)
        if gap > max_gap_cyc:
            gap = max_gap_cyc
        pending_ns = 0.0

        # The bench idles the capped gap, then while the bucket is empty or a cooldown runs
        t_gap = t_end + gap * RG
        waited = gap
        if waited < sw_gap:
            release = t_gap
            if chip.bucket_at(t_gap) == 0:
                release = max(release, chip.next_refill(t_gap))
            release = max(release, chip.cooldown_end())
            extra = -((t_gap - release) // RG)  # ceil((release - t_gap) / RG)
            waited = min(sw_gap, gap + extra)
            if waited > gap:
                stretched += 1
        t_send = t_end + waited * RG
        t_end = t_send + (flen - 4 + 8 + 1) * RG

        asset = chip.message(mtype, oid & 0xFFFFFFFFFFFFFFFF, side, wire_qty, wire_px)
        if asset is not None:
            msg_end = ENCAP_BYTES + msg_len
            parse = PARSE_ADD if mtype == 'A' else PARSE_CANCEL
            strobe = t_send + (msg_end + 1) * RG + (RX_DELAY + parse + BOOK_DELAY) * CO
            order = chip.alpha(asset, strobe)
            if order is not None:
                res = chip.gateway(asset, order, strobe + ORDER_DELAY * CO)
                if res is not None:
                    ref, s, q, sym, px = res
                    out.append("in=%d O ref=%d side=%s qty=%d sym=%s px=%d.%04d"
                               % (frame, ref, s, q, sym, px // 10000, px % 10000))
        frame += 1
    return out, frame, chip, stretched


def main():
    ap = argparse.ArgumentParser(description="software model of the chip's decision path")
    ap.add_argument('mbo')
    ap.add_argument('out')
    ap.add_argument('--skip', type=int, default=0)
    ap.add_argument('--count', type=int, default=None)
    ap.add_argument('--max-gap-us', type=float, default=50.0)
    ap.add_argument('--scale', type=float, default=1.0)
    ap.add_argument('--verbose', action='store_true')
    a = ap.parse_args()

    recs = read_records(a.mbo, a.skip, a.count)
    if not recs:
        sys.stderr.write("no records read from %s\n" % a.mbo)
        return 1
    out, frames, chip, stretched = run(recs, a.max_gap_us, a.scale, a.verbose)
    with open(a.out, 'w', newline='\n') as f:
        f.write("# board_model: OUCH orders of the software model of the chip\n")
        f.write("# (verif/tools/board_model.py), same format as verif/board_mirror/golden.txt\n")
        f.write("# in=<index of the frame that carried the order>\n")
        for line in out:
            f.write(line + "\n")
    sys.stderr.write("board_model: %d records, %d frames, %d orders\n" % (len(recs), frames, len(out)))
    if a.verbose:
        sys.stderr.write("  gaps stretched %d, cooldown blocks %d, rate drops %d, value drops %d,"
                         " close cooldown decisions %d\n"
                         % (stretched, chip.cd_blocks, chip.rate_drops, chip.value_drops,
                            chip.close_calls))
        sys.stderr.write("  final cash %d, positions %s, bucket %d\n"
                         % (chip.cash, chip.pos, chip.bucket))
    return 0


if __name__ == '__main__':
    sys.exit(main())
