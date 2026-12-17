# Hardware Reference

What the FPGA design does, how a packet moves through it, what it expects on
the wire, and where timing stands. Open problems are in [`../TODO.md`](../TODO.md).
Running it on the board is in [`../setup/README.md`](../setup/README.md). How to write
RTL and testbench code is in [`../VERILOG_STYLE.md`](../VERILOG_STYLE.md).

## Overview

The chip reads an exchange's market data (NASDAQ ITCH 5.0 over UDP), keeps an
order book per asset, decides to buy or sell, checks the order against risk
limits, and sends it out (NASDAQ OUCH 5.0 over UDP). That takes about 212 ns
from the last input byte to the first output byte. Everything is custom RTL
for the Alinx AX7A200B board and its gigabit Ethernet PHY.

### Words used here

| Word | Meaning |
|---|---|
| ITCH, OUCH | NASDAQ message formats. ITCH carries market data in. OUCH carries our orders out |
| MoldUDP64 | A small header that packs several ITCH messages into one UDP packet |
| Top of book | The best bid (highest buy price) and best ask (lowest sell price) of an asset |
| Cut-through | Act on a packet while it is still arriving, before its checksum is known |
| CDC | Clock domain crossing. A FIFO that moves data between two unrelated clocks |
| RGMII | The 4-bit double data rate pin interface between the PHY chip and the FPGA |
| MMCM | The FPGA's clock synthesizer. Here it makes the 225 MHz core clock |
| Slack | Time to spare on a path. Positive means the path meets timing |

## The data path

![Block diagram of the data path in three clock domains](diagrams/data_path.svg)

A market-data packet goes in at the top left and down the left column. An
approved order goes out along the right column. Three ideas explain most of the
design.

- **Cut-through.** The parser sends a book update as soon as each ITCH message
  ends, before the packet's checksum is known. So orders wait in the risk
  gateway while their frame is open (`frame_open`). At the end of the frame the
  parser pulses `frame_good`, which releases them, or `frame_bad` (bad CRC, PHY
  error or bad UDP checksum), which drops them and refunds their rate-limit
  tokens. The book keeps a bad frame's updates. That is accepted, by design.
- **No back-pressure on ingress.** The PHY cannot be paused, so nothing in the
  RX path stalls. Orders wait in the gateway's 8-entry queue until the TX
  generator is ready. If the queue is full the new order is dropped, counted in
  `order_drop_count`, and LED3 flashes. The kill switch empties the queue.
- **Two rate limits.** The alpha engine sends at most one order per asset every
  `RATE_LIMIT` + 4 cycles (default `RATE_LIMIT` 25,000, about 111 us).
  The gateway has a token bucket of `RATE_TOKENS` that gets one token back
  every `RATE_PERIOD` cycles (default 1 ms), so 1,000 orders/s sustained.

The book takes an update with a `tvalid`/`tready` handshake. `tready` is high
only when the book is idle. Update types are in `ct_pkg::msg_type_e`.

| Type | Effect |
|---|---|
| `MSG_ADD` N | add N shares at a price. Insert the level if it is new |
| `MSG_REDUCE` N | subtract N at an existing price. The level is removed at 0 or less. A price not in the book does nothing and counts in `reduce_miss_count` |
| `MSG_DELETE` | reserved. Never sent, ignored by the book |

The book keeps 16 levels per side. A level pushed past the 16th is forgotten,
so a later cancel at that price misses, or subtracts from a new level if one
has re-created the price.

### Blocks

Each module's header comment in `rtl/` explains its internals.

| Module | Folder | Job | Clock |
|---|---|---|---|
| `commontrader_top` | `top/` | wires everything, owns LEDs, kill switch, counters | all |
| `clk_rst_gen` | `common/` | makes `core_clk`, releases resets in order, link watchdog | `board_clk` |
| `rx_mac_core` | `rx_mac/` | RGMII in, strips preamble and L2 header, checks CRC-32 (`crc.sv`) | `rgmii_rx_clk` |
| `axis_cdc_fifo`, `cdc_fifo` | `ip/cdc_fifo/` | RX and TX clock crossings (Gray-code async FIFO) | both sides |
| `cut_through_parser` | `parser/` | IPv4/UDP/MoldUDP64/ITCH decode into book updates | `core_clk` |
| `order_book_array` | `order_book/` | price levels per asset, top of book | `core_clk` |
| `alpha_engine_core` | `alpha_engine/` | the strategy: top of book in, orders out | `core_clk` |
| `pre_trade_risk_gateway` | `risk_gateway/` | limit checks, order queue, frame verdict | `core_clk` |
| `outbound_tx_generator` | `tx_gen/` | builds the IPv4/UDP/OUCH frame | `core_clk` |
| `portfolio_state` | `portfolio_state/` | cash, positions, cost basis, profit | `core_clk` |
| `timestamp_counter` | `common/` | one time base for the latency trailer | `core_clk` |
| `tx_mac_core` | `ip/tx_mac/` | adds L2 header, padding, FCS, RGMII out | `rgmii_rx_clk` |
| `ct_pkg` | `common/` | shared parameters, types, structs | none |

