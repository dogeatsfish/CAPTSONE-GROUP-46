# Hardware Reference

What the FPGA design does, what it expects on the wire, and the board facts it
depends on. Open problems and planned work are in [`../TODO.md`](../TODO.md);
running it on the board is [`setup/README.md`](../setup/README.md).

## The data path

```
  RGMII in (from PHY)                                                RGMII out
       |                                                                 ^
 ======|============ rgmii_rx_clk, 125 MHz (from the PHY) ===============|=====
       v                                                                 |
   rx_mac_core                                                   tx_mac_core
   (strip preamble/L2, CRC check,                            (L2 header, FCS)
    drop non-IPv4; bad-frame bit                                     ^
    on a frame's last byte)                                          |
       |                                                             |
   [ RX CDC FIFO, 32 x 9 bit + tlast ]                    [ TX CDC FIFO, 128 ]
 ======|============ core_clk, 225 MHz (MMCM) ===========================|=====
       v                                                             |
   cut_through_parser - frame_open/good/bad -> pre_trade_risk_gateway    |
   (IPv4/UDP:50001 filter,                    (6 checks, 8-entry         |
    MoldUDP64 + ITCH decode,                   order queue)              |
    order ref table)                                  |                  |
       | book update (valid/ready)                    v                  |
       v                                     outbound_tx_generator ------+
   order_book_array --- top of book --> alpha_engine_core  (IPv4/UDP/OUCH 'O')
   (5 assets x 2 sides x 16 levels)     (EMA mean reversion or pair spread)
                                               |
                                        portfolio_state (cash, positions;
                                         sees only orders the TX generator takes)

 board_clk, 200 MHz (oscillator): reset sequencing, link watchdog, IDELAYCTRL
```

One market-data packet flows top-left to bottom, and an approved order flows
back out on the right. Each block's header comment in `rtl/` explains its
internals. Two things are worth knowing up front:

- **Cut-through.** The parser emits a book update as soon as each ITCH message
  ends, before the packet's checksum is known. The MAC marks a frame with a bad
  CRC or RXER by setting the bad-frame bit on its last byte. The parser raises
  `frame_open` when a packet passes its filter, and pulses `frame_good` or
  `frame_bad` after the frame's last update has been taken (bad = MAC error bit
  or bad UDP checksum). The risk gateway holds orders that arrive while a frame
  is open: `frame_good` releases them, `frame_bad` drops them (and any late
  order from that frame) and refunds their rate-limit tokens. Not fixed, by
  design: the book has already applied a bad frame's updates.
- **No back-pressure on ingress.** The PHY can't be paused, so nothing in the
  RX path stalls. Orders wait in the gateway's 8-entry queue until the TX
  generator is ready. If the queue is full the new order is dropped (counted
  in `order_drop_count`) and LED3 flashes. The kill switch empties the queue.
- **Two rate limits.** The alpha engine keeps a per-asset cooldown counter
  (`RATE_LIMIT` cycles, default 25,000 = 111 µs): the next order for an asset
  needs its trigger at least `RATE_LIMIT + 4` cycles after the previous issued
  one. The gateway's token bucket holds `RATE_TOKENS` (any value ≥ 1) and gets
  one token back every `RATE_PERIOD` cycles (default `CORE_CLK_HZ / 1000`).

Book update types (`ct_pkg::msg_type_e`). The book takes an update with a
`tvalid`/`tready` handshake; `tready` is high only when the book is idle.

| Type | Effect |
|---|---|
| `MSG_ADD` N | add N shares at a price; insert the level if it is new |
| `MSG_REDUCE` N | subtract N at an existing price; level removed at ≤ 0. A price not in the book does nothing and counts in `reduce_miss_count` |
| `MSG_DELETE` | reserved: never sent, ignored by the book |

Latency of the chip, measured by `integration` test T11 (lines prefixed
`[LAT]`, one Add per frame). Total: the last message byte on the RX pins to the
first preamble byte on the TX pins (STAC-T0 "actionable latency"). PHY and
cable are not included.

| Stage | Time | Core cycles |
|---|---|---|
| RX MAC holds 4 byte-times to strip the FCS | 32.0 ns | |
| RX MAC output | 12.0 ns | |
| RX CDC FIFO | 17.2–21.0 ns | |
| parser (FS-2 asked 1; restated as "Adds within 2 cycles") | 8.9 ns | 2 |
| order book (`book_busy` high for 8) | 44.4 ns | 10 |
| alpha engine (FS-7 limit) | 17.8 ns | 4 |
| risk gateway (nothing waiting) | 26.7 ns | 6 |
| TX generator | 8.9 ns | 2 |
| TX CDC FIFO | 24.3–28.2 ns | |
| TX MAC | 16.0 ns | |
| **Total** | **212.0 ns** | core logic 24 = 107 ns |

