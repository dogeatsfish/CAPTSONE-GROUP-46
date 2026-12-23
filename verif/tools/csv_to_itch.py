#!/usr/bin/env python3
"""
csv_to_itch.py -- turn the software team's MBO stream into wire-format Ethernet
frames the hardware can parse, plus a reference top-of-book to check against.

    python3 verif/tools/csv_to_itch.py --events 500 --out verif/build/replay/replay

Reads  : sw/data_pipeline/data/synthetic_mbo_stream.csv
Writes : <out>_frames.hex   one byte per line, all frames concatenated
         <out>_lens.hex     one frame length per line
         <out>_tob.hex      expected {bid_px, bid_qty, ask_px, ask_qty} after
                            each frame, as one 128-bit word per line
         <out>_meta.txt     human-readable summary

The .hex files are consumed by $readmemh in verif/tb/top/commontrader_replay_tb.sv,
which xsim reads with $readmemh.

The mapping decisions encoded here are documented in rtl/README.md (Wire format).
The two that are NOT settled are surfaced as command-line options rather than
buried, so changing them is a flag and not an edit:

  --symbols N     how many ITCH Stock Locates to spread events across, 1 to 5.
                  The CSV has no symbol column at all (TODO.md, "Symbol identity").
  --only-ticker S route EVERY event to one symbol's Stock Locate (e.g. MSFT)
                  instead of spreading them. The remaining books stay empty
                  and report a zero top-of-book, which is what the DUT does
                  too. This mirrors the live hardware path, where the C++
                  engine stamps protocol::DEFAULT_STOCK_LOCATE (1 == MSFT)
                  on every message it sends to the board.
  --price-scale   fixed-point multiplier, default 10^4 to match OUCH 5.0's
                  four implied decimal places (TODO.md, "Price range").
  --sw-compat     build the stream the way `make run ITCH_ADDR=192.168.0.1` sends it
                  (sw/engine/runner/src/online_simulation.cpp and
                  sw/engine/network/src/protocol.cpp): one ITCH message per
                  datagram, every message on Stock Locate 1 (MSFT,
                  protocol::DEFAULT_STOCK_LOCATE), the CSV order_id used as
                  the ITCH order reference unchanged, a MoldUDP64 session of
                  ten zero bytes, and a sequence number that starts at 1 and
                  goes up by one per datagram. Overrides --per-frame and
                  --only-ticker. Two things still differ from the board:
                  the ITCH timestamp field is 0 here (the parser ignores it),
                  and there is no pacing, because the replay bench sends
                  frames back to back.

Message types: the CSV carries A (add) and X (cancel). X becomes an ITCH Order
Cancel ('X') with the CSV size as the cancelled shares, which is what the SW
sends. The reference book applies it the way cut_through_parser.sv and the
order book do: the price level loses the cancelled shares (at most what the
order had left) and is removed when it reaches 0. Other orders at the same
price stay. A legacy C (whole-order cancel) row still becomes an ITCH Delete
('D'), which takes the order's remaining shares off its level.

The parser indexes its order table with the low 10 bits of the order
reference. If two live orders share those bits the DUT will disagree with this
model, so the script counts that case and warns about it.

Note that --symbols and --only-ticker change which books receive events, NOT how
many top-of-book words are emitted per frame. That is always one word for each
book of the chip, because commontrader_replay_tb.sv indexes
exp_tob[frame*NUM_ASSETS + asset]. A book without events stays at zero.

The reference book below is deliberately a PRICE-LEVEL book, matching
rtl/order_book/order_book_array.sv -- not a matching engine. It never crosses
trades. See rtl/README.md, "How the software side matches".
"""

import argparse
import csv
import math
import os
import sys

