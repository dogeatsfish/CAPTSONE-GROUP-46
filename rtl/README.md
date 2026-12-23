# Hardware design

`rtl/` holds the FPGA design. This page says what the design does, how a packet moves through it, what it expects on the wire, and where timing stands. Open problems are in [`TODO.md`](../TODO.md), running on the board is in [`setup/README.md`](../setup/README.md), and the coding rules are in [`VERILOG_STYLE.md`](../VERILOG_STYLE.md).

## Overview

The chip reads an exchange's market data, keeps an order book per asset, decides to buy or sell, checks the order against risk limits, and sends it out. Market data arrives in NASDAQ's ITCH 5.0 format over UDP, and orders leave in NASDAQ's OUCH 5.0 format over UDP. That takes about 212 ns from the last input byte to the first output byte. Everything is custom RTL for the Alinx AX7A200B board and its gigabit Ethernet PHY, the chip between the cable and the FPGA.

## The data path

![Block diagram of the data path in three clock domains](diagrams/data_path.svg)

A market-data packet goes in at the top left and down the left column. An approved order goes out along the right column. Three ideas explain most of the design.

- The parser is cut-through, which means it acts on a packet while the packet is still arriving. It sends a book update as soon as each ITCH message ends, before the packet's checksum is known. So orders wait in the risk gateway while their frame is open (`frame_open`). At the end of the frame the parser pulses `frame_good`, which releases them, or `frame_bad` (bad CRC, PHY error or bad UDP checksum), which drops them and refunds their rate-limit tokens. The book keeps a bad frame's updates. That is accepted, by design.
- Ingress has no back-pressure. The PHY cannot be paused, so nothing in the RX path stalls. Orders wait in the gateway's 8-entry queue until the TX generator is ready. If the queue is full the new order is dropped, counted in `order_drop_count`, and LED3 flashes. The kill switch empties the queue.
- There are two rate limits. The alpha engine sends at most one order per asset every `RATE_LIMIT` + 4 cycles (default `RATE_LIMIT` 25,000, about 111 us). The gateway has a token bucket of `RATE_TOKENS` that gets one token back every `RATE_PERIOD` cycles (default 1 ms), so it passes 1,000 orders/s sustained.

The book takes an update with a `tvalid`/`tready` handshake. `tready` is high only when the book is idle. The update types are in `ct_pkg::msg_type_e`.

| Type           | Effect                                                                                                                                     |
| -------------- | ------------------------------------------------------------------------------------------------------------------------------------------ |
| `MSG_ADD` N    | add N shares at a price. Insert the level if it is new                                                                                     |
| `MSG_REDUCE` N | subtract N at an existing price. The level is removed at 0 or less. A price not in the book does nothing and counts in `reduce_miss_count` |
| `MSG_DELETE`   | reserved. Never sent, ignored by the book                                                                                                  |

The book keeps 16 levels per side. A level pushed past the 16th is forgotten, so a later cancel at that price misses. If a new level has re-created the price, the cancel subtracts from that one.

### Blocks

This table lists the modules. Top of book is the best bid (highest buy price) and best ask (lowest sell price) of an asset. A CDC FIFO moves data across a clock domain crossing, between two unrelated clocks. RGMII is the 4-bit double data rate pin interface between the PHY and the FPGA. Each module's header comment in `rtl/` explains its internals.