The parser's 2 cycles are for an Add. A message that names an order (`D`
4 cycles, `X`/`E` 5) takes longer; an unknown order emits nothing. The TX
generator builds one frame at a time (77 bytes).

## Board facts

| Item | Value |
|---|---|
| Board | Alinx AX7A200B |
| FPGA | `XC7A200T-2FBG484I` (Artix-7, speed −2, 1.0 V). Vivado part `xc7a200tfbg484-2` |
| Ethernet PHY | JL2121-N040I, RGMII-ID strap (2 ns internal delay both ways). MDIO not wired |
| Board clock | 200 MHz differential, R4/T4, bank 34 (`DIFF_SSTL15`) |
| I/O banks | 14, 15, 16 are 3.3 V (`LVCMOS33`). **34, 35 are 1.5 V** (DDR3): never `LVCMOS33` there |
| Unused | DDR3, GTP, SFP, HDMI, PCIe (PCIe reserved for Owen's register file) |

**The link must be 1 Gb/s.** The PHY's RX clock is the source of the core
clock. At 100 Mb/s it runs at 25 MHz, the MMCM can't lock, and the chip stays
in reset.

### Keys and LEDs

Keys read low when pressed. LED1-4 (carrier board) are active-low; the core
board's LED is active-high.

| Pin | Name | Does |
|---|---|---|
| F15 | RESET key | full restart: PHY reset, MMCM, both clock domains (5 ms debounce) |
| L19 | KEY1, kill | stops all trading (5 ms debounce). **Latched**: stays off until reset |
| L13 | LED1 | 1 Hz heartbeat: core clock running and out of reset |
| M13 | LED2 | lit while KEY1 is held |
| K14 | LED3 | 100 ms flash per order dropped because the gateway's order queue was full |
| K13 | LED4 | latches on if the TX FIFO ever overflows (should never happen) |
| W5 | core board LED | 100 ms flash per received frame with a bad CRC or PHY error, counted in `rx_bad_frame_count`, whether or not the parser accepts the frame |

### Reset and the link watchdog

All timed from the 200 MHz board clock (`clk_rst_gen.sv`):

```
RESET key --5 ms debounce--> PHY reset 10 ms --> wait for RX clock, stable 1 ms
   --> release MMCM --> lock --> release core domain --> release RX domain
```

If the RX clock stops (cable pulled) or the MMCM loses lock, both domains go
back into reset together and the sequence restarts from "wait for RX clock".
If lock doesn't come within 1 ms, it retries. So a replugged cable recovers on
its own, without the RESET key.

## Wire format

### Input: what the board accepts

```
Ethernet | IPv4 (20 B, no options) | UDP (8 B) | MoldUDP64 (20 B) | [MsgLen 2 B | ITCH msg] x count | FCS
 0x0800    protocol 17               dst 50001   session, seq, count   one or more
```

Anything else is dropped silently: other EtherTypes (ARP, IPv6), frames
shorter than 19 bytes, IPv4 with options, non-UDP, other ports. There's no MAC
or IP address check. Session and sequence number are ignored. The parser counts
bytes and doesn't search, so the offsets above are exact.

| ITCH | Length | Effect on the book |
|---|---|---|
| `A` Add Order | 36 B | `MSG_ADD` of the shares at the price |
| `X` Order Cancel | 23 B | `MSG_REDUCE` by min(N, order's remaining shares) |
| `E` Order Executed | 31 B | same as `X` |
| `D` Order Delete | 19 B | `MSG_REDUCE` by the order's remaining shares |
| `U` Order Replace | 35 B | `MSG_REDUCE` at the old price, then `MSG_ADD` at the new price once the book has taken the first |

- **Asset** = low byte of Stock Locate, 0–4 (5+ is dropped). Assets map to
  AAPL, MSFT, AMZN, GOOG, TSLA for outgoing orders.
- **Price** = uint32 with 4 implied decimals (`$12.34` → 123400); max $429,496.
  **Shares** = uint32.
- **Order references** index a 1024-entry table by their low 10 bits, with no
  collision check. Fine for the current feed (≤ 2 live orders).

### Output: one OUCH Enter Order per approved trade

95 bytes on the wire, from `00:0a:35:01:02:03` / 192.168.0.1:50000 to
`DST_MAC` / 192.168.0.2:50001:

```
 0   14  Ethernet  dst DST_MAC, src 00:0a:35:01:02:03, 0x0800
14   20  IPv4      len 77, DF, TTL 64, UDP, header checksum, ident +1 per frame
34    8  UDP       50000 -> 50001, len 57, checksum 0 (none)
42   47  OUCH 'O'  UserRefNum(4, from 1) Side('B'/'S') Qty(4) Symbol(8, ASCII)
                   Price(8, upper 4 zero) TIF..CrossType(5 x 0) ClOrdID(14 spaces) AppLen(2 = 0)
89    2  latency   uint16, core-clock ticks (4.444 ns) from book update to TX (FS-12)
91    4  FCS
```

All multi-byte fields are big-endian. The 2-byte latency trailer is inside the
UDP payload but outside the OUCH message: decode 47 bytes, then read the
trailer. Only type `O` exists; Cancel and Modify are not generated.

### How the software side matches

| | Software (`sw/engine`) | Status |
|---|---|---|
| ITCH out | `protocol::to_itch` + `to_moldudp64`, one message per datagram, to 192.168.0.1:50001 | matches |
| Cancels | ITCH `X` with the order's full size | matches (book removes the level) |
| OUCH in | UDP on 0.0.0.0:50001, `from_ouch` on the first 47 bytes | matches; latency trailer not read yet |
| Price | `llround(price × 10000)` | matches |
| Stock Locate | always 1 (MSFT) | **only one of five books is used** ([TODO.md](../TODO.md)) |
| Replies | SW sends a 25-byte reply per order back to 192.168.0.1:50000 | board drops it (wrong port); no OUCH ingress yet |

`sim/board_mirror` runs the software's own encoder and decoder against the RTL
([`sim/README.md`](../sim/README.md)), so a protocol change on either side
fails that bench.

The two sides also differ on purpose: the SW order book is a matching engine,
the RTL book only tracks price levels (compare best bid/ask only). The SW
strategy is a different algorithm from the RTL alpha engine, so don't expect
their order streams to agree.

## Timing

Last build (H4, 2026-12-08, RTL of commit `7d00b52`, reports in
`vivado/report_h4/`, gitignored): **all constraints met** at 225 MHz.

| Clock | Worst setup slack | Worst hold slack |
|---|---|---|
| core 225 MHz | +0.093 ns | +0.054 ns |
| RGMII RX 125 MHz | +0.469 ns | +0.054 ns |
| board 200 MHz | +1.204 ns | +0.121 ns |
| RGMII TX pins | +0.181 ns | +0.221 ns |

Uses 10,634 LUTs (7.9 %), 18,398 flip-flops (6.8 %), 3.5 block RAM tiles
(1 %) and 8 DSPs (1 %). CDC: no Critical (79 CDC-1 and 14 CDC-7 endpoints
waived, each with its reason in the constraint file). Methodology warning
PDRC-190 x6 (TX FIFO pointer
synchroniser flops not in one slice): noted, not fixed. The warnings of a
build have not been reviewed ([TODO.md](../TODO.md), "Code coverage, lint and
tool warnings").

- **Why 225 and not 250 MHz.** The spec says 250 MHz. Nineteen rounds of
  pipelining in Jul 2026 got the design to about 216–234 MHz, where results
  were dominated by placement luck (the same path moved 0.49 ns between runs
  with no RTL change). The MMCM was set to 225 MHz; one timestamp tick is
  4.444 ns, still within FS-5 (≤ 5 ns).
- **The margin is thin, and nobody is chasing it:** fix a path when a build
  fails. The tightest setup paths of this build, in order:
  - +0.093 ns: RX FIFO read side into the parser's checksum adder
    (`u_rx_fifo` → `csum_acc`, 9 logic levels). Next step if it fails:
    register what goes into the add, so the add starts from flops. The sum
    is then ready one cycle later; the frame verdict already waits longer
    than that.
  - +0.124 and +0.153 ns: portfolio (trade-value multiplier, position
    update).
  - +0.168 ns: alpha engine EMA update.
  - +0.234 ns: order book write enable (all routing).
  Hold is fixed by the router on every build: don't add logic for it.
- **RGMII pins.** Constraints use the JL2121 datasheet (preliminary) numbers and
  assume matched board traces. The RX sample point is set by `RX_IDELAY_TAPS`
  (11 today): RX pins setup +0.469 ns, hold +0.405 ns.
- **History.** RTL comments saying "ROUND n" or "TIMING" refer to the round
  reports, removed in Dec 2026 and readable with
  `git show 47463b4:docs/reports/timing_closure.md`.

How to build and check timing: [`vivado/README.md`](../vivado/README.md).

## Corrections the design report still needs

| Report says | Actually |
|---|---|
| part `xc7a200tifbg484-1L` | `xc7a200tfbg484-2` (−2, 1.0 V) |
| PHY Realtek RTL8211 (Figure 1) | JL2121-N040I |
| CRC residue `0xC704DD7B` | `0xDEBB20E3` (reflected CRC-32) |
| TX MAC and CDC FIFOs are vendor IP | all custom RTL |
| 250 MHz core clock | 225 MHz |
| order book in BRAM | flip-flops (~10k); the only BRAM is the parser's order table |
| FS-2 forward in 1 cycle | Adds within 2 cycles |
