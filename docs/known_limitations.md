# Known Limitations

Defects and design gaps that are **understood and measured**. Each entry records
what it is, how it was found, what it costs, and what fixing it would take — or,
for a resolved entry, how it was fixed.

Anything in this file is pinned by a testbench check so it cannot be forgotten. A
resolved entry keeps its check as a permanent regression guard (e.g. L1's `C1`,
which now passes and fails again if the defect ever returns).

---

## L1 — TX CDC FIFO overflow (RESOLVED)

**Status: FIXED.** Was **high severity** — silently truncated Ethernet frames on
the wire. The write-side start gate described below eliminates it; the pinning
check `commontrader_crv_tb` **C1** now passes and stands as a regression guard.

### What it was

Found by `tb/top/commontrader_crv_tb.sv` (constrained-random integration bench),
reproducible on 3 of 4 seeds:

```
TX FIFO OVERFLOW  byte_idx=51  wbin=78  rbin=206  occ=128  macstate=2
[FAIL] egress frame 7 length 78, expected 103
```

The FIFO went genuinely full (128/128) while the TX Generator was at byte 51 of a
77-byte packet; the bytes written during the overflow were lost and the TX MAC
emitted a truncated frame. Seen with two approved orders only **444 ns apart** —
ordinary Phase A traffic, not an artificial burst.

### Root cause

The backpressure boundary was in the wrong place — the TX Generator's ready
reflected only its own serialiser state, not whether the FIFO could absorb another
frame:

```systemverilog
assign s_axis_trade_tready = (state == IDLE);   // says nothing about FIFO room
```

| | Duration |
|---|---|
| TX Gen serialises one packet | 308 ns (77 B @ 250 MHz) |
| A full Ethernet frame occupies the wire | 920 ns (115 byte-times @ 125 MHz) |

The generator produces frames roughly **3× faster** than the wire carries them, so
two approved orders spaced anywhere in the **308–920 ns** window were both
accepted, both serialised, and the second overran the FIFO. A bigger FIFO cannot
fix this: at a 3× production/drain ratio any finite depth overflows and depth only
widens the window. (The original "peak ≈ 61 B → 128 is ample" sizing was correct
for *one frame in isolation*, not for two overlapping orders.)

### The fix (applied)

Move the backpressure boundary to the FIFO and make the crossing lossless with a
**start gate**: the generator refuses to *begin* a frame it cannot fully fit,
instead of overrunning mid-frame.

1. `rtl/ip/cdc_fifo/cdc_fifo.sv` + `axis_cdc_fifo.sv` — new `ALMOST_FULL_THRESH`
   parameter and `s_axis_almost_full` output. Write-domain occupancy is derived by
   converting the synchronised Gray read pointer back to binary
   (`wbin − gray2bin(wq2_rgray)`); because that pointer lags, occupancy is
   over-estimated and the flag is conservative (asserts early, never optimistic).
2. `rtl/tx_gen/outbound_tx_generator.sv` — new `fifo_has_room` input; the FSM
   accepts a trade only while it is high, and
   `assign s_axis_trade_tready = (state == IDLE) && fifo_has_room;`.
3. `rtl/top/commontrader_top.sv` — the TX FIFO is instanced with
   `ALMOST_FULL_THRESH = TX_FRAME_BYTES (77)`, and its `s_axis_almost_full` drives
   the generator's `fifo_has_room` (inverted). The 128-deep FIFO is kept: the gate
   needs depth ≥ one frame, and 128 is the smallest power of two ≥ 77.

The generator now paces itself to the wire; orders it cannot send are dropped
**cleanly** at the gateway and counted by `order_drop_count` (the ceiling in L4) —
never truncated mid-frame. Because the drop stays at that lossy boundary, no
back-pressure propagates into the cut-through ingress path.

### Verification

- `axis_cdc_fifo_tb` **T7** — `almost_full` asserts exactly below the free-entry
  threshold and clears on drain.
- `outbound_tx_generator_tb` **T3** — the generator stalls while there is no room
  (no bytes emitted) and resumes the instant room appears.
- `commontrader_crv_tb` **C1** — no overflow across seeds 1–20 (previously failed
  on seeds 1 and 3); **C2** still confirms the clean drop path fires. Reproduce
  with `./sim/regression_crv.sh`.

### Pinned by

`commontrader_crv_tb`, check **C1** — now a hard invariant that passes, and fails
again the moment an overflow reappears.

---

## L2 — Sustained order rate is ~1000/s, not the wire ceiling