| Module                      | Folder             | Job                                                                 | Clock          |
| --------------------------- | ------------------ | ------------------------------------------------------------------- | -------------- |
| `commontrader_top`          | `top/`             | wires everything, owns LEDs, counters                               | all            |
| `clk_rst_gen`               | `common/`          | makes `core_clk`, releases resets in order, link watchdog, kill key | `board_clk`    |
| `rx_mac_core`               | `rx_mac/`          | RGMII in, strips preamble and L2 header, checks CRC-32 (`crc.sv`)   | `rgmii_rx_clk` |
| `axis_cdc_fifo`, `cdc_fifo` | `common/`          | RX and TX clock crossings (Gray-code async FIFO)                    | both sides     |
| `cut_through_parser`        | `parser/`          | IPv4/UDP/MoldUDP64/ITCH decode into book updates                    | `core_clk`     |
| `order_book_array`          | `order_book/`      | price levels per asset, top of book                                 | `core_clk`     |
| `alpha_engine_core`         | `alpha_engine/`    | the strategy: top of book in, orders out                            | `core_clk`     |
| `pre_trade_risk_gateway`    | `risk_gateway/`    | limit checks, order queue, frame verdict                            | `core_clk`     |
| `outbound_tx_generator`     | `tx_gen/`          | builds the IPv4/UDP/OUCH frame                                      | `core_clk`     |
| `portfolio_state`           | `portfolio_state/` | cash, positions, cost basis, profit                                 | `core_clk`     |
| `timestamp_counter`         | `common/`          | one time base for the latency trailer                               | `core_clk`     |
| `tx_mac_core`               | `tx_mac/`          | adds L2 header, padding, FCS, RGMII out                             | `rgmii_rx_clk` |
| `ct_pkg`                    | `common/`          | shared parameters, types, structs                                   | none           |

### Latency

`integration` test T11 measures the latency in simulation and prints it in lines prefixed `[LAT]`, with one Add per frame. The total runs from the last message byte on the RX pins to the first preamble byte on the TX pins (STAC-T0 "actionable latency"). PHY and cable are not included.

| Stage                                                     | Time         | Core cycles            |
| --------------------------------------------------------- | ------------ | ---------------------- |
| RX MAC holds 4 byte-times to strip the FCS                | 32.0 ns      |                        |
| RX MAC output                                             | 12.0 ns      |                        |
| RX CDC FIFO                                               | 17.2-21.0 ns |                        |
| parser (FS-2 asked 1, restated as "Adds within 2 cycles") | 8.9 ns       | 2                      |
| order book (`book_busy` high for 8)                       | 44.4 ns      | 10                     |
| alpha engine (FS-7 limit)                                 | 17.8 ns      | 4                      |
| risk gateway (nothing waiting)                            | 26.7 ns      | 6                      |
| TX generator                                              | 8.9 ns       | 2                      |
| TX CDC FIFO                                               | 24.3-28.2 ns |                        |
| TX MAC                                                    | 16.0 ns      |                        |
| Total                                                     | 212.0 ns     | core logic 24 = 107 ns |

The parser's 2 cycles are for an Add. A message that names an order takes longer (`D` 4 cycles, `X` and `E` 5 cycles). An unknown order emits nothing. The TX generator builds one frame at a time (77 bytes).

### How fast is it

A latency number means nothing without its two end points. The same design gives three answers.

```text
 cable --> [ PHY ] --pins--> [ RX MAC | FIFO | parser  book  alpha  risk  TX gen | FIFO | TX MAC ] --pins--> [ PHY ] --> cable
                                              |<------------ core: 107 ns ------------>|
                             |<-------------------- pin to pin: 212 ns -------------------->|
       |<---------------------------- wire to wire: about 540 to 600 ns (estimate) ---------------------------->|
```

This table says how we know each one. The TODO items are cited by title.

| Scope        | How we know it                                                                                                                                                    |
| ------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Core         | simulation. On the board, the 2-byte trailer in every order ("Latency trailer is ignored")                                                                        |
| Pin to pin   | simulation (T11). On the board, an ILA debug build ("Latency measurement on the board")                                                                           |
| Wire to wire | estimate. Similar PHYs take 330 to 390 ns together, and ours publishes no figure. On the board, the PHY in external loopback ("Latency measurement on the board") |

