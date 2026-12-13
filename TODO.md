# Things to Work On

Every open problem and planned piece of work. The table is the overview; each
item below it has the same four parts:

- **Problem**: what is wrong or missing, and who notices.
- **Fix**: the cheapest known way to deal with it.
- **Check**: how you know it's done (usually a test that fails today).
- **Owner**: who picks it up.

When you finish an item, delete it. Code comments refer to items by **title**,
not number, so renumbering is safe; if you rename an item, grep for the old
title.

| #  | Item                                                                                    | Area       | Owner   |
| -- | --------------------------------------------------------------------------------------- | ---------- | ------- |
| 1  | [RGMII timing margin](#1-rgmii-timing-margin)                                            | HW timing  | Victor  |
| 2  | [Code coverage and tool warnings](#2-code-coverage-and-tool-warnings)                    | HW test    | Victor  |
| 3  | [Mutation testing](#3-mutation-testing)                                                  | HW test    | Victor  |
| 4  | [Latency measurement on the board](#4-latency-measurement-on-the-board)                  | HW test    | Victor  |
| 5  | [Bigger order book and engine](#5-bigger-order-book-and-engine)                          | HW feature | Victor  |
| 6  | [Configurable markets and strategy](#6-configurable-markets-and-strategy)                | HW feature | Collins |
| 7  | [250 MHz and leaner CDC FIFOs](#7-250-mhz-and-leaner-cdc-fifos)                          | HW timing  | Victor  |
| 8  | [PCIe register file and OUCH ingress](#8-pcie-register-file-and-ouch-ingress)            | HW feature | Owen    |
| 9  | [Symbol identity](#9-symbol-identity)                                                    | HW ↔ SW   | SW + HW |
| 10 | [Price range](#10-price-range)                                                           | HW ↔ SW   | both    |
| 11 | [Latency trailer is ignored](#11-latency-trailer-is-ignored)                             | HW ↔ SW   | SW      |
| 12 | [Order acknowledgements](#12-order-acknowledgements)                                     | HW ↔ SW   | team    |
| 13 | [Online mode on native Windows](#13-online-mode-on-native-windows)                       | SW         | SW      |
| 14 | [Compile API is synthesis-only](#14-compile-api-is-synthesis-only)                       | SW         | SW      |
| 15 | [Database tables not populated](#15-database-tables-not-populated)                       | SW         | SW      |
| 16 | [UI: depth ladder and order blotter](#16-ui-depth-ladder-and-order-blotter)              | SW         | Nikola  |
| 17 | [`DatabaseL1Reader` is a stub](#17-databasel1reader-is-a-stub)                         | SW         | SW      |
| 18 | [Most Python code has no tests](#18-most-python-code-has-no-tests)                       | process    | SW      |
| 19 | [Requirements table and release checklist](#19-requirements-table-and-release-checklist) | process    | HW      |

These look like bugs but are **by design**:

- The risk gateway allows **1,000 orders/s** sustained (1 token per ms, burst
  of 16), so don't quote the 1 Gb/s wire ceiling as the order rate.
- Orders approved while the TX path is busy wait in the gateway's 8-entry
  queue. Only when it is full is a new order dropped and counted
  (`order_drop_count`, LED3).
- An order from an early message of a multi-message frame waits for the end
  of that frame, because the frame's CRC is only known then. If the frame is
  bad, its orders are dropped. Its book updates have already been applied.
- The book keeps 16 price levels per side. A level pushed past the 16th is
  forgotten; cancelling one of its orders later does nothing and is counted
  (`reduce_miss_count`). If a new order has re-created that price, the cancel
  subtracts from the new level.

---

## Hardware testing and timing

### 1. RGMII timing margin

- **Problem:** the Ethernet pin timing has never been on a board. What is
  known from documents:
  - The constraint numbers match the RGMII v2.0 specification and the
    RTL8211F datasheet, not only the preliminary JL2121 one.
  - Receive: `RX_IDELAY_TAPS` is 11 (setup 0.469 ns, hold 0.405 ns in the
    2026-12-08 build); timing analysis passes for taps 6 to 16. Matched
    board traces are assumed.
  - Transmit: the FPGA sends clock and data on the same edges and relies on
    the PHY delaying the clock by 2 ns. The board manual says that strap is
    on. The PHY's own default is off, and there is no public schematic to
    check against.
- **Fix:** before the board, run the benches with the real Xilinx primitives
  (`SYNTH=1`, `verif/README.md`). On the board, the core board's LED flashes
  for every received frame with a bad CRC. If it does, sweep the tap; if the
  host gets bad or no frames from the board, the transmit clock has to be
  sent a quarter period late (an RTL change). Steps: `setup/README.md`,
  "Ethernet pin timing". With the board in hand, add a bring-up checklist
  there: what to probe with the logic analyser (the RX FIFO output,
  `rx_bad_frame_count`, the TX path) and in what order.
- **Check:** under traffic the LED stays dark and the host receives the
  board's orders without CRC errors.
- **Owner:** Victor.

### 2. Code coverage and tool warnings

- **Problem:** two checks the tools can already do are not being used.
  - Code coverage: the benches report which scenarios ran, not which RTL
    lines and branches were never executed.
  - Warnings: nobody has gone through what Vivado reports. The 2026-12-08
    build has 223 CDC-15 and 4 CDC-6 warnings in `report_cdc`, 61
    methodology warnings (DPIR-1 x46, PDRC-190 x8, SYNTH-10 x4, TIMING-47
    x2, TIMING-9 x1), 14 DRC warnings (DSP pipelining), and the warnings in
    the synthesis and implementation logs.
- **Fix:**
  - Coverage: xsim's code coverage (`xelab -cc_type`, merged with `xcrg`)
    in `verif/`, with a short list of lines excluded on purpose.
  - Warnings: read every warning once. Fix it, or write down why it is
    harmless: a waiver with a reason in the constraint file for report
    warnings, a table in `vivado/README.md` for log warnings. Start with
    CDC-15 (the RX FIFO memory feeding the parser).
- **Check:** a coverage report exists and every unexecuted branch is either
  tested or excluded with a reason; every warning of a build is in the list
  of known ones.
- **Owner:** Victor.

### 3. Mutation testing

- **Problem:** each directed check was proven once with a mutant: one RTL
  line broken on a copy, and the bench must fail. The script and the mutants
  are not in the repo, so nobody can re-run them, and a check can stop
  working without anyone noticing.
- **Fix:**
  - Research first: how industry does mutation testing for RTL (how mutants
    are chosen, what tools exist, when they run, what counts as enough) and
    how far a project this size should take it.
  - Then a script and a mutant list in `verif/`, run on demand and before a
    release, never from `run_tb.py`.
- **Check:** every mutant in the list is caught by its bench's own checks; a
  mutant whose line no longer exists is reported, not skipped.
- **Owner:** Victor.

### 4. Latency measurement on the board

- **Problem:** the 212 ns pin-to-pin figure (`rtl/README.md`, data path) is
  simulation only, and the PHY on each side is not in it. Similar PHYs take
  about 330 to 390 ns together; ours publishes no figure, so the cable-to-cable
  latency (estimated 540 to 600 ns) is unknown. The study behind these
  numbers (STAC-T0 terms, PHY survey, published systems, how to score an
  alpha engine) is in a document outside the repo.
- **Fix:** after the first board test.
  - Pin to pin: bring RX data-valid and TX enable out to two header pins and
    measure them with a scope, once per build.
  - Wire to wire: measure the PHY once, with a scope on the cable side or a
    second board as a tap.
  - Put the study's results in `rtl/README.md`: the three scopes (core, pin
    to pin, wire to wire) and which one a number means, the measured PHY
    figure, and the engine score (cycles × clock period).
- **Check:** the scope's pin-to-pin figure matches `integration` T11 within
  the FIFO clock-phase spread (a mismatch is a bug); the PHY figure is in
  `rtl/README.md`.
- **Owner:** Victor.

## Hardware features

### 5. Bigger order book and engine

- **Problem:** 5 assets × 16 levels, 1024 tracked orders (`NUM_ASSETS`,
  `NUM_LEVELS` and `NUM_LIVE_ORDERS` in `ct_pkg.sv`).
  The book is ~10k flip-flops and the slowest stage of the data path (10
  cycles, 44 ns).
- **Fix:** raise `NUM_ASSETS` to 8 and check timing; move the book to block or
  distributed RAM if flip-flops or routing run out. A real increase in depth
  may need a different structure (a heap, for example) instead of the
  shifted sorted array. That is undecided and out of scope for now.
- **Check:** CRV benches pass at the new size, timing met.
- **Owner:** Victor.

### 6. Configurable markets and strategy

- **Problem:** tickers are hardcoded in two places
  (`asset_of` in `portfolio_state.sv`, `ticker_of` in `alpha_engine_core.sv`), and the pair
  strategy trades assets 0/1 (`PAIR_A`, `PAIR_B`).
- **Fix:** one symbol table in `ct_pkg`, later a register (needs item 8).
- **Check:** changing markets needs no RTL edit outside `ct_pkg`.
- **Owner:** Collins.

### 7. 250 MHz and leaner CDC FIFOs

- **Problem:** two limits on speed. Do this item last: it changes clocking
  and reset sequencing, and every latency number measured before it.
  - Clock: the spec asked for 250 MHz; the design runs at 225.
  - Latency: the two clock-crossing FIFOs (`u_rx_fifo` in `commontrader_top.sv`,
    32 entries; `u_tx_fifo`, 128) cost about 20 ns (RX) and 26 ns (TX) of the
    212 ns pin-to-pin latency. The core and TX clocks are made from the RX
    clock, so the three are phase-locked and the FIFOs' synchronisers are not
    strictly needed.
- **Fix:**
  - Clock: first the tight paths listed in `rtl/README.md` (Timing), then a
    placement block for `u_order_book`, then a placer directive sweep.
  - FIFOs: replace each with a phase-aware handoff. The 125 and 225 MHz
    edges line up only every 40 ns, and the closest launch-to-capture gap in
    that pattern is about 0.9 ns, so a plain register crossing can't meet
    timing: transfer only on the safe edges. Test it with `SYNTH=1` (the
    real MMCM makes the core clock from the RX clock); the default benches'
    core clock is free-running.
    The link watchdog must still work: the RX clock stops when the cable is
    pulled. Changes reset sequencing in `clk_rst_gen.sv`.
  - Maybe use 200Mhz board clock instead?
- **Check:** WNS ≥ 0 at 250 MHz; same benches pass; `integration` T11
  (`[LAT]` lines) before and after.
- **Owner:** Victor.

### 8. PCIe register file and OUCH ingress

- **Problem:** risk limits and the kill switch can't be changed from the host
  (FS-10), and the board can't receive OUCH acknowledgements (FS-22/23).
- **Fix:** Owen's design. The limits are already gateway parameters, and the
  parser's UDP port check (`cut_through_parser.sv`, PACKET FILTER) is where an
  ingress path branches off.
- **Check:** Owen's call.
- **Owner:** Owen.

## HW ↔ SW

### 9. Symbol identity

- **Problem:** the SW sends every message with Stock Locate 1, so only the MSFT
  book is used and the pair strategy (assets 0/1) never sees asset 0. The
  market-data CSV has no symbol column.
- **Fix:** add a symbol column in `sw/data_pipeline/src/cmd_L1_to_L3.py` mapped
  to locates 0–4, or item 6. The DB schema (FS-15) may need it too.
- **Check:** `replay` and `board_mirror` run with real symbols.
- **Owner:** SW pipeline + HW.

### 10. Price range

- **Problem:** prices travel as uint32 × 10⁴, so the maximum is $429,496. The
  data peaks at $301,000; a higher price wraps silently.
- **Fix:** bound the feed, or change the scale (`PRICE_W` is shared by every block).
- **Check:** the SW rejects or clamps out-of-range prices.
- **Owner:** both.

### 11. Latency trailer is ignored

- **Problem:** every board order carries 2 bytes of latency after the OUCH
  message (FS-12); the SW decodes the 47-byte message and drops them.
- **Fix:** read the trailer in `OnlineSimulation` and show it in the UI.
- **Check:** the UI shows per-order board latency.
- **Owner:** SW.

### 12. Order acknowledgements

- **Problem:** the SW sends a reply for every order; the board drops it at its
  port filter. Nothing reconciles `UserRefNum`.
- **Fix:** decide whether acks are in scope; the RTL side is item 8.
- **Check:** a team decision written here.
- **Owner:** team.

## Software

### 13. Online mode on native Windows

- **Problem:** the `pymodule` Windows build excludes `online_simulation.cpp`
  (`CT_NO_ONLINE_SIM`), so Windows users need WSL2. `socket_compat.h` now wraps
  Winsock, so the exclusion may no longer be needed.
- **Fix:** try the build without it on Windows.
- **Check:** `make pymodule` with online support builds and runs on Windows.
- **Owner:** SW.

### 14. Compile API is synthesis-only

- **Problem:** `sw/service/src/compile_manager.py` /
  `vivado/scripts/compile_alpha_engine.tcl` do out-of-context synthesis and a
  report only: no full bitstream, partial reconfiguration or JTAG flash.
- **Fix:** add a full-chip flow; check NF-3 (< 80 % utilization) in it.
- **Check:** a student strategy reaches the board from the UI.
- **Owner:** SW.

### 15. Database tables not populated

- **Problem:** `book_snapshots`, `orders` and `order_events` in
  `sw/service/src/db.py` stay empty: `engine_sim.SimulationResult` doesn't expose
  book depth or order lifecycle events. `db.py` also opens a connection per
  call, which won't keep up with per-tick writes.
- **Fix:** extend `orderbook.cpp` / `bindings.cpp` (agree with their owner
  first); batch writes (design doc: every 200 records or 50 ms).
- **Check:** a run fills all six tables.
- **Owner:** SW.

### 16. UI: depth ladder and order blotter

- **Problem:** the L2/L3 ladder (FS-18) and an order-lifecycle blotter aren't built.
- **Fix:** sync with Nikola before starting.
- **Check:** both show live data in an online run.
- **Owner:** Nikola.

### 17. `DatabaseL1Reader` is a stub

- **Problem:** `read_ticks` in `cmd_L1_to_L3.py` is `pass`; only `CSVL1Reader` is used.
- **Fix:** implement it or delete it (tied to item 9 if the pipeline is reworked).
- **Check:** no stub left.
- **Owner:** SW.

## Process

### 18. Most Python code has no tests

- **Problem:** only the bindings are tested (`sw/service/tests/test_bindings.py`,
  in software CI). `routes.py`, `db.py`, `compile_manager.py`,
  `stream_manager.py` and `sw/data_pipeline` have none.
- **Fix:** pytest cases for the routes and the DB first.
- **Check:** software CI runs them.
- **Owner:** SW.

### 19. Requirements table and release checklist

- **Problem:** the design report's requirements (FS-1 to FS-23) appear only
  in scattered comments; 9 of them are cited nowhere in the repo. Nothing
  says which test proves which requirement, or what "ready to release"
  means.
- **Fix:** a table in `verif/README.md`: requirement, the bench check that
  proves it, or "board only" / "not built". Under it a short release
  checklist: regression green, 20 random seeds, coverage reviewed, timing
  met, no new warnings (item 2), mutants caught (item 3).
- **Check:** every FS requirement has a row.
- **Owner:** HW.