# ---------------------------------------------------------------------------
# Encapsulation constants. These must match what cut_through_parser.sv expects
# and what the integration testbench already uses.
# ---------------------------------------------------------------------------
SRC_IP   = 0xC0A80002          # 192.168.0.2 (host)
DST_IP   = 0xC0A80001          # 192.168.0.1 (FPGA)
SRC_PORT = 1234
DST_PORT = 50001               # parser's ITCH_UDP_PORT

DST_MAC = bytes([0xAA] * 6)
SRC_MAC = bytes([0xBB] * 6)
ETHERTYPE = bytes([0x08, 0x00])

NUM_LEVELS = 16                # must match ct_pkg::NUM_LEVELS
REF_ADDR_BITS = 10             # parser order table index (ct_pkg::REF_ADDR_W)

SW_STOCK_LOCATE = 1            # protocol::DEFAULT_STOCK_LOCATE (MSFT)
SW_SESSION = bytes(10)         # online_config.h session "" -> ten zero bytes
NUM_ASSETS = 5                 # books on the chip, the same as in ct_pkg.sv


def llround(x: float) -> int:
    """std::llround for the non-negative values used here (half away from 0).

    Python's round() rounds half to even, which can differ from the SW's
    price_to_wire()/qty_to_wire() by one tick on an exact .5.
    """
    return int(math.floor(x + 0.5))


# ---------------------------------------------------------------------------
# CRC-32 (IEEE 802.3, reflected) -- the same polynomial the RX/TX MACs use.
# ---------------------------------------------------------------------------
def crc32_8023(data: bytes) -> int:
    crc = 0xFFFFFFFF
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = (crc >> 1) ^ 0xEDB88320 if (crc & 1) else (crc >> 1)
    return (~crc) & 0xFFFFFFFF


def udp_checksum(src_ip, dst_ip, udp_datagram: bytes) -> int:
    """One's-complement sum over the IPv4 pseudo-header plus the datagram."""
    s = 0
    s += (src_ip >> 16) & 0xFFFF
    s += src_ip & 0xFFFF
    s += (dst_ip >> 16) & 0xFFFF
    s += dst_ip & 0xFFFF
    s += 17                                     # protocol = UDP
    s += len(udp_datagram)
    for i in range(0, len(udp_datagram), 2):
        hi = udp_datagram[i]
        lo = udp_datagram[i + 1] if i + 1 < len(udp_datagram) else 0
        s += (hi << 8) | lo
    while s >> 16:
        s = (s & 0xFFFF) + (s >> 16)
    c = (~s) & 0xFFFF
    return c if c != 0 else 0xFFFF               # RFC 768: 0 means "none"


# ---------------------------------------------------------------------------
# ITCH message builders. Field layouts are the ones cut_through_parser.sv
# decodes -- offsets are relative to the type byte.
# ---------------------------------------------------------------------------
def itch_add(locate, ref, side_char, shares, stock, price) -> bytes:
    m = bytearray()
    m += b"A"
    m += locate.to_bytes(2, "big")
    m += (0).to_bytes(2, "big")                  # tracking number
    m += (0).to_bytes(6, "big")                  # timestamp
    m += ref.to_bytes(8, "big")
    m += side_char.encode()
    m += shares.to_bytes(4, "big")
    m += stock.ljust(8).encode()[:8]             # alpha: left-justified, space pad
    m += price.to_bytes(4, "big")
    assert len(m) == 36, len(m)
    return bytes(m)


def itch_delete(locate, ref) -> bytes:
    m = bytearray()
    m += b"D"
    m += locate.to_bytes(2, "big")
    m += (0).to_bytes(2, "big")
    m += (0).to_bytes(6, "big")
    m += ref.to_bytes(8, "big")
    assert len(m) == 19, len(m)
    return bytes(m)


def itch_cancel(locate, ref, shares) -> bytes:
    """ITCH Order Cancel: same layout as protocol::to_itch() for ITCH_CANCEL."""
    m = bytearray()
    m += b"X"
    m += locate.to_bytes(2, "big")
    m += (0).to_bytes(2, "big")                  # tracking number
    m += (0).to_bytes(6, "big")                  # timestamp
    m += ref.to_bytes(8, "big")
    m += shares.to_bytes(4, "big")               # cancelled shares
    assert len(m) == 23, len(m)
    return bytes(m)