These published systems give the scale. Only the wire-to-wire row compares directly with the STAC-T0 numbers, because STAC-T0 is measured on the cable. The record holders use 10 GbE straight into the FPGA's transceivers, with no PHY chip and 0.8 ns per byte instead of our 8 ns.

| System                         | Link   | Latency             | What was measured                                          |
| ------------------------------ | ------ | ------------------- | ---------------------------------------------------------- |
| AMD Alveo UL3524 + Exegy, 2024 | 10 GbE | 13.9 ns             | STAC-T0 actionable latency, minimum, captured on the cable |
| Exablaze ExaNIC V5P, 2019      | 10 GbE | 31 to 44 ns         | STAC-T0 actionable latency, captured on the cable          |
| He, Luk et al., FPL 2017       | 10 GbE | 132 to 288 ns       | order book update only, per message type                   |
| CommonTrader, core logic       | 1 GbE  | 107 ns              | parser to TX generator, simulation                         |
| CommonTrader, pin to pin       | 1 GbE  | 212 ns              | actionable latency at the FPGA pins, simulation, no PHY    |
| CommonTrader, wire to wire     | 1 GbE  | about 540 to 600 ns | estimate, pin to pin plus the PHY both ways                |
| Leber et al., FPL 2011         | 1 GbE  | 2.6 us              | FPGA card and decode, including a host computer            |

To compare two alpha engines, keep everything else fixed and multiply the engine's cycles by the clock period the whole design closes at. A cycle saved that forces a slower clock slows every other stage too. The biggest savings left are the two CDC FIFOs (about 45 ns), the order book (up to about 35 ns), the RX MAC's FCS wait (32 ns) and 250 MHz (about 11 ns). TODO "Speed up the chip" lists them.

## Board facts

| Item         | Value                                                                                     |
| ------------ | ----------------------------------------------------------------------------------------- |
| Board        | Alinx AX7A200B                                                                            |
| FPGA         | `XC7A200T-2FBG484I` (Artix-7, speed -2, 1.0 V). Vivado part `xc7a200tfbg484-2`            |
| Ethernet PHY | JL2121-N040I, RGMII-ID strap (2 ns internal delay both ways). MDIO not wired              |
| Board clock  | 200 MHz differential, R4/T4, bank 34 (`DIFF_SSTL15`)                                      |
| I/O banks    | 14, 15, 16 are 3.3 V (`LVCMOS33`). 34 and 35 are 1.5 V (DDR3). Never use `LVCMOS33` there |
| Unused       | DDR3, GTP, SFP, HDMI, PCIe (PCIe is reserved for Owen's register file)                    |

The link must be 1 Gb/s. The PHY's RX clock is the source of the core clock, which the MMCM (the FPGA's clock synthesizer) makes from it. At 100 Mb/s the RX clock runs at 25 MHz, the MMCM cannot lock, and the chip stays in reset.

### Keys and LEDs

Keys read low when pressed. LED1 to LED4 on the carrier board are active-low. The core board's LED is active-high.

| Pin | Name           | Does                                                                                                                                                                                                              |
| --- | -------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| F15 | RESET key      | full restart of the PHY, MMCM and both clock domains (5 ms debounce). Empties the order book                                                                                                                      |
| L19 | KEY1, kill     | stops all trading until the RESET key (5 ms debounce). It also works while the link is down                                                                                                                       |
| L13 | LED1           | 1 Hz heartbeat. The core clock is running and out of reset, which needs a gigabit link                                                                                                                            |
| M13 | LED2           | trading is off, after KEY1 or after a link drop in use. It stays lit until the RESET key                                                                                                                          |
| K14 | LED3           | 100 ms flash per order dropped because the gateway's order queue was full                                                                                                                                         |
| K13 | LED4           | latches on if the TX FIFO ever overflows (should never happen). Cleared by reset                                                                                                                                  |
| W5  | core board LED | 100 ms flash per received frame with a bad CRC or PHY error. Counted in `rx_bad_frame_count`, whether or not the parser accepts the frame. A frame whose start or EtherType is misread is dropped without a flash |

