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

| # | Item | Area | Owner |
|---|---|---|---|
| 1 | [Timing margin at 225 MHz](#1-timing-margin-at-225-mhz) | HW timing | Victor |
| 2 | [RGMII timing margin](#2-rgmii-timing-margin) | HW timing | HW |
| 3 | [Testbench gaps](#3-testbench-gaps) | HW test | Victor |
| 4 | [Bigger order book and engine](#4-bigger-order-book-and-engine) | HW feature | Victor |
| 5 | [Configurable markets and strategy](#5-configurable-markets-and-strategy) | HW feature | Collins |
| 6 | [250 MHz and leaner CDC FIFOs](#6-250-mhz-and-leaner-cdc-fifos) | HW timing | Victor |
| 7 | [PCIe register file and OUCH ingress](#7-pcie-register-file-and-ouch-ingress) | HW feature | Owen |
| 8 | [Small hardware cleanups](#8-small-hardware-cleanups) | HW cleanup | HW |
| 9 | [Symbol identity](#9-symbol-identity) | HW ↔ SW | SW + HW |
| 10 | [Price range](#10-price-range) | HW ↔ SW | both |
| 11 | [Latency trailer is ignored](#11-latency-trailer-is-ignored) | HW ↔ SW | SW |
| 12 | [Order acknowledgements](#12-order-acknowledgements) | HW ↔ SW | team |
| 13 | [Online mode on native Windows](#13-online-mode-on-native-windows) | SW | SW |
| 14 | [Compile API is synthesis-only](#14-compile-api-is-synthesis-only) | SW | SW |
| 15 | [Database tables not populated](#15-database-tables-not-populated) | SW | SW |
| 16 | [UI: depth ladder and order blotter](#16-ui-depth-ladder-and-order-blotter) | SW | Nikola |
| 17 | [`DatabaseL1Reader` is a stub](#17-databasel1reader-is-a-stub) | SW | SW |
| 18 | [No CI for the RTL](#18-no-ci-for-the-rtl) | process | team |
| 19 | [Most Python code has no tests](#19-most-python-code-has-no-tests) | process | SW |
| 20 | [CODEOWNERS is placeholders](#20-codeowners-is-placeholders) | process | team |
| 21 | [RTL and testbench readability](#21-rtl-and-testbench-readability) | HW cleanup | HW |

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

### 1. Timing margin at 225 MHz
- **Problem:** the 2026-12-08 build meets timing with almost nothing to
  spare: WNS +0.072 ns (parser checksum adder, `pkt_idx` → `csum_acc`, 12
  logic levels) and WHS +0.021 ns (order book load, `book` → `sel`). Three
  people are about to add logic; the first change that fails timing will be
  hard to pin on anyone.
- **Fix:** do this before the feature work. The slow path is a 16-bit
  compare on `pkt_idx` (is this the UDP length byte?) feeding the 32-bit
  checksum add. Register that flag one byte earlier so the add starts from a
  flop; split the add itself only if that isn't enough. Hold is fixed by the
  router: don't add logic for it.
- **Check:** WNS ≥ +0.1 ns and WHS ≥ +0.05 ns on two builds.
- **Owner:** Victor.

### 2. RGMII timing margin
- **Problem:** the pin constraints use preliminary JL2121 datasheet numbers and
  assume matched board traces. `RX_IDELAY_TAPS` is 11 (setup 0.469 ns, hold
  0.405 ns in the 2026-12-08 build). Neither the constraints nor that tap has
  been on a board. If they're wrong, most received frames fail CRC
  (`frame_bad` from the parser).
- **Fix:** sweep the tap around 11 if the board shows bad frames.
- **Check:** no bad frames on the board.
- **Owner:** HW.

### 3. Testbench gaps
- **Problem:** what the benches still don't check.
  - The top-level benches accept any latency up to a whole frame time, so a
    slow one-message frame passes (`integration` T11 checks the stage counts
    for one Add only).
  - `integration_crv +STALE_REFS=0 +SEED=3` misses one coverage bin
    (`cg_msg.x_depth`).
  - The mutants that proved the directed checks (one RTL line broken, bench
    must fail) are not in the repo, so nobody can re-run them.
  - `axis_cdc_fifo`'s full/empty guards are checked on internal signals only:
    the inner FIFO guards the same thing, so the bug can't be seen at the
    ports.
- **Fix:** a per-frame latency bound; a constraint for the missing bin; a
  `sim/mutants.sh` with a mutant list, run on demand.
- **Check:** each new check fails on a copy of the RTL with that bug.
- **Owner:** Victor.

## Hardware features

### 4. Bigger order book and engine
- **Problem:** 5 assets × 16 levels, 1024 tracked orders (`ct_pkg.sv:27-30`).
  The book is ~10k flip-flops and the slowest stage of the data path (10
  cycles, 44 ns).
- **Fix:** raise `NUM_ASSETS` to 8 and check timing; move the book to block or
  distributed RAM if flip-flops or routing run out. A real increase in depth
  may need a different structure (a heap, for example) instead of the
  shifted sorted array. That is undecided and out of scope for now.
- **Check:** CRV benches pass at the new size, timing met.
- **Owner:** Victor.

### 5. Configurable markets and strategy
- **Problem:** tickers are hardcoded in two places
  (`portfolio_state.sv:32-40`, `alpha_engine_core.sv:124-128`), and the pair
  strategy trades assets 0/1 (`PAIR_A`, `PAIR_B`).
- **Fix:** one symbol table in `ct_pkg`, later a register (needs item 7).
- **Check:** changing markets needs no RTL edit outside `ct_pkg`.
- **Owner:** Collins.

### 6. 250 MHz and leaner CDC FIFOs
- **Problem:** two limits on speed. Do this item last: it changes clocking
  and reset sequencing, and every latency number measured before it.
  - Clock: the spec asked for 250 MHz; the design runs at 225.
  - Latency: the two clock-crossing FIFOs (`commontrader_top.sv:273` RX, 32
    entries; `:506` TX, 128) cost about 20 ns (RX) and 26 ns (TX) of the
    212 ns pin-to-pin latency. The core and TX clocks are made from the RX
    clock, so the three are phase-locked and the FIFOs' synchronisers are not
    strictly needed.
- **Fix:**
  - Clock: after "Timing margin at 225 MHz", a placement block for
    `u_order_book`, then a placer directive sweep.
  - FIFOs: replace each with a phase-aware handoff. The 125 and 225 MHz
    edges line up only every 40 ns, and the closest launch-to-capture gap in
    that pattern is about 0.9 ns, so a plain register crossing can't meet
    timing: transfer only on the safe edges. Before that, make the
    simulation's core clock follow the RX clock (it is free-running today).
    The link watchdog must still work: the RX clock stops when the cable is
    pulled. Changes reset sequencing in `clk_rst_gen.sv`.
- **Check:** WNS ≥ 0 at 250 MHz; same benches pass; `integration` T11
  (`[LAT]` lines) before and after.
- **Owner:** Victor.

### 7. PCIe register file and OUCH ingress
- **Problem:** risk limits and the kill switch can't be changed from the host
  (FS-10), and the board can't receive OUCH acknowledgements (FS-22/23).
- **Fix:** Owen's design. The limits are already gateway parameters, and the
  parser's UDP port check (`cut_through_parser.sv`, PACKET FILTER) is where an
  ingress path branches off.
- **Check:** Owen's call.
- **Owner:** Owen.

### 8. Small hardware cleanups
- **Problem:** `sw/ui/src/lib/defaultAlphaEngineSource.js` holds an old copy
  of `alpha_engine_core.sv`, from before the rate limit and the cooldown
  counter.
- **Fix:** regenerate it from the RTL.
- **Check:** the UI's default engine compiles against the current `ct_pkg`.
- **Owner:** SW, with HW.

## HW ↔ SW

### 9. Symbol identity
- **Problem:** the SW sends every message with Stock Locate 1, so only the MSFT
  book is used and the pair strategy (assets 0/1) never sees asset 0. The
  market-data CSV has no symbol column.
- **Fix:** add a symbol column in `sw/data_pipeline/src/cmd_L1_to_L3.py` mapped
  to locates 0–4, or item 5. The DB schema (FS-15) may need it too.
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
- **Fix:** decide whether acks are in scope; the RTL side is item 7.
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

### 18. No CI for the RTL
- **Problem:** xsim needs a Vivado install, which GitHub runners don't have.
- **Fix:** a self-hosted runner; until then run `./sim/run_all_tb.sh` before
  pushing RTL changes.
- **Check:** PRs touching `rtl/` or `tb/` show an RTL check.
- **Owner:** team.

### 19. Most Python code has no tests
- **Problem:** only the bindings are tested (`sw/service/tests/test_bindings.py`,
  in software CI). `routes.py`, `db.py`, `compile_manager.py`,
  `stream_manager.py` and `sw/data_pipeline` have none.
- **Fix:** pytest cases for the routes and the DB first.
- **Check:** software CI runs them.
- **Owner:** SW.

### 20. CODEOWNERS is placeholders
- **Problem:** `.github/CODEOWNERS` lists `@owner-alpha` and friends, and paths
  that no longer exist (`/sw/market_sim/`, `/sw/api/`).
- **Fix:** fill in real usernames and paths, or delete the file.
- **Check:** PRs get reviewers assigned automatically.
- **Owner:** team.

### 21. RTL and testbench readability
- **Problem:** much of `rtl/` and `tb/` is hard to read. Comments are long,
  repeat the code, and narrate timing-closure history ("ROUND 4", "ROUND 19")
  in the middle of the logic: `order_book_array.sv` is about 60 % comment
  lines. Naming, formatting and reset style differ from file to file, and
  some blocks keep dead or commented-out code.
- **Fix:** a refactor with no change in behaviour, one module per commit:
  - comments say what a block does and why, in a few lines; the
    timing-closure history moves to `rtl/README.md` (Timing) or git history;
  - one style for names, resets, `always_ff` / `always_comb` and module
    headers, written down in `rtl/README.md`;
  - long processes split into named pieces; magic numbers become parameters;
    dead code removed;
  - the same pass over the testbenches: shared tasks in `ct_tb_pkg.sv`, one
    layout for checks and summaries.
  Keep every `max_fanout` attribute and register stage: they are there for
  timing, even where the comment explaining them goes.
- **Check:** `./sim/run_all_tb.sh` passes with identical check counts before
  and after each commit, and a build still meets timing.
- **Owner:** HW.