Known limit: `portfolio_state` divides with 32-bit operands (`DIV_BITS`). Once
a position's total value reaches 2^32 (about 4,300 orders at the gateway's
`MAX_ORDER_VAL`, all one way) the average entry price and realized profit are
wrong. Nothing caps a position yet ([TODO.md](../TODO.md), "RTL bug fixes").

### Latency

Measured by `integration` test T11 (lines prefixed `[LAT]`, one Add per
frame). The total runs from the last message byte on the RX pins to the first
preamble byte on the TX pins (STAC-T0 "actionable latency"). PHY and cable are
not included.

| Stage | Time | Core cycles |
|---|---|---|
| RX MAC holds 4 byte-times to strip the FCS | 32.0 ns | |
| RX MAC output | 12.0 ns | |
| RX CDC FIFO | 17.2-21.0 ns | |
| parser (FS-2 asked 1, restated as "Adds within 2 cycles") | 8.9 ns | 2 |
| order book (`book_busy` high for 8) | 44.4 ns | 10 |
| alpha engine (FS-7 limit) | 17.8 ns | 4 |
| risk gateway (nothing waiting) | 26.7 ns | 6 |
| TX generator | 8.9 ns | 2 |
| TX CDC FIFO | 24.3-28.2 ns | |
| TX MAC | 16.0 ns | |
| **Total** | **212.0 ns** | core logic 24 = 107 ns |

The parser's 2 cycles are for an Add. A message that names an order takes
longer (`D` 4 cycles, `X` and `E` 5). An unknown order emits nothing. The TX
generator builds one frame at a time (77 bytes).

### How fast is it

A latency number means nothing without its two end points. The same design
gives three answers.

```text
 cable --> [ PHY ] --pins--> [ RX MAC | FIFO | parser  book  alpha  risk  TX gen | FIFO | TX MAC ] --pins--> [ PHY ] --> cable
                                              |<------------ core: 107 ns ------------>|
                             |<-------------------- pin to pin: 212 ns -------------------->|
       |<---------------------------- wire to wire: about 540 to 600 ns (estimate) ---------------------------->|
```

| Scope | How we know it |
|---|---|
| Core | simulation. On the board, the 2-byte trailer in every order (TODO 10) |
| Pin to pin | simulation (T11). On the board, an ILA debug build (TODO 6) |
| Wire to wire | estimate. Similar PHYs take 330 to 390 ns together, ours publishes no figure. On the board, the PHY in external loopback (TODO 6) |

Published systems, for scale. The record holders use 10 GbE straight into
the FPGA's transceivers, with no PHY chip and 0.8 ns per byte instead of our 8 ns.

| System | Link | Latency |
|---|---|---|
| AMD Alveo UL3524 + Exegy, STAC-T0 record, 2024 | 10 GbE | 13.9 ns |
| Exablaze ExaNIC V5P, STAC-T0, 2019 | 10 GbE | 31 to 44 ns |
| He, Luk et al., FPL 2017 (order book update only) | 10 GbE | 132 to 288 ns |
| **CommonTrader, pin to pin** | 1 GbE | **212 ns** |
| Leber et al., FPL 2011 (includes a host computer) | 1 GbE | 2.6 us |

To compare two alpha engines, keep everything else fixed and multiply the
engine's cycles by the clock period the whole design closes at. A cycle saved
that forces a slower clock slows every other stage too. The biggest savings
left are the two CDC FIFOs (about 45 ns) and 250 MHz (about 11 ns), TODO 5.

## Board facts