**Severity: documentation.** No malfunction; the throughput figure quoted in the
design report would be wrong by three orders of magnitude.

### Evidence

`rtl/risk_gateway/pre_trade_risk_gateway.sv` adds **one** token per
`RATE_PERIOD`:

```systemverilog
parameter int RATE_TOKENS = 16,          // bucket depth
parameter int RATE_PERIOD = 250_000      // 1 ms @ 250 MHz
...
tokens_to_add = refill_pulse + refund_pulse;   // refill_pulse is 1 cycle in 250_000
```

| Limit | Rate |
|---|---|
| Token bucket, sustained | **1,000 orders/s** |
| Token bucket, burst | 16 |
| 1 Gbps Ethernet wire ceiling | 1,090,000 orders/s |
| TX Generator serialiser | 3,250,000 orders/s |

Confirmed empirically: the CRV bench produces only 12–16 orders in a 323 µs run
before the bucket empties, and no amount of additional stimulus raises it.

### Consequence

**The Risk Gateway, not the network, is the throughput bottleneck** — by a factor
of about 1,090. Any claim that the platform sustains ~1 M orders/s is describing
the wire, not the system.

It also means L1's drop path cannot be provoked by sustained load: the rate
limiter throttles long before the TX Generator becomes the constraint. The drops
that *are* observed come from ordinary traffic where two orders happen to land
inside one serialisation window.

### Resolved: 1 token/ms is intended

The Detailed Design Report confirms it: the FastAPI/logging subsystem is sized
for **exactly 1000 orders/s** (4000 audit records/s), so the token bucket (1
token per 1 ms = 1000/s sustained) is a deliberate design point, not an
oversight. No change needed. Anyone quoting the ~1.09 M/s wire ceiling as the
system's order rate is still wrong — the binding limit is this rate limiter.

---

## L3 — Two of the six risk checks are not implemented

`pre_trade_risk_gateway.sv` declares `viol_crc` and `viol_blacklist` but drives
neither; both bits are hardwired to `1'b0` in the violations vector. Four of the
six required checks are live (quantity, order value, rate limit, kill switch).

The parser's `r_valid` checksum output is correspondingly left unconnected at the
top level, and `rx_error` is wired through a proper CDC synchroniser but has no
effect.

**Pinned by** `commontrader_top_tb`, check **T9** — which proves `rx_error`
reaches the core domain and then asserts the order is *still emitted*. When
`viol_crc` is enabled, T9 fails and its expectation is what needs flipping.

Note that even once implemented, cut-through forwarding means a trade derived
from an early message in a packet can leave before the end-of-packet CRC is
known. Closing that hole entirely would require holding trades until packet end,
costing ~5.9 µs and contradicting FS-1.

---

## L4 — Approved orders can be dropped without backpressure

The Risk Gateway has no `tready` input and the Alpha Engine fires on every
qualifying `tob_updated`, so an approved trade arriving while `trade_tready` is
low is lost. Since the L1 fix, `trade_tready` is low both while the TX Generator
is serialising a frame **and** while the TX CDC FIFO cannot hold another one, so
the generator paces itself to the wire and the excess is dropped here.

This is a real ceiling rather than a bug to paper over — see L2 for why the
binding constraint is actually the rate limiter. Losses are counted by
`order_drop_count` at the top level so they are observable rather than silent.
This is exactly the clean drop L1's fix relies on: pressure stops at this lossy
boundary and never reaches the cut-through ingress path.

**Pinned by** `commontrader_crv_tb`, check **C2**, which asserts the drop path is
actually exercised (3–6 drops per run).

---

## L5 — ITCH Replace (`U`) loses its new order at system level

**Severity: high once the feed sends Replace.** The in-house simulator sends only
`A` and `X` today, so the board demo does not hit it.

### What happens

`cut_through_parser.sv` turns a Replace into two book updates on **consecutive
cycles**: `R_EMIT1` emits a DELETE of the old price level, and `R_EMIT2` emits an
ADD of the new one on the next cycle. `order_book_array.sv` only accepts an update
in `IDLE` and holds `s_axis_tready` at 1, so the ADD arrives while the book is in
`LOAD` and is dropped without any error. The parser has already written the new
reference into its order table, so later Execute/Cancel/Delete messages for that
order resolve to a level the book never received.

Result: after a Replace, the old level is gone and the new level never appears.
Reproduced through the whole chip: Add 100 @ 2000 on asset 0, then Replace to
77 @ 2350. The best bid reads `0 × 0` afterwards instead of `2350 × 77`.