### Reset and the link watchdog

Everything is timed from the 200 MHz board clock (`clk_rst_gen.sv`). If the RX clock stops (cable pulled) or the MMCM loses lock, both domains go back into reset together and the sequence restarts from step 3. The clocks and the link recover on their own.

Trading does not. If the chip had accepted a packet before the drop, no order leaves until you press RESET, and LED2 stays lit. The restart clears the position, the order numbers and the order book, but the market still holds the orders from before the drop. Trading on without them would be wrong. A drop before the first packet changes nothing, because the RX clock may stop while the link comes up. The PHY's datasheet does not say what that clock does without a link.

Every restart also clears the chip's memory of the market, the cash and the positions. The order book clears while the core is in reset. The parser then clears its order table, one entry per cycle, which takes about 5 us. The MACs stay in reset until it is done, so no packet can arrive before the memory is clear.

The kill key (KEY1) stops trading the same way, until you press RESET. The board clock reads the key, so a press also counts while the link is down. Let go of the key before you press RESET, because trading stays off if you hold it.

![Reset sequence from the RESET key to released clock domains, with the restart loop](diagrams/reset_sequence.svg)

## Wire format

Everything on the wire is big-endian. The addresses are fixed in the RTL.

### Input

The board accepts ITCH messages inside MoldUDP64, a small header that packs several ITCH messages into one UDP packet. Anything that does not fit the picture is dropped silently. That means other EtherTypes (ARP, IPv6), frames shorter than 19 bytes, IPv4 with options, non-UDP, and other ports. There is no MAC or IP address check. Session and sequence number are ignored.

![Input packet layers and the 95 byte OUCH output frame with byte offsets](diagrams/frames.svg)

Each ITCH message in the packet changes the book as this table lists.

