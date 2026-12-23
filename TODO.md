# Things to work on

This page lists every open problem and planned piece of work. The table is the overview. Each item below it has the same four parts.

- **Problem** says what is wrong or missing, and who notices.
- **Fix** is the cheapest known way to deal with it.
- **Check** says how you know it's done, usually a test that fails today.
- **Owner** is who picks it up.

When you finish an item, delete it. Code comments refer to an item by its title, not its number, so renumbering is safe. If you rename an item, search the repo for the old title.

| #   | Item                                                                                                    | Area       | Owner   |
| --- | ------------------------------------------------------------------------------------------------------- | ---------- | ------- |
| 1   | [Bigger order book and engine](#1-bigger-order-book-and-engine)                                         | HW feature | Victor  |
| 2   | [Configurable markets and strategy](#2-configurable-markets-and-strategy)                               | HW feature | Collins |
| 3   | [PCIe register file and OUCH ingress](#3-pcie-register-file-and-ouch-ingress)                           | HW feature | Owen    |
| 4   | [Risk checks that fit the market](#4-risk-checks-that-fit-the-market)                                   | HW feature | HW      |
| 5   | [Clear the order book after a reset](#5-clear-the-order-book-after-a-reset)                             | HW feature | HW      |
| 6   | [Speed up the chip](#6-speed-up-the-chip)                                                               | HW timing  | HW      |
| 7   | [Latency measurement on the board](#7-latency-measurement-on-the-board)                                 | HW test    | HW      |
| 8   | [Symbol identity](#8-symbol-identity)                                                                   | SW         | SW      |
| 9   | [Price range](#9-price-range)                                                                           | SW         | SW      |
| 10  | [Bad quote rows in the market data](#10-bad-quote-rows-in-the-market-data)                              | SW         | SW      |
| 11  | [The board's own trades are missing from the feed](#11-the-boards-own-trades-are-missing-from-the-feed) | SW         | SW      |
| 12  | [Latency trailer is ignored](#12-latency-trailer-is-ignored)                                            | SW         | SW      |
| 13  | [Online mode on native Windows](#13-online-mode-on-native-windows)                                      | SW         | SW      |
| 14  | [Compile API is synthesis-only](#14-compile-api-is-synthesis-only)                                      | SW         | SW      |
| 15  | [UI keeps its own copy of the alpha engine](#15-ui-keeps-its-own-copy-of-the-alpha-engine)              | SW         | SW      |
| 16  | [Database tables not populated](#16-database-tables-not-populated)                                      | SW         | SW      |
| 17  | [UI: depth ladder and order blotter](#17-ui-depth-ladder-and-order-blotter)                             | SW         | Nikola  |
| 18  | [`DatabaseL1Reader` is a stub](#18-databasel1reader-is-a-stub)                                          | SW         | SW      |
| 19  | [Most Python code has no tests](#19-most-python-code-has-no-tests)                                      | SW         | SW      |

## Hardware features

### 1. Bigger order book and engine

- **Problem:** the book is small and slow to update.
  - Size: it holds 5 stocks, 16 price levels per side and 1024 tracked orders (`NUM_ASSETS`, `NUM_LEVELS`, `NUM_LIVE_ORDERS` in `ct_pkg.sv`). A level pushed past the 16th is forgotten. Orders are looked up by the low 10 bits of their reference with no collision check, which is only safe while few orders are live.
  - Speed: it is built from about 10,000 flip-flops and is the slowest stage, at 10 cycles (44 ns) per update.
- **Fix:** try 8 stocks first (`NUM_ASSETS`) and rebuild. If it no longer fits or misses timing, store the book in RAM instead of flip-flops. More than 16 levels probably needs a different design, which is not planned.
  - Order table: store the whole order reference in the table and ignore a cancel whose reference does not match. That takes about 2 more block RAM tiles of the 365. Do it before using a feed that has cancels and more than a few live orders.
- **Check:** the random benches pass at the new size and timing is met.
- **Owner:** Victor.

### 2. Configurable markets and strategy

- **Problem:** the stocks the chip trades are hardcoded in two files (`asset_of` in `portfolio_state.sv`, `ticker_of` in `alpha_engine_core.sv`), and the pairs strategy always uses stocks 0 and 1 (`PAIR_A`, `PAIR_B`).
- **Fix:** put one ticker table in `ct_pkg.sv` that both files read. Later, make it a register the host can write, which needs "PCIe register file and OUCH ingress".
- **Check:** changing the tickers needs an edit in `ct_pkg.sv` only.
- **Owner:** Collins.

### 3. PCIe register file and OUCH ingress

- **Problem:** the host can't talk to the board while it runs. It can't change the risk limits or trigger the kill switch (FS-10), and the board can't receive order acknowledgements (FS-22, FS-23). The software already sends a reply for every order. The board drops it at its port filter, and nothing matches replies to orders (`UserRefNum`).
- **Fix:** first decide as a team whether acknowledgements are in scope. Then follow Owen's design. Two hooks already exist. The risk limits are parameters of the gateway, and the parser's UDP port check (`cut_through_parser.sv`, PACKET FILTER) is where incoming OUCH packets would branch off.
- **Check:** Owen's call.
- **Owner:** Owen.

### 4. Risk checks that fit the market

- **Problem:** the risk gateway never checks an order's price against the market, and its value limit is too tight for the data.
  - Price. A quote of bid $0.001 against ask $20.80 makes the default engine sell at $0.001. On the market-data file it sends 144 sells below $3.00 (77 under one cent) and 128 buys above $4.20, while the stock trades near $3.50. Against that price those orders cost about $14,000, more than the engine's whole loss on the file (see "Bad quote rows in the market data"). A student's engine can make the same mistake.
  - Value. The limit is $100 per order (`MAX_ORDER_VAL`), which is 28 shares at $3.50. At the open the gateway drops 281 of 382 orders, and over the whole file it drops 7,253 and sends 5,514. A dropped order still starts the engine's cooldown.
  - Empty and crossed books. An empty side of the book reads as price 0, and the engine uses it like a real quote. When the bid side empties, the mid drops to half the ask, so the engine buys at the ask. A book's first one-sided quote also starts the average at about half the price. Crossed quotes, with the bid above the ask, are traded too. `alpha_engine_crv` sends all three, and its model matches the RTL, so no check fails.
  - Cash and position. A buy only needs cash above $0, so $1 of cash can buy $350 of stock. Nothing limits how many shares the chip holds or sells short.
- **Fix:** add a check that drops an order priced more than a set percentage from the market, such as the mid of the top of book. The gateway does not see the top of book today, so it has to be wired in. All limits stay parameters, so the host can change them once "PCIe register file and OUCH ingress" is done. The numbers below are starting points for the team to confirm.
  - Price. Start with a limit of 12.5 % from the mid price, which is a shift in hardware.
  - Value. Raise the limit from $100 to $500 once the price check exists. A normal order is about $350 and the chip starts with $1,000.
  - Empty and crossed books. Do not pass a top-of-book update to the engine while a side is empty or the bid is at or above the ask. The check sits between the book and the engine, so it also covers a student's engine. It costs about 1 cycle.
  - Cash and position. A buy needs cash for the whole order, and a position stays within 500 shares either way. Check as an order leaves the gateway, because orders waiting inside would all see the same cash. Always allow an order that makes a position smaller. Both checks use the chip's own position, which assumes every order fills until "PCIe register file and OUCH ingress" is done.
  - Optional, to look into: a guard in the default engine, so it sells only when the bid is above its average and buys only when the ask is below it. That stops these orders where they start. The gateway check is still needed, because a student's engine can make the same mistake.
- **Check:** a new test for each check, such as a `risk_gateway` test that drops a sell priced far below the market, each with a mutant that removes the check. The golden file and the model (`verif/README.md`, "Profit") are updated with it.
- **Owner:** HW.

### 5. Clear the order book after a reset

- **Problem:** a reset clears the chip's cash and positions but not the order book or the order table. The market-data file ends with two orders still in the book, so a second run starts with two false quotes. `make flash` leaves buy orders at $100 for a stock that trades at $3.50. A link drop loses cancels and leaves false quotes in the same way. Until this is fixed, reprogram the board before each run.
- **Fix:** after every reset, clear the book and the order table one entry per clock cycle, and keep the receive side in reset until that is done. The 1,024 table entries take about 5 us. A reset wire to every flip-flop of the book was too slow, so it cannot be cleared all at once.
- **Check:** a new `integration` test fills a book, resets the chip and sees it empty, with a mutant that skips the clear.
- **Owner:** HW.

## Hardware timing and testing

### 6. Speed up the chip

- **Problem:** the chip takes 212 ns pin to pin (`integration` T11). The record holders reach 13.9 to 44 ns with 10 GbE and no PHY chip, which this board can't do. The changes below fit this FPGA and each cuts part of the 212 ns. They are independent, so HW can take them one at a time. The savings are estimates.
- **Fix:** any of these.
  - Clock, about 11 ns. The core runs at 225 MHz, not the 250 MHz in the spec. Shorten the slowest paths listed in `rtl/README.md` (Timing), then keep the order book in one area of the chip (floorplan `u_order_book`). Vivado's DSP pipelining warnings belong here too. Do this before the FIFOs, because it makes that step simpler.
  - CDC FIFOs, about 45 ns. They are not strictly needed, because all three clocks are made from the RX clock and their edges line up in a fixed pattern. Replace each with a plain register handoff. At 250 MHz the core clock is exactly twice the RX clock, so every RX edge lines up with a core edge. At 225 MHz the edges only line up every 40 ns and the closest pair is 0.9 ns apart, so data could only cross on the safe edges. The link watchdog must keep working, because the RX clock stops when the cable is pulled. An open idea is to make the core clock from the 200 MHz board clock. It would survive a pulled cable, but it is not locked to the RX clock, so the FIFOs would have to stay.
  - FCS wait, 32 ns. The RX MAC holds every byte for 4 byte-times so that it can strip the 4-byte FCS at the end. Pass the bytes straight through and let the parser stop at the end of the UDP data, which the UDP length gives. The gateway already holds orders until the frame's verdict, and the verdict still comes long before an order reaches the gateway.
  - Order book, up to about 35 ns. The book takes 10 cycles to report a new top of book. An Add that improves the best price already names the new best, so a fast path can send it to the engine while the book updates. Deletes and executes of the best level still wait for the book. The fast path must give exactly the book's answer, including Adds that join a level.
  - Risk gateway, about 10 to 20 ns. An order spends 6 cycles in the gateway. Skip the queue register when the queue is empty and the frame is confirmed. Work out the largest allowed quantity when the price changes, instead of multiplying for each order. Every cycle saved must still meet timing.
  - Speculative send. An order frame starts with about 50 bytes that never change (preamble and the Ethernet, IP and UDP headers), 400 ns at 1 Gb/s. Start sending them before the decision, and end the frame with a bad FCS when there is no trade. The UDP checksum must then be 0, and the latency must be measured to the first byte the decision sets instead of the first preamble byte.
- **Check:** `integration` T11 shows the latency before and after each change, the benches pass (with `SYNTH=1` for the clock and FIFO changes), and timing is met (WNS ≥ 0 ns).
- **Owner:** HW.

### 7. Latency measurement on the board

- **Problem:** our latency has never been measured on hardware. Pin to pin (212 ns) is from simulation, and wire to wire (540 to 600 ns) is an estimate, because our PHY chip publishes no delay. Trading firms quote the wire-to-wire number (STAC-T0), as a minimum and a maximum.
- **Fix:** make a debug build with a Vivado ILA, a logic analyser inside the FPGA that is read over JTAG. No scope is needed.
  - Pin to pin: probe RX data-valid and TX enable and count the cycles between them.
  - PHY delay: put the JL2121 in external loopback (datasheet 5.2.5). That needs an RJ-45 loopback plug and register writes over MDIO, so the debug build also needs a small MDIO writer and a key that sends a test frame.
  - The first session also confirms that frames get through at all (`setup/README.md`, "Ethernet pin timing").
  - Optional, to look into: skip the copper PHY altogether. It is the largest part of the wire-to-wire number (about 330 to 390 ns). The board has two SFP cages on spare FPGA transceivers (GTP, up to 6.6 Gb/s) with their own 125 MHz reference, all unused. Gigabit or 2.5 Gb/s Ethernet over fibre or a direct-attach cable would go straight into the FPGA. It would mean new clocking, our own gigabit coding layer in place of the RGMII pin logic (the transceiver does the 8B/10B coding itself), and a host network card with an SFP cage. A copper SFP module or a media converter puts a copper PHY back in the path.
  - What the SFP route would save is an estimate, summed from the rows of [AMD answer record 58981](https://adaptivesupport.amd.com/s/article/58981) for 8B/10B coding with both transceiver buffers bypassed. At 1 Gb/s the transceiver takes about 91 ns to transmit and 178 to 194 ns to receive. That is 270 to 285 ns together against 330 to 390 ns for the copper PHY, so little is gained. At 2.5 Gb/s the same path takes about 110 ns, because a transceiver's delay is counted in bit times, but host cards for that speed are rare. With the buffers left on, the transceiver takes 310 to 790 ns at 1 Gb/s, which is no better than the PHY.
- **Check:** the measured pin to pin matches `integration` T11, and both measured numbers replace the estimates in `rtl/README.md`, "How fast is it".
- **Owner:** HW.

## Software

### 8. Symbol identity

- **Problem:** the software sends every message with Stock Locate 1 (one `stock_locate` setting per run), and the market-data CSV has no symbol column. So only one of the chip's five books (MSFT) is ever used, and the pairs strategy, which needs stocks 0 and 1, can't run.
- **Fix:** add a symbol column in `sw/data_pipeline/src/cmd_L1_to_L3.py` and send each record with its own locate, 0 to 4 (AAPL, MSFT, AMZN, GOOG, TSLA on the chip, see "Configurable markets and strategy"). The DB schema (FS-15) may need the symbol too.
- **Check:** `replay` and `board_mirror` run with real symbols. HW regenerates their inputs and the golden file.
- **Owner:** SW.

### 9. Price range

- **Problem:** a price goes on the wire as a 32-bit integer with 4 decimals (the ITCH format), so the largest price is $429,496. The software converts with a plain cast and no range check (`price_to_wire` in `protocol.cpp`), so a higher price wraps silently. The data peaks at $301,000.
- **Fix:** reject or clamp an out-of-range price before it is encoded.
- **Check:** a test sends a price above the limit and sees it rejected or clamped.
- **Owner:** SW.

### 10. Bad quote rows in the market data

- **Problem:** the profit the simulator shows comes from bad rows in the data, not from the strategy. The data is real best-bid and best-ask quotes for Citigroup from 13 February 2009 (`taq_millisecond_quotes_sample.csv`, 20,000 rows from nine exchanges). `cmd_L1_to_L3.py` turns every row into one bid order and one ask order, with no filter.
  - 934 rows are not quotes for the stock's market. They have bids up to $12 or down to $0.0001 and asks up to $301,000, while the stock trades at $3.50.
  - The offline run earns $13,596 on the file as checked in and loses $316 with those rows dropped (zero latency, rows kept when bid and ask are both between $3.00 and $4.20). The baseline in `sw/docs/testing/engine-testing.md` is from the unfiltered file.
  - The chip's strategy goes the other way. Priced as the UI does (`verif/tools/board_mirror.py model`, auto-fill), it loses $11,728 on the file as checked in and $1,096 with the rows dropped. It sells when the mid price rises above its average, so a quote of bid $0.001 against ask $20.80 makes it sell at $0.001.
  - The rows of all nine exchanges go into one book, so its best bid jumps between exchanges.
- **Fix:** drop quotes far from the market in `cmd_L1_to_L3.py`, and use one exchange or the best quote across exchanges. Regenerate `synthetic_mbo_stream.bin` and update the baseline. HW then regenerates the `replay` and `board_mirror` inputs and the golden file.
  - Optional, to look into: real order-by-order data in place of orders made up from quotes. A NASDAQ ITCH 5.0 sample file is the format the chip reads. It has every real order, many price levels and bursts that are microseconds apart, so it would use the whole order book and make speed matter. It needs "Bigger order book and engine" and "Symbol identity" first, and record types beyond Add and Cancel in the software's file format. First confirm that NASDAQ still publishes sample files, which was not checked.
- **Check:** no quote in the regenerated file is far from the market, and the documented baseline is from that file.
- **Owner:** SW.

### 11. The board's own trades are missing from the feed

- **Problem:** the software exchange never tells the board what its orders did. `OnlineSimulation` sends only the recorded market data, so a bid the board has already sold to stays in the board's book.
  - In `board_mirror` the board sells 15 shares to a 15-share bid, then sends ten more sells at the same price.
  - The unfilled part of a board order rests in the software's book, and the board's own later orders trade against it.
  - `ONLINE_AUTO_FILL = 1` in `sw/service/config/config.py` hides this. It fills every board order completely at its own price, so the profit in the UI is not what the book would give. Without it, 4 of the 28 orders in `board_mirror` fill, and 3 of those are against the board's own orders.
  - Board orders are numbered 1, 2, 3 and so on, like the order IDs in the feed. On this data no fill changes when the board's numbers are moved out of the feed's range, but the software should keep the two apart.
- **Fix:** when a board order trades, send an ITCH Execute for the resting order it hit, so the board's book follows. The parser already handles Execute and Cancel. Cancel the unfilled part of a board order instead of letting it rest, then turn auto-fill off for board runs. The feed then depends on the board's orders, so `board_mirror` can no longer replay a file made in advance, and HW and SW agree on how it gets its input. This is the market-data half of the acknowledgement decision in "PCIe register file and OUCH ingress".
- **Check:** in a Real Board run with auto-fill off, most board orders fill and none fills against another board order. `verif/tools/board_mirror.py pnl` reports both numbers for the bench.
- **Owner:** SW, with HW for the bench.

### 12. Latency trailer is ignored

- **Problem:** every board order carries 2 bytes of latency after the OUCH message (FS-12). The SW decodes the 47-byte message and drops them.
- **Fix:** read the trailer in `OnlineSimulation` and show it in the UI. A host-side delta (a timestamp before the send and one after the receive) is a different number. It measures the OS network stack, which is tens of µs with µs of jitter. Show it only as "host round trip", never as board latency.
- **Check:** the UI shows per-order board latency.
- **Owner:** SW.

### 13. Online mode on native Windows

- **Problem:** the `pymodule` Windows build excludes `online_simulation.cpp` (`CT_NO_ONLINE_SIM`), so Windows users need WSL2. `socket_compat.h` now wraps Winsock, so the exclusion may no longer be needed.
- **Fix:** try the build without the exclusion on Windows.
- **Check:** `make pymodule` with online support builds and runs on Windows.
- **Owner:** SW.

### 14. Compile API is synthesis-only

- **Problem:** `sw/service/src/compile_manager.py` and `vivado/scripts/compile_alpha_engine.tcl` do out-of-context synthesis and a report only. There is no full bitstream, no partial reconfiguration and no JTAG flash.
- **Fix:** add a full-chip flow, and check NF-3 (under 80 % utilization) in it. First elaborate `commontrader_top` with the user's engine, so a port mismatch fails early (FS-8).
- **Check:** a student strategy reaches the board from the UI.
- Optional, to look into: test a student's engine in simulation before the build. `alpha_engine_crv` could run it with only the checks on the port rules. That needs a filelist without the assertion checker and with the model checks off, because both expect the default engine's internal `picked_valid` and its 4-cycle latency.
- **Owner:** SW.

### 15. UI keeps its own copy of the alpha engine

- **Problem:** the code editor opens with our default engine, but that text is a second copy of `rtl/alpha_engine/alpha_engine_core.sv`, stored as one string in `sw/ui/src/lib/defaultAlphaEngineSource.js`. Nothing updates it when the RTL changes, so a student can start from an old engine.
- **Fix:** read the `.sv` file when the UI is built (for example with Vite's `?raw` import) and delete the copy. Until then, regenerate the copy after every change to the engine.
- **Check:** an edit to the RTL shows up in the editor with no other change.
- **Owner:** SW.

### 16. Database tables not populated

- **Problem:** `book_snapshots`, `orders` and `order_events` in `sw/service/src/db.py` stay empty, because `engine_sim.SimulationResult` doesn't expose book depth or order lifecycle events. `db.py` also opens a connection per call, which won't keep up with per-tick writes.
- **Fix:** extend `orderbook.cpp` and `bindings.cpp`, after agreeing with their owner. Batch the writes (the design doc says every 200 records or 50 ms).
- **Check:** a run fills all six tables.
- **Owner:** SW.

### 17. UI: depth ladder and order blotter

- **Problem:** the L2/L3 ladder (FS-18) and an order-lifecycle blotter aren't built.
- **Fix:** sync with Nikola before starting.
- **Check:** both show live data in an online run.
- **Owner:** Nikola.

### 18. `DatabaseL1Reader` is a stub

- **Problem:** `read_ticks` in `cmd_L1_to_L3.py` is `pass`. Only `CSVL1Reader` is used.
- **Fix:** implement it or delete it. This is tied to "Symbol identity" if the pipeline is reworked.
- **Check:** no stub is left.
- **Owner:** SW.

### 19. Most Python code has no tests

- **Problem:** only the bindings are tested (`sw/service/tests/test_bindings.py`, in software CI). `routes.py`, `db.py`, `compile_manager.py`, `stream_manager.py` and `sw/data_pipeline` have none.
- **Fix:** write pytest cases for the routes and the DB first.
- **Check:** software CI runs them.
- **Owner:** SW.