`cut_through_parser_tb` P2 passes because it drives the parser alone and records
both beats. Nothing downstream was checked.

### Fixing it

Either the parser waits for the book to return to `IDLE` before `R_EMIT2` (the
book is busy for 7 cycles, and Replace is 35 bytes, so the 21-cycle message budget
still holds), or the book gets a one-entry skid buffer. Both touch timing-critical
cones and need a synth run.

### Pinned by

`commontrader_crv_tb` with `+REPLACE_PCT=<weight>`. It is off by default so the
regression stays green. Any non-zero weight fails P1 on the current RTL.

---

## L6 — Modify or delete of a price that is not in the book corrupts a live level

**Severity: medium.** It needs a book deeper than 16 levels, or two orders at one
price. The current feed keeps at most two live orders, so the board demo does
not hit it.

### What happens

`order_book_array.sv` searches for "first exact price match, else the first level
the new price out-ranks". For an ADD that is the insertion point. MODIFY and
DELETE use the same search and treat that insertion point as the hit, so if the
price is not in the book:

- MODIFY overwrites the price and quantity of whatever level sits at the
  insertion point;
- DELETE removes that level and shifts the rest up.

The parser emits MODIFY/DELETE for any order its reference table still holds, and
it does not know about the book's depth. Two real cases reach this:

1. **Evicted orders.** An order is pushed past level 16 by better prices, so the
   book drops its level. When that order is later executed or cancelled, the
   parser still emits the update and a live level gets clobbered.
2. **Aggregated levels.** Two orders at one price share a level. Execute/Cancel
   send the order's remaining shares as an *absolute* level quantity (parser
   header, LEVEL SEMANTICS), which overwrites the other order's share. Deleting
   one of the two orders removes the whole level.

### Fixing it

For case 1, MODIFY/DELETE with no exact match should do nothing. That is a
qualifier on the existing `cmp_exact` path. Case 2 needs per-level order counts
or order-level storage, which is a bigger change.

### Pinned by

`commontrader_crv_tb` with `+STALE_REFS=1`. The bench then also targets orders
whose level was evicted, and the model expects a no-op, so the run fails on the
current RTL. The default bench never targets those orders and never puts two
orders on one price. `order_book_crv_tb` likewise only modifies or deletes live
prices.

---

## L7 — Risk Gateway token bucket breaks at `RATE_TOKENS` ≥ 32

**Severity: low at the board default (16), but it silently invalidates any test
that raises the depth.**

### What happens

In `pre_trade_risk_gateway.sv`, `token_bucket` is sized from `RATE_TOKENS`, but
the update arithmetic is fixed-width: `next_bucket` is 7-bit signed, the cap is
compared as `7'(RATE_TOKENS)`, and the result is written back as
`next_bucket[4:0]`. Five bits hold at most 31.

Measured in a gateway-only sim: 2,000 orders, one every 4 cycles (8,000 cycles),
with two refill settings:

| `RATE_TOKENS` | Approved, no refill in the window | Approved, `RATE_PERIOD` = 100 (80 refills) | Correct result with refills |
|---|---|---|---|
| 16 | 16 | 96 | 96 |
| 29 | 29 | 109 | 109 |
| 31 | 31 | 111 | 111 |
| 32 | 0 | 80 | 112 |
| 64 | 0 | 80 | 144 |
| 1000 | 0 | 1,977 | 1,080 |

Up to 31 the bucket is exact. At 32 and above the result depends on the low bits
of `RATE_TOKENS`: 32 and 64 lose the whole burst allowance and pass only one
order per refill, and 1000 passes nothing without refills but almost everything
with frequent ones. The cap compare reads `7'(1000)` = −24, so any refill
saturates the bucket back to 1000.

`commontrader_replay_tb` sets `RISK_RATE_TOKENS(1000)` with `RISK_RATE_PERIOD(25_000)`
(one refill per ~111 µs) to switch the limiter off. In practice it does not
switch it off, and the bench's order count depends on where the refills fall.

### Fixing it

Size `next_bucket` and the write-back from `$clog2(RATE_TOKENS)`, or add an
elaboration-time assertion that `RATE_TOKENS <= 31`. The arithmetic sits in a
cone that has been on the timing report before (see the ROUND 11 note in the
gateway), so widen it only as far as needed.

### Pinned by

Not pinned by a regression check yet. A `risk_gateway_tb` case with
`RATE_TOKENS = 32` would fail today.