def build_frame(messages, seq=1, session=b" " * 10) -> bytes:
    """MoldUDP64 + UDP + IPv4 + Ethernet around a list of ITCH messages."""
    assert len(session) == 10, len(session)
    mold = bytearray()
    mold += session                              # session
    mold += seq.to_bytes(8, "big")               # sequence number of message 1
    mold += len(messages).to_bytes(2, "big")     # message count
    for m in messages:
        mold += len(m).to_bytes(2, "big")        # MoldUDP64 per-message length
        mold += m

    udp_len = 8 + len(mold)
    udp = bytearray()
    udp += SRC_PORT.to_bytes(2, "big")
    udp += DST_PORT.to_bytes(2, "big")
    udp += udp_len.to_bytes(2, "big")
    udp += (0).to_bytes(2, "big")                # checksum placeholder
    udp += mold
    ck = udp_checksum(SRC_IP, DST_IP, bytes(udp))
    udp[6:8] = ck.to_bytes(2, "big")

    total_len = 20 + len(udp)
    ip = bytearray()
    ip += bytes([0x45, 0x00])
    ip += total_len.to_bytes(2, "big")
    ip += (0).to_bytes(2, "big")                 # identification
    ip += (0x4000).to_bytes(2, "big")            # don't fragment
    ip += bytes([64, 17])                        # TTL, protocol
    ip += (0).to_bytes(2, "big")                 # header checksum (DUT ignores)
    ip += SRC_IP.to_bytes(4, "big")
    ip += DST_IP.to_bytes(4, "big")
    ip += udp

    body = DST_MAC + SRC_MAC + ETHERTYPE + bytes(ip)
    fcs = crc32_8023(body)
    return body + fcs.to_bytes(4, "little")      # FCS is transmitted LSB first


