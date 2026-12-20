# Things to work on

This page lists every open problem and planned piece of work. The table is the overview. Each item below it has the same four parts.

- **Problem** says what is wrong or missing, and who notices.
- **Fix** is the cheapest known way to deal with it.
- **Check** says how you know it's done, usually a test that fails today.
- **Owner** is who picks it up.

When you finish an item, delete it. Code comments refer to an item by its title, not its number, so renumbering is safe. If you rename an item, search the repo for the old title.

| #   | Item                                                                                       | Area       | Owner   |
| --- | ------------------------------------------------------------------------------------------ | ---------- | ------- |
| 1   | [Bigger order book and engine](#1-bigger-order-book-and-engine)                            | HW feature | Victor  |
| 2   | [Configurable markets and strategy](#2-configurable-markets-and-strategy)                  | HW feature | Collins |
| 3   | [PCIe register file and OUCH ingress](#3-pcie-register-file-and-ouch-ingress)              | HW feature | Owen    |
| 4   | [250 MHz and leaner CDC FIFOs](#4-250-mhz-and-leaner-cdc-fifos)                            | HW timing  | Victor  |
| 5   | [Latency measurement on the board](#5-latency-measurement-on-the-board)                    | HW test    | HW      |
| 6   | [Symbol identity](#6-symbol-identity)                                                      | SW         | SW      |
| 7   | [Price range](#7-price-range)                                                              | SW         | SW      |
| 8   | [Latency trailer is ignored](#8-latency-trailer-is-ignored)                                | SW         | SW      |
| 9   | [Online mode on native Windows](#9-online-mode-on-native-windows)                          | SW         | SW      |
| 10  | [Compile API is synthesis-only](#10-compile-api-is-synthesis-only)                         | SW         | SW      |
| 11  | [UI keeps its own copy of the alpha engine](#11-ui-keeps-its-own-copy-of-the-alpha-engine) | SW         | SW      |
| 12  | [Database tables not populated](#12-database-tables-not-populated)                         | SW         | SW      |
| 13  | [UI: depth ladder and order blotter](#13-ui-depth-ladder-and-order-blotter)                | SW         | Nikola  |
| 14  | [`DatabaseL1Reader` is a stub](#14-databasel1reader-is-a-stub)                             | SW         | SW      |
| 15  | [Most Python code has no tests](#15-most-python-code-has-no-tests)                         | SW         | SW      |

## Hardware features

### 1. Bigger order book and engine

- **Problem:** the book is small and slow to update.
  - Size: it holds 5 stocks, 16 price levels per side and 1024 tracked orders (`NUM_ASSETS`, `NUM_LEVELS`, `NUM_LIVE_ORDERS` in `ct_pkg.sv`). A level pushed past the 16th is forgotten. Orders are looked up by the low 10 bits of their reference with no collision check, which is only safe while few orders are live.
  - Speed: it is built from about 10,000 flip-flops and is the slowest stage, at 10 cycles (44 ns) per update.
- **Fix:** try 8 stocks first (`NUM_ASSETS`) and rebuild. If it no longer fits or misses timing, store the book in RAM instead of flip-flops. More than 16 levels probably needs a different design, which is not planned.
- **Check:** the random benches pass at the new size and timing is met.
- **Owner:** Victor.

### 2. Configurable markets and strategy

- **Problem:** the stocks the chip trades are hardcoded in two files (`asset_of` in `portfolio_state.sv`, `ticker_of` in `alpha_engine_core.sv`), and the pairs strategy always uses stocks 0 and 1 (`PAIR_A`, `PAIR_B`).
- **Fix:** put one ticker table in `ct_pkg.sv` that both files read. Later, make it a register the host can write (needs item 3).
- **Check:** changing the tickers needs an edit in `ct_pkg.sv` only.
- **Owner:** Collins.

### 3. PCIe register file and OUCH ingress

- **Problem:** the host can't talk to the board while it runs. It can't change the risk limits or trigger the kill switch (FS-10), and the board can't receive order acknowledgements (FS-22, FS-23). The software already sends a reply for every order. The board drops it at its port filter, and nothing matches replies to orders (`UserRefNum`).
- **Fix:** first decide as a team whether acknowledgements are in scope. Then follow Owen's design. Two hooks already exist. The risk limits are parameters of the gateway, and the parser's UDP port check (`cut_through_parser.sv`, PACKET FILTER) is where incoming OUCH packets would branch off.
- **Check:** Owen's call.
- **Owner:** Owen.

## Hardware timing and testing

### 4. 250 MHz and leaner CDC FIFOs

- **Problem:** two things cost speed.
  - The core clock is 225 MHz, not the 250 MHz in the spec.
  - The two clock-crossing FIFOs add about 45 ns of the 212 ns pin-to-pin latency. They are not strictly needed, because all three clocks are made from the RX clock and their edges line up in a fixed pattern.
- **Fix:** do the clock first, because it makes the FIFO step simpler.
  - Clock: shorten the slowest paths listed in `rtl/README.md` (Timing), then keep the order book in one area of the chip (floorplan `u_order_book`). Vivado's DSP pipelining warnings belong here too.
  - FIFOs: replace each with a plain register handoff. At 250 MHz the core clock is exactly twice the RX clock, so every RX edge lines up with a core edge. At 225 MHz the edges only line up every 40 ns and the closest pair is 0.9 ns apart, so data could only cross on the safe edges. The link watchdog must keep working, because the RX clock stops when the cable is pulled.
  - Open idea: make the core clock from the 200 MHz board clock. It would survive a pulled cable, but it is not locked to the RX clock, so the FIFOs would have to stay.
- **Check:** timing is met at 250 MHz (WNS ≥ 0 ns), the benches pass with `SYNTH=1`, and `integration` T11 shows the latency before and after.
- **Owner:** Victor.

### 5. Latency measurement on the board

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

### 6. Symbol identity

- **Problem:** the software sends every message with Stock Locate 1 (one `stock_locate` setting per run), and the market-data CSV has no symbol column. So only one of the chip's five books (MSFT) is ever used, and the pairs strategy, which needs stocks 0 and 1, can't run.
- **Fix:** add a symbol column in `sw/data_pipeline/src/cmd_L1_to_L3.py` and send each record with its own locate, 0 to 4 (AAPL, MSFT, AMZN, GOOG, TSLA on the chip, see item 2). The DB schema (FS-15) may need the symbol too.
- **Check:** `replay` and `board_mirror` run with real symbols. HW regenerates their inputs and the golden file.
- **Owner:** SW.

### 7. Price range

- **Problem:** a price goes on the wire as a 32-bit integer with 4 decimals (the ITCH format), so the largest price is $429,496. The software converts with a plain cast and no range check (`price_to_wire` in `protocol.cpp`), so a higher price wraps silently. The data peaks at $301,000.
- **Fix:** reject or clamp an out-of-range price before it is encoded.
- **Check:** a test sends a price above the limit and sees it rejected or clamped.
- **Owner:** SW.

### 8. Latency trailer is ignored

- **Problem:** every board order carries 2 bytes of latency after the OUCH message (FS-12). The SW decodes the 47-byte message and drops them.
- **Fix:** read the trailer in `OnlineSimulation` and show it in the UI. A host-side delta (a timestamp before the send and one after the receive) is a different number. It measures the OS network stack, which is tens of µs with µs of jitter. Show it only as "host round trip", never as board latency.
- **Check:** the UI shows per-order board latency.
- **Owner:** SW.

### 9. Online mode on native Windows

- **Problem:** the `pymodule` Windows build excludes `online_simulation.cpp` (`CT_NO_ONLINE_SIM`), so Windows users need WSL2. `socket_compat.h` now wraps Winsock, so the exclusion may no longer be needed.
- **Fix:** try the build without the exclusion on Windows.
- **Check:** `make pymodule` with online support builds and runs on Windows.
- **Owner:** SW.

### 10. Compile API is synthesis-only

- **Problem:** `sw/service/src/compile_manager.py` and `vivado/scripts/compile_alpha_engine.tcl` do out-of-context synthesis and a report only. There is no full bitstream, no partial reconfiguration and no JTAG flash.
- **Fix:** add a full-chip flow, and check NF-3 (under 80 % utilization) in it. First elaborate `commontrader_top` with the user's engine, so a port mismatch fails early (FS-8).
- **Check:** a student strategy reaches the board from the UI.
- **Owner:** SW.

### 11. UI keeps its own copy of the alpha engine

- **Problem:** the code editor opens with our default engine, but that text is a second copy of `rtl/alpha_engine/alpha_engine_core.sv`, stored as one string in `sw/ui/src/lib/defaultAlphaEngineSource.js`. Nothing updates it when the RTL changes, so a student can start from an old engine.
- **Fix:** read the `.sv` file when the UI is built (for example with Vite's `?raw` import) and delete the copy. Until then, regenerate the copy after every change to the engine.
- **Check:** an edit to the RTL shows up in the editor with no other change.
- **Owner:** SW.

### 12. Database tables not populated

- **Problem:** `book_snapshots`, `orders` and `order_events` in `sw/service/src/db.py` stay empty, because `engine_sim.SimulationResult` doesn't expose book depth or order lifecycle events. `db.py` also opens a connection per call, which won't keep up with per-tick writes.
- **Fix:** extend `orderbook.cpp` and `bindings.cpp`, after agreeing with their owner. Batch the writes (the design doc says every 200 records or 50 ms).
- **Check:** a run fills all six tables.
- **Owner:** SW.

### 13. UI: depth ladder and order blotter

- **Problem:** the L2/L3 ladder (FS-18) and an order-lifecycle blotter aren't built.
- **Fix:** sync with Nikola before starting.
- **Check:** both show live data in an online run.
- **Owner:** Nikola.

### 14. `DatabaseL1Reader` is a stub

- **Problem:** `read_ticks` in `cmd_L1_to_L3.py` is `pass`. Only `CSVL1Reader` is used.
- **Fix:** implement it or delete it. This is tied to item 6 if the pipeline is reworked.
- **Check:** no stub is left.
- **Owner:** SW.

### 15. Most Python code has no tests

- **Problem:** only the bindings are tested (`sw/service/tests/test_bindings.py`, in software CI). `routes.py`, `db.py`, `compile_manager.py`, `stream_manager.py` and `sw/data_pipeline` have none.
- **Fix:** write pytest cases for the routes and the DB first.
- **Check:** software CI runs them.
- **Owner:** SW.