| ITCH               | Length | Effect on the book                                                                               |
| ------------------ | ------ | ------------------------------------------------------------------------------------------------ |
| `A` Add Order      | 36 B   | `MSG_ADD` of the shares at the price                                                             |
| `X` Order Cancel   | 23 B   | `MSG_REDUCE` by min(N, order's remaining shares)                                                 |
| `E` Order Executed | 31 B   | same as `X`                                                                                      |
| `D` Order Delete   | 19 B   | `MSG_REDUCE` by the order's remaining shares                                                     |
| `U` Order Replace  | 35 B   | `MSG_REDUCE` at the old price, then `MSG_ADD` at the new price once the book has taken the first |

- The asset is the Stock Locate, 0 to 4. A message for 5 and up is dropped. Assets map to AAPL, MSFT, AMZN, GOOG, TSLA for outgoing orders.
- The price is a uint32 with 4 implied decimals (`$12.34` is 123400). The maximum is $429,496. Shares is a uint32.
- Order references index a 1024-entry table by their low 10 bits, with no collision check. A live order is one that was added and not yet cancelled or filled in full. The main data file never has more than 2, and `flood_book.bin` has 5,000 but no cancels, so no lookup goes wrong today (TODO "Bigger order book and engine").
- The feed is trusted. The parser does not check a message's length against its type. A shorter message still sends its update, with the missing fields 0, and a length of 0 misreads the rest of that packet. A packet with a message count of 0 is still read as if it held one message. An Add of 0 shares leaves an empty level inside the book, and later inserts land out of order. The feed is our own software, so this is accepted.

### Output

The board sends one OUCH Enter Order per approved trade. The frame is 95 bytes, sent from `00:0a:35:01:02:03` / 192.168.0.1:50000 to `DST_MAC` / 192.168.0.2:50001. The picture above gives the offsets. This table lists the fields of the OUCH message.

| Field                    | Value                       |
| ------------------------ | --------------------------- |
| UserRefNum               | 4 bytes, counts up from 1   |
| Side                     | `B` or `S`                  |
| Quantity                 | 4 bytes                     |
| Symbol                   | 8 bytes ASCII               |
| Price                    | 8 bytes, upper 4 bytes zero |
| TimeInForce to CrossType | 5 bytes of 0                |
| ClOrdID                  | 14 spaces                   |
| AppendageLen             | 2 bytes, 0                  |

The IPv4 header has length 77, DF, TTL 64, protocol UDP and a header checksum. The UDP checksum is 0 (none). The 2-byte latency trailer is inside the UDP payload but outside the OUCH message, so decode 47 bytes, then read the trailer. It is a uint16 of core-clock ticks (4.444 ns) from book update to TX (FS-12). Only type `O` exists. Cancel and Modify are not generated.

### How the software side matches

|              | Software (`sw/engine`)                                                               | Status                                                                      |
| ------------ | ------------------------------------------------------------------------------------ | --------------------------------------------------------------------------- |
| ITCH out     | `protocol::to_itch` + `to_moldudp64`, one message per datagram, to 192.168.0.1:50001 | matches                                                                     |
| Cancels      | ITCH `X` with the order's full size                                                  | matches (book removes the level)                                            |
| OUCH in      | UDP on 0.0.0.0:50001, `from_ouch` on the first 47 bytes                              | matches. Latency trailer not read yet                                       |
| Price        | `llround(price x 10000)`                                                             | matches                                                                     |
| Stock Locate | always 1 (MSFT)                                                                      | only one of five books is used ([`TODO.md`](../TODO.md), "Symbol identity") |
| Replies      | SW sends a 25-byte reply per order back to 192.168.0.1:50000                         | board drops it (wrong port). No OUCH ingress yet                            |

`board_mirror` runs frames from the software's own encoder through the RTL and decodes the orders with its decoder ([`verif/README.md`](../verif/README.md)). Hardware CI rebuilds those frames from the current `protocol.cpp`, so a change of the message format on either side fails it.

The two sides also differ on purpose. The SW order book is a matching engine, and the RTL book only tracks price levels, so compare best bid and ask only. The SW strategy is a different algorithm from the RTL alpha engine, so their order streams will not agree.

## Timing

Slack is the time to spare on a path. Positive slack means the path meets timing. The last build (H9, 2026-12-23, commit `5fc19cf`, the bitstream in `vivado/bitstream/`) met all constraints at 225 MHz. Its reports are in `vivado/build/impl_reports/`, which is gitignored.

| Clock            | Worst setup slack | Worst hold slack |
| ---------------- | ----------------- | ---------------- |
| core 225 MHz     | +0.119 ns         | +0.050 ns        |
| RGMII RX 125 MHz | +0.469 ns         | +0.127 ns        |
| board 200 MHz    | +0.972 ns         | +0.121 ns        |
| RGMII TX pins    | +0.181 ns         | +0.221 ns        |

The design uses 10,568 LUTs (7.9 %), 18,409 flip-flops (6.8 %), 3.5 block RAM tiles (1 %) and 8 DSPs (1 %).

The CDC report has no Critical item. 79 CDC-1, 15 CDC-7 and 225 CDC-15 endpoints are waived, each with its reason in the constraint file. `vivado/scripts/check_warnings.py` checks the warnings of a build ([`vivado/README.md`](../vivado/README.md), section 2).

### Why 225 MHz and not 250 MHz

The spec says 250 MHz. Nineteen rounds of pipelining in July 2026 got the design to about 216 to 234 MHz. Placement luck dominated the results, because the same path moved 0.49 ns between runs with no RTL change. So the MMCM is set to 225 MHz. One timestamp tick is 4.444 ns, still within FS-5 (5 ns or less). The reports of those rounds are readable with `git show 47463b4:docs/reports/timing_closure.md`.

### Tight paths

The margin is thin and nobody is chasing it. Fix a path when a build fails. This table lists the tightest setup paths of this build, in order.

| Slack     | Path                                                                                                     |
| --------- | -------------------------------------------------------------------------------------------------------- |
| +0.119 ns | order book state into a side copy (`state` to `side_copy`, 1 logic level, mostly routing)                |
| +0.134 ns | alpha engine, ask price into the EMA difference sum (`s0_mid_ask` to `s1_ema_delta_raw`, 9 logic levels) |
| +0.175 ns | order book reset into a side copy (`rst_q` to the reset pins of `side_copy`, no logic, all routing)      |
| +0.181 ns | transmit data to the RGMII pins (`u_tx_mac` to `rgmii_txd`, the output buffer only)                      |

The order changes from build to build, because placement moves a path by tenths of a nanosecond. The parser's checksum adder (`u_rx_fifo` to `csum_acc`) can also end up near the top. If it fails, register what goes into the add so the add starts from flops. The sum is then ready one cycle later, and the frame verdict already waits longer than that. The router fixes hold on every build, so do not add logic for it.

### Other timing notes

- The RGMII pin constraints use the JL2121 datasheet (preliminary) numbers and assume matched board traces. `RX_IDELAY_TAPS` sets the RX sample point (11 today). RX pins have setup +0.469 ns and hold +0.405 ns.
- The order book (`order_book_array.sv`) is about 10k flops spread over the die, so wires limited it, not logic. Each update works on a local copy of one asset and side (`side_copy`), in short stages. Sums and compares are done ahead for every level. Write enables are registered (`book_write_en_q`, `shift_en_q`, `write_en_q`). The busiest controls have `max_fanout`. A reset net to that many flops failed timing, so a reset clears the book through its write port. It holds `side_copy` at 0 and every write enable high.
- RTL comments give each register stage's reason in a few words.

How to build and check timing is in [`vivado/README.md`](../vivado/README.md).

## Corrections the design report still needs

This table lists what the design report says that the build does differently, in data path order. Requirement status is in [`verif/README.md`](../verif/README.md), "Requirements".

| Report says                                    | Actually                                                                                          |
| ---------------------------------------------- | ------------------------------------------------------------------------------------------------- |
| part `xc7a200tifbg484-1L`                      | `xc7a200tfbg484-2` (-2, 1.0 V)                                                                    |
| PHY Realtek RTL8211 (Figure 1)                 | JL2121-N040I                                                                                      |
| TX MAC and CDC FIFOs are vendor IP             | all custom RTL                                                                                    |
| 250 MHz core clock, 4 ns per cycle             | 225 MHz, 4.444 ns. A 16-bit timestamp spans 291 us, not 262 us                                    |
| CRC residue `0xC704DD7B`                       | `0xDEBB20E3` (reflected CRC-32)                                                                   |
| the RX MAC passes every frame                  | IPv4 only. ARP, IPv6 and runts are dropped                                                        |
| `rx_error` and `parser_error` flag a bad frame | `frame_open`, then one `frame_good` or `frame_bad` per frame. The gateway holds orders until then |
| FS-2 forward in 1 cycle                        | Adds within 2 cycles. A Delete takes 4, a Cancel or Execute 5                                     |
| order book in BRAM                             | flip-flops (about 10k). The only BRAM is the parser's order table                                 |
| a book update takes 19 cycles                  | 10 cycles                                                                                         |
| a decision every 2 cycles                      | 4 cycles                                                                                          |
| risk gateway, 2 cycles                         | 6 cycles, then an 8-entry order queue                                                             |
| blacklist in BRAM from a `.coe` file           | up to 8 tickers as a parameter, none in the build                                                 |
| one rate token every 250,000 cycles            | one every 225,000 cycles (1 ms), 16 at most                                                       |
| kill switch read directly                      | 5 ms debounce, then trading stays off until reset                                                 |
| OUCH O, X and M over TCP                       | Enter Order (`O`) only, over UDP port 50001                                                       |