# ---------------------------------------------------------------------------
# Reference price-level book -- mirrors order_book_array.sv, not a matcher.
# ---------------------------------------------------------------------------
class RefBook:
    """One asset. levels[side] is a price-ordered list of [price, qty]."""

    def __init__(self):
        self.levels = {0: [], 1: []}             # 0 = bid, 1 = ask

    @staticmethod
    def _better(side, a, b):
        return a > b if side == 0 else a < b

    def add(self, side, price, qty):
        lv = self.levels[side]
        for e in lv:
            if e[0] == price:
                e[1] += qty
                return
        pos = len(lv)
        for i, e in enumerate(lv):
            if self._better(side, price, e[0]):
                pos = i
                break
        lv.insert(pos, [price, qty])
        del lv[NUM_LEVELS:]                      # tail eviction

    def reduce(self, side, price, qty):
        """Take qty off a level, as the book applies MSG_REDUCE. The level is
        removed at 0 or below. A price that is not in the book is ignored."""
        lv = self.levels[side]
        for i, e in enumerate(lv):
            if e[0] == price:
                e[1] -= qty
                if e[1] <= 0:
                    lv.pop(i)
                return

    def l1(self, side):
        lv = self.levels[side]
        return (lv[0][0], lv[0][1]) if lv else (0, 0)


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--csv", default="sw/data_pipeline/data/synthetic_mbo_stream.csv")
    ap.add_argument("--out", default="verif/build/replay/replay")
    ap.add_argument("--events", type=int, default=500,
                    help="MBO events to convert (0 = all)")
    ap.add_argument("--per-frame", type=int, default=8,
                    help="ITCH messages per Ethernet frame")
    ap.add_argument("--symbols", type=int, default=5,
                    help="ITCH Stock Locates to spread events across, 1 to 5 "
                         "(the CSV has no symbol column -- see TODO.md, Symbol identity)")
    ap.add_argument("--only-ticker", metavar="SYM", default=None,
                    help="route every event to this one ticker's Stock Locate "
                         "(e.g. MSFT, which is locate 1 and matches the live "
                         "FPGA test). Other books stay empty; the expected-ToB "
                         "stride is unchanged.")
    ap.add_argument("--price-scale", type=int, default=10000,
                    help="fixed-point multiplier (OUCH 5.0 uses 4 decimals)")
    ap.add_argument("--sw-compat", action="store_true",
                    help="match what `make run ITCH_ADDR=192.168.0.1` sends: 1 message per "
                         "datagram, locate 1, raw order ids, SW MoldUDP64 "
                         "session and sequence (see the module docstring)")
    args = ap.parse_args()

    if not 1 <= args.symbols <= NUM_ASSETS:
        sys.exit(f"ERROR: --symbols {args.symbols} is not from 1 to {NUM_ASSETS}, "
                 f"the number of books on the chip.")

    tickers = ["AAPL", "MSFT", "AMZN", "GOOG", "TSLA"]

    if args.sw_compat:
        args.per_frame = 1
        args.only_ticker = tickers[SW_STOCK_LOCATE]

    # --only-ticker pins every event to a single book. Resolve it up front so a
    # typo fails immediately rather than silently producing a spread stream.
    only_locate = None
    if args.only_ticker:
        sym = args.only_ticker.strip().upper()
        if sym not in tickers:
            sys.exit(f"ERROR: --only-ticker {sym} is not one of {', '.join(tickers)}")
        only_locate = tickers.index(sym)
        if only_locate >= args.symbols:
            sys.exit(f"ERROR: {sym} is Stock Locate {only_locate}, which is outside "
                     f"--symbols {args.symbols}. Raise --symbols to at least "
                     f"{only_locate + 1}.")
        routing = f"all events -> {sym} (locate {only_locate})"
    else:
        routing = f"spread across {args.symbols} locates (order_id % symbols)"

    if not os.path.exists(args.csv):
        sys.exit(f"ERROR: cannot find {args.csv}")

    # order_id -> [locate, side, price_hw, remaining_shares, ref] so an 'X' or
    # 'C' can be resolved.
    live = {}
    slot_owner = {}            # ref & table mask -> order_id holding that slot
    books = {i: RefBook() for i in range(NUM_ASSETS)}

    frames, lens, tobs = [], [], []
    pending = []
    n_add = n_cancel = n_cancel_full = n_del = n_skipped = n_overflow = 0
    n_alias = 0
    next_ref = 1
    seq = 1
    session = SW_SESSION if args.sw_compat else b" " * 10
    ref_mask = (1 << REF_ADDR_BITS) - 1

    def flush():
        nonlocal pending, seq
        if not pending:
            return
        f = build_frame(pending, seq=seq, session=session)
        if args.sw_compat:
            seq += len(pending)  # SW: itch_seq_num_ += 1 per single-message datagram
        frames.append(f)
        lens.append(len(f))
        # Expected top of book after this frame, for EVERY asset: one 128-bit
        # word each, emitted in asset order. The testbench walks
        # exp_tob[frame*NUM_ASSETS + asset], so all five books are checked
        # rather than just the one the last message happened to touch.
        for a in range(NUM_ASSETS):
            bp, bq = books[a].l1(0)
            ap_, aq = books[a].l1(1)
            tobs.append((bp, bq, ap_, aq))
        pending = []

    def retire(oid):
        ref = live.pop(oid)[4]
        if slot_owner.get(ref & ref_mask) == oid:
            del slot_owner[ref & ref_mask]

    with open(args.csv) as fh:
        rdr = csv.DictReader(fh)
        for i, row in enumerate(rdr):
            if args.events and i >= args.events:
                break

            mtype = row["message_type"]
            oid   = int(row["order_id"])
            side  = 0 if row["side"] == "B" else 1
            price = llround(float(row["price"]) * args.price_scale)
            size  = llround(float(row["size"]))

            if price >= (1 << 32) or price < 0:
                n_overflow += 1
                continue
            if size >= (1 << 32) or size <= 0:
                n_skipped += 1
                continue

            if mtype == "A":
                locate = only_locate if only_locate is not None else oid % args.symbols
                if args.sw_compat:
                    ref = oid                    # SW sends rec.order_id as-is
                else:
                    ref = next_ref
                    next_ref += 1
                if ref >= (1 << 64):
                    n_skipped += 1
                    continue
                slot = ref & ref_mask
                if slot in slot_owner and slot_owner[slot] in live:
                    n_alias += 1                 # DUT order table will alias
                slot_owner[slot] = oid
                live[oid] = [locate, side, price, size, ref]
                books[locate].add(side, price, size)
                stock = "" if args.sw_compat else tickers[locate % len(tickers)]
                pending.append(itch_add(locate, ref, row["side"], size, stock, price))
                n_add += 1
            elif mtype == "X":
                if oid not in live:
                    n_skipped += 1
                    continue
                locate, lside, lprice, lsize, ref = live[oid]
                rem = max(0, lsize - size)       # shares the order has left
                books[locate].reduce(lside, lprice, lsize - rem)  # parser: at most what was left
                if rem == 0:
                    retire(oid)
                    n_cancel_full += 1
                else:
                    live[oid][3] = rem
                pending.append(itch_cancel(locate, ref, size))
                n_cancel += 1
            elif mtype == "C":
                if oid not in live:
                    n_skipped += 1
                    continue
                locate, lside, lprice, lsize, ref = live[oid]
                books[locate].reduce(lside, lprice, lsize)
                retire(oid)
                # 'C' removes the whole order -> ITCH Delete.
                pending.append(itch_delete(locate, ref))
                n_del += 1
            else:
                n_skipped += 1
                continue

            if len(pending) >= args.per_frame:
                flush()

    flush()

    if n_alias:
        print(f"WARNING: {n_alias} add(s) reused a parser order-table slot "
              f"(low {REF_ADDR_BITS} bits of the ref) still held by a live "
              f"order; the DUT will not match the reference book.",
              file=sys.stderr)

    # ---- emit -------------------------------------------------------------
    os.makedirs(os.path.dirname(args.out) or ".", exist_ok=True)

    with open(f"{args.out}_frames.hex", "w") as fh:
        for f in frames:
            for b in f:
                fh.write(f"{b:02x}\n")

    with open(f"{args.out}_lens.hex", "w") as fh:
        for n in lens:
            fh.write(f"{n:04x}\n")

    with open(f"{args.out}_tob.hex", "w") as fh:
        for bp, bq, ap_, aq in tobs:
            fh.write(f"{bp:08x}{bq:08x}{ap_:08x}{aq:08x}\n")

    meta = (
        f"source          : {args.csv}\n"
        f"mode            : {'sw-compat' if args.sw_compat else 'default'}\n"
        f"events consumed : {n_add + n_cancel + n_del}\n"
        f"  ITCH Add      : {n_add}\n"
        f"  ITCH Cancel   : {n_cancel} ({n_cancel_full} to zero shares)\n"
        f"  ITCH Delete   : {n_del}\n"
        f"skipped         : {n_skipped}\n"
        f"ref slot alias  : {n_alias}\n"
        f"price overflow  : {n_overflow}\n"
        f"frames          : {len(frames)}\n"
        f"total bytes     : {sum(lens)}\n"
        f"messages/frame  : {args.per_frame}\n"
        f"symbols         : {args.symbols}\n"
        f"routing         : {routing}\n"
        f"price scale     : {args.price_scale}\n"
    )
    with open(f"{args.out}_meta.txt", "w") as fh:
        fh.write(meta)

    print(meta, end="")


if __name__ == "__main__":
    main()
