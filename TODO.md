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
| 1  | [Bigger order book and engine](#1-bigger-order-book-and-engine)                         | HW feature | Victor  |
| 2  | [Configurable markets and strategy](#2-configurable-markets-and-strategy)               | HW feature | Collins |
| 3  | [PCIe register file and OUCH ingress](#3-pcie-register-file-and-ouch-ingress)           | HW feature | Owen    |
| 4  | [Max position check](#4-max-position-check)                                             | HW feature | HW      |
| 5  | [Requirements table and release checklist](#5-requirements-table-and-release-checklist) | HW process | HW      |
| 6  | [250 MHz and leaner CDC FIFOs](#6-250-mhz-and-leaner-cdc-fifos)                         | HW timing  | Victor  |
| 7  | [Latency measurement on the board](#7-latency-measurement-on-the-board)                 | HW test    | HW      |
| 8  | [Symbol identity](#8-symbol-identity)                                                   | HW ↔ SW    | SW + HW |
| 9  | [Price range](#9-price-range)                                                           | HW ↔ SW    | SW + HW |
| 10 | [Order acknowledgements](#10-order-acknowledgements)                                    | HW ↔ SW    | SW + HW |
| 11 | [Latency trailer is ignored](#11-latency-trailer-is-ignored)                            | SW         | SW      |
| 12 | [Online mode on native Windows](#12-online-mode-on-native-windows)                      | SW         | SW      |
| 13 | [Compile API is synthesis-only](#13-compile-api-is-synthesis-only)                      | SW         | SW      |
| 14 | [Database tables not populated](#14-database-tables-not-populated)                      | SW         | SW      |
| 15 | [UI: depth ladder and order blotter](#15-ui-depth-ladder-and-order-blotter)             | SW         | Nikola  |
| 16 | [`DatabaseL1Reader` is a stub](#16-databasel1reader-is-a-stub)                          | SW         | SW      |
| 17 | [Most Python code has no tests](#17-most-python-code-has-no-tests)                      | SW         | SW      |

---

## Hardware features

### 1. Bigger order book and engine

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

### 2. Configurable markets and strategy

- **Problem:** tickers are hardcoded in two places
  (`asset_of` in `portfolio_state.sv`, `ticker_of` in `alpha_engine_core.sv`), and the pair
  strategy trades assets 0/1 (`PAIR_A`, `PAIR_B`).
- **Fix:** one symbol table in `ct_pkg`, later a register (needs item 3).
- **Check:** changing markets needs no RTL edit outside `ct_pkg`.
- **Owner:** Collins.

### 3. PCIe register file and OUCH ingress

- **Problem:** risk limits and the kill switch can't be changed from the host
  (FS-10), and the board can't receive OUCH acknowledgements (FS-22/23).
- **Fix:** Owen's design. The limits are already gateway parameters, and the
  parser's UDP port check (`cut_through_parser.sv`, PACKET FILTER) is where an
  ingress path branches off.
- **Check:** Owen's call.
- **Owner:** Owen.

### 4. Max position check

- **Problem:** the risk gateway caps each order (`MAX_QTY` 10,000 shares,
  `MAX_ORDER_VAL` 1,000,000) but not a position. `portfolio_state` divides
  with 32-bit operands (`DIV_BITS`), so once a position's total value reaches
  2^32 (about 4,300 maximum-value orders one way) its average entry price and
  realized profit are wrong. Bench repro: buy 100,003 @ 200,001 gives an
  average of 28,207.
- **Fix:** a per-asset position limit in `pre_trade_risk_gateway`, set so a
  position's value stays below 2^32. A 64-bit divider is the other way, but it
  takes about 64 cycles (trades can arrive about 70 apart) and the portfolio
  paths have little timing slack.
- **Check:** a bench order that would take a position past the limit is
  rejected, and a mutant that removes the check is caught.
- **Owner:** HW.

## Hardware process

### 5. Requirements table and release checklist

- **Problem:** the design report's requirements (FS-1 to FS-23) appear only
  in scattered comments; 9 of them are cited nowhere in the repo. Nothing
  says which test proves which requirement, or what "ready to release"
  means.
- **Fix:** a table in `verif/README.md`: requirement, the bench check that
  proves it, or "board only" / "not built". Under it a short release
  checklist: regression green, 20 random seeds, coverage reviewed, timing
  met, no new warnings (`vivado/scripts/check_warnings.py`), mutants caught (`verif/mutate.py`).
- **Check:** every FS requirement has a row.
- **Owner:** HW.

## Hardware timing and testing

### 6. 250 MHz and leaner CDC FIFOs

- **Problem:** the spec asked for 250 MHz; the core runs at 225. The two
  clock-crossing FIFOs cost about 45 of the 212 ns pin to pin, though all
  three clocks are phase-locked to the RX clock.
- **Fix:** close the tight paths in `rtl/README.md` (Timing), then floorplan
  `u_order_book`, or use the 200 MHz board clock. Replace each FIFO with a
  handoff on the safe edges only (the closest edge pair is 0.9 ns apart),
  keeping the link watchdog working. Vivado's DSP pipelining warnings only
  matter here.
- **Check:** WNS ≥ 0 at 250 MHz, benches pass with `SYNTH=1`, `integration`
  T11 before and after.
- **Owner:** Victor.

### 7. Latency measurement on the board

- **Problem:** firms quote STAC-T0 latency: on the wire, minimum and maximum.
  We have pin to pin from simulation only (212 ns) and wire to wire as an
  estimate (540 to 600 ns); our PHY publishes no figure.
- **Fix:** a debug build with a Vivado ILA, no scope needed. Probe RX
  data-valid and TX enable for pin to pin. For the PHY, use the JL2121's
  external loopback (datasheet 5.2.5: an RJ-45 stub plus MDIO writes, so a
  small MDIO writer and a test-frame key). The first session also checks
  that frames get through (`setup/README.md`, "Ethernet pin timing").
- **Check:** pin to pin matches `integration` T11; both measured figures
  replace the estimates in `rtl/README.md`, "How fast is it".
- **Owner:** HW.

## HW ↔ SW

### 8. Symbol identity

- **Problem:** the SW sends every message with Stock Locate 1, so only the MSFT
  book is used and the pair strategy (assets 0/1) never sees asset 0. The
  market-data CSV has no symbol column.
- **Fix:** add a symbol column in `sw/data_pipeline/src/cmd_L1_to_L3.py` mapped
  to locates 0–4, or item 2. The DB schema (FS-15) may need it too.
- **Check:** `replay` and `board_mirror` run with real symbols.
- **Owner:** SW + HW.

### 9. Price range

- **Problem:** prices travel as uint32 × 10⁴, so the maximum is $429,496. The
  data peaks at $301,000; a higher price wraps silently.
- **Fix:** bound the feed, or change the scale (`PRICE_W` is shared by every block).
- **Check:** the SW rejects or clamps out-of-range prices.
- **Owner:** SW + HW.

### 10. Order acknowledgements

- **Problem:** the SW sends a reply for every order; the board drops it at its
  port filter. Nothing reconciles `UserRefNum`.
- **Fix:** decide whether acks are in scope; the RTL side is item 3.
- **Check:** a team decision written here.
- **Owner:** SW + HW.

## Software

### 11. Latency trailer is ignored

- **Problem:** every board order carries 2 bytes of latency after the OUCH
  message (FS-12); the SW decodes the 47-byte message and drops them.
- **Fix:** read the trailer in `OnlineSimulation` and show it in the UI. A
  host-side delta (timestamp before send, after receive) is a different
  number: it measures the OS network stack, tens of µs with µs of jitter. Show
  it only as "host round trip", never as board latency.
- **Check:** the UI shows per-order board latency.
- **Owner:** SW.

### 12. Online mode on native Windows

- **Problem:** the `pymodule` Windows build excludes `online_simulation.cpp`
  (`CT_NO_ONLINE_SIM`), so Windows users need WSL2. `socket_compat.h` now wraps
  Winsock, so the exclusion may no longer be needed.
- **Fix:** try the build without it on Windows.
- **Check:** `make pymodule` with online support builds and runs on Windows.
- **Owner:** SW.

### 13. Compile API is synthesis-only

- **Problem:** `sw/service/src/compile_manager.py` /
  `vivado/scripts/compile_alpha_engine.tcl` do out-of-context synthesis and a
  report only: no full bitstream, partial reconfiguration or JTAG flash.
- **Fix:** add a full-chip flow; check NF-3 (< 80 % utilization) in it.
- **Check:** a student strategy reaches the board from the UI.
- **Owner:** SW.

### 14. Database tables not populated

- **Problem:** `book_snapshots`, `orders` and `order_events` in
  `sw/service/src/db.py` stay empty: `engine_sim.SimulationResult` doesn't expose
  book depth or order lifecycle events. `db.py` also opens a connection per
  call, which won't keep up with per-tick writes.
- **Fix:** extend `orderbook.cpp` / `bindings.cpp` (agree with their owner
  first); batch writes (design doc: every 200 records or 50 ms).
- **Check:** a run fills all six tables.
- **Owner:** SW.

### 15. UI: depth ladder and order blotter

- **Problem:** the L2/L3 ladder (FS-18) and an order-lifecycle blotter aren't built.
- **Fix:** sync with Nikola before starting.
- **Check:** both show live data in an online run.
- **Owner:** Nikola.

### 16. `DatabaseL1Reader` is a stub

- **Problem:** `read_ticks` in `cmd_L1_to_L3.py` is `pass`; only `CSVL1Reader` is used.
- **Fix:** implement it or delete it (tied to item 8 if the pipeline is reworked).
- **Check:** no stub left.
- **Owner:** SW.

### 17. Most Python code has no tests

- **Problem:** only the bindings are tested (`sw/service/tests/test_bindings.py`,
  in software CI). `routes.py`, `db.py`, `compile_manager.py`,
  `stream_manager.py` and `sw/data_pipeline` have none.
- **Fix:** pytest cases for the routes and the DB first.
- **Check:** software CI runs them.
- **Owner:** SW.