| Item | Value |
|---|---|
| Board | Alinx AX7A200B |
| FPGA | `XC7A200T-2FBG484I` (Artix-7, speed -2, 1.0 V). Vivado part `xc7a200tfbg484-2` |
| Ethernet PHY | JL2121-N040I, RGMII-ID strap (2 ns internal delay both ways). MDIO not wired |
| Board clock | 200 MHz differential, R4/T4, bank 34 (`DIFF_SSTL15`) |
| I/O banks | 14, 15, 16 are 3.3 V (`LVCMOS33`). **34, 35 are 1.5 V** (DDR3). Never use `LVCMOS33` there |
| Unused | DDR3, GTP, SFP, HDMI, PCIe (PCIe is reserved for Owen's register file) |

**The link must be 1 Gb/s.** The PHY's RX clock is the source of the core
clock. At 100 Mb/s it runs at 25 MHz, the MMCM cannot lock, and the chip stays
in reset.

### Keys and LEDs

Keys read low when pressed. LED1-4 (carrier board) are active-low. The core
board's LED is active-high.

| Pin | Name | Does |
|---|---|---|
| F15 | RESET key | full restart of the PHY, MMCM and both clock domains (5 ms debounce) |
| L19 | KEY1, kill | stops all trading (5 ms debounce). **Latched**: stays off until reset |
| L13 | LED1 | 1 Hz heartbeat. The core clock is running and out of reset |
| M13 | LED2 | lit while KEY1 is held |
| K14 | LED3 | 100 ms flash per order dropped because the gateway's order queue was full |
| K13 | LED4 | latches on if the TX FIFO ever overflows (should never happen) |
| W5 | core board LED | 100 ms flash per received frame with a bad CRC or PHY error. Counted in `rx_bad_frame_count`, whether or not the parser accepts the frame |

### Reset and the link watchdog

Everything is timed from the 200 MHz board clock (`clk_rst_gen.sv`). If the RX
clock stops (cable pulled) or the MMCM loses lock, both domains go back into
reset together and the sequence restarts from step 3. A replugged cable
recovers on its own, without the RESET key.

![Reset sequence from the RESET key to released clock domains, with the restart loop](diagrams/reset_sequence.svg)

## Wire format

Everything on the wire is big-endian. The addresses are fixed in the RTL.

### Input: what the board accepts

Anything that does not fit the picture is dropped silently. That means other
EtherTypes (ARP, IPv6), frames shorter than 19 bytes, IPv4 with options,
non-UDP, and other ports. There is no MAC or IP address check. Session and
sequence number are ignored.

![Input packet layers and the 95 byte OUCH output frame with byte offsets](diagrams/frames.svg)

Each ITCH message in the packet changes the book as follows.

| ITCH | Length | Effect on the book |
|---|---|---|
| `A` Add Order | 36 B | `MSG_ADD` of the shares at the price |
| `X` Order Cancel | 23 B | `MSG_REDUCE` by min(N, order's remaining shares) |
| `E` Order Executed | 31 B | same as `X` |
| `D` Order Delete | 19 B | `MSG_REDUCE` by the order's remaining shares |
| `U` Order Replace | 35 B | `MSG_REDUCE` at the old price, then `MSG_ADD` at the new price once the book has taken the first |

- **Asset** is the low byte of Stock Locate, 0 to 4 (5 and up is dropped).
  Assets map to AAPL, MSFT, AMZN, GOOG, TSLA for outgoing orders.
- **Price** is a uint32 with 4 implied decimals (`$12.34` is 123400). The
  maximum is $429,496. **Shares** is a uint32.
- **Order references** index a 1024-entry table by their low 10 bits, with no
  collision check. This is fine for the current feed (2 live orders or fewer).
- **The feed is trusted.** The parser does not check a message's length
  against its type. A shorter message still sends its update, with the
  missing fields 0, and a length of 0 misreads the rest of that packet. An
  Add of 0 shares leaves an empty level inside the book, and later inserts
  land out of order. The feed is our own software, so this is accepted.

### Output: one OUCH Enter Order per approved trade

The frame is 95 bytes, sent from `00:0a:35:01:02:03` / 192.168.0.1:50000 to
`DST_MAC` / 192.168.0.2:50001. The picture above gives the offsets. The
OUCH message fields are:

| Field | Value |
|---|---|
| UserRefNum | 4 bytes, counts up from 1 |
| Side | `B` or `S` |
| Quantity | 4 bytes |
| Symbol | 8 bytes ASCII |
| Price | 8 bytes, upper 4 bytes zero |
| TimeInForce to CrossType | 5 bytes of 0 |
| ClOrdID | 14 spaces |
| AppendageLen | 2 bytes, 0 |

The IPv4 header has length 77, DF, TTL 64, protocol UDP and a header checksum.
The UDP checksum is 0 (none). The 2-byte latency trailer is inside the UDP
payload but outside the OUCH message. Decode 47 bytes, then read the trailer.
It is a uint16 of core-clock ticks (4.444 ns) from book update to TX (FS-12).
Only type `O` exists. Cancel and Modify are not generated.

### How the software side matches

| | Software (`sw/engine`) | Status |
|---|---|---|
| ITCH out | `protocol::to_itch` + `to_moldudp64`, one message per datagram, to 192.168.0.1:50001 | matches |
| Cancels | ITCH `X` with the order's full size | matches (book removes the level) |
| OUCH in | UDP on 0.0.0.0:50001, `from_ouch` on the first 47 bytes | matches. Latency trailer not read yet |
| Price | `llround(price x 10000)` | matches |
| Stock Locate | always 1 (MSFT) | **only one of five books is used** ([TODO.md](../TODO.md)) |
| Replies | SW sends a 25-byte reply per order back to 192.168.0.1:50000 | board drops it (wrong port). No OUCH ingress yet |

`verif/board_mirror` runs the software's own encoder and decoder against the RTL
([`verif/README.md`](../verif/README.md)). A protocol change on either side fails
that bench.

The two sides also differ on purpose. The SW order book is a matching engine,
and the RTL book only tracks price levels (compare best bid and ask only). The
SW strategy is a different algorithm from the RTL alpha engine, so their order
streams will not agree.

## Timing

Last build (H4, 2026-12-08, RTL of commit `7d00b52`, reports in
`vivado/build/impl_reports/`, gitignored): **all constraints met** at 225 MHz.

| Clock | Worst setup slack | Worst hold slack |
|---|---|---|
| core 225 MHz | +0.093 ns | +0.054 ns |
| RGMII RX 125 MHz | +0.469 ns | +0.054 ns |
| board 200 MHz | +1.204 ns | +0.121 ns |
| RGMII TX pins | +0.181 ns | +0.221 ns |

Resources: 10,634 LUTs (7.9 %), 18,398 flip-flops (6.8 %), 3.5 block RAM tiles (1 %)
and 8 DSPs (1 %).

CDC has no Critical item. 79 CDC-1 and 14 CDC-7 endpoints are waived, each
with its reason in the constraint file. Methodology warning PDRC-190 x6 (TX
FIFO pointer synchroniser flops not in one slice) is noted, not fixed. The
warnings of a build are checked with `vivado/scripts/check_warnings.py`
(`vivado/README.md`, section 2).

### Why 225 MHz and not 250 MHz

The spec says 250 MHz. Nineteen rounds of pipelining in Jul 2026 got the design
to about 216-234 MHz. Results were dominated by placement luck, because the same
path moved 0.49 ns between runs with no RTL change. The MMCM was set to 225 MHz.
One timestamp tick is 4.444 ns, still within FS-5 (5 ns or less).

### Tight paths

The margin is thin and nobody is chasing it. Fix a path when a build fails.
The tightest setup paths of this build, in order:

| Slack | Path |
|---|---|
| +0.093 ns | RX FIFO read side into the parser's checksum adder (`u_rx_fifo` to `csum_acc`, 9 logic levels) |
| +0.124 and +0.153 ns | portfolio: trade-value multiplier, position update |
| +0.168 ns | alpha engine EMA update |
| +0.234 ns | order book write enable (all routing) |

If the first one fails, register what goes into the add so the add starts from
flops. The sum is then ready one cycle later, and the frame verdict already
waits longer than that. Hold is fixed by the router on every build. Do not add
logic for it.

### Other timing notes

- **RGMII pins.** Constraints use the JL2121 datasheet (preliminary) numbers and
  assume matched board traces. The RX sample point is set by `RX_IDELAY_TAPS`
  (11 today). RX pins have setup +0.469 ns and hold +0.405 ns.
- **Order book structure** (`order_book_array.sv`). The book is about 10k flops
  spread over the die, so wires limited it, not logic. Each update works on a
  local copy of one asset and side (`side_copy`), in short stages. Sums and
  compares are done ahead for every level. Write enables are registered
  (`book_write_en_q`, `shift_en_q`, `write_en_q`). The busiest controls have
  `max_fanout`. The book has no runtime reset, because a reset net to that many
  flops failed timing.
- **History.** The round reports are readable with
  `git show 47463b4:docs/reports/timing_closure.md`. RTL comments give each
  register stage's reason in a few words.

How to build and check timing: [`vivado/README.md`](../vivado/README.md).

## Corrections the design report still needs

| Report says | Actually |
|---|---|
| part `xc7a200tifbg484-1L` | `xc7a200tfbg484-2` (-2, 1.0 V) |
| PHY Realtek RTL8211 (Figure 1) | JL2121-N040I |
| CRC residue `0xC704DD7B` | `0xDEBB20E3` (reflected CRC-32) |
| TX MAC and CDC FIFOs are vendor IP | all custom RTL |
| 250 MHz core clock | 225 MHz |
| order book in BRAM | flip-flops (about 10k). The only BRAM is the parser's order table |
| FS-2 forward in 1 cycle | Adds within 2 cycles |
