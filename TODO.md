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
| 0 | [Replace loses the new order](#0-replace-loses-the-new-order) | HW bug | HW |
| 1 | [Modify/delete of a missing price clobbers a level](#1-modifydelete-of-a-missing-price-clobbers-a-level) | HW bug | HW |
| 2 | [Token bucket breaks at 32+ tokens](#2-token-bucket-breaks-at-32-tokens) | HW bug | HW |
| 3 | [Alpha rate limit uses a wrapping timestamp](#3-alpha-rate-limit-uses-a-wrapping-timestamp) | HW bug | HW |
| 4 | [Orders can leave before a bad frame is detected](#4-orders-can-leave-before-a-bad-frame-is-detected) | HW bug | HW |
| 5 | [Parser takes 7 cycles, FS-2 says 1](#5-parser-takes-7-cycles-fs-2-says-1) | HW spec | HW |
| 6 | [Board test of this branch](#6-board-test-of-this-branch) | HW test | HW |
| 7 | [RGMII timing margin](#7-rgmii-timing-margin) | HW timing | HW |
| 8 | [Timing margin, then 250 MHz](#8-timing-margin-then-250-mhz) | HW timing | HW |
| 9 | [Testbench gaps](#9-testbench-gaps) | HW test | HW |
| 10 | [Bigger order book and engine](#10-bigger-order-book-and-engine) | HW feature | HW |
| 11 | [Configurable markets and strategy](#11-configurable-markets-and-strategy) | HW feature | HW |
| 12 | [Leaner CDC FIFOs](#12-leaner-cdc-fifos) | HW feature | HW |
| 13 | [PCIe register file and OUCH ingress](#13-pcie-register-file-and-ouch-ingress) | HW feature | Owen |
| 14 | [Small hardware cleanups](#14-small-hardware-cleanups) | HW cleanup | HW |
| 15 | [Symbol identity](#15-symbol-identity) | HW ↔ SW | SW + HW |
| 16 | [Price range](#16-price-range) | HW ↔ SW | both |
| 17 | [Latency trailer is ignored](#17-latency-trailer-is-ignored) | HW ↔ SW | SW |
| 18 | [Order acknowledgements](#18-order-acknowledgements) | HW ↔ SW | team |
| 19 | [Online mode on native Windows](#19-online-mode-on-native-windows) | SW | SW |
| 20 | [Compile API is synthesis-only](#20-compile-api-is-synthesis-only) | SW | SW |
| 21 | [Database tables not populated](#21-database-tables-not-populated) | SW | SW |
| 22 | [UI: depth ladder and order blotter](#22-ui-depth-ladder-and-order-blotter) | SW | Nikola |
| 23 | [`DatabaseL1Reader` is a stub](#23-databasel1reader-is-a-stub) | SW | SW |
| 24 | [No CI for the RTL](#24-no-ci-for-the-rtl) | process | team |
| 25 | [Most Python code has no tests](#25-most-python-code-has-no-tests) | process | SW |
| 26 | [CODEOWNERS is placeholders](#26-codeowners-is-placeholders) | process | team |

Two things look like bugs but are **by design**: the risk gateway allows
**1,000 orders/s** sustained (1 token per ms, burst of 16), so don't quote the
1 Gb/s wire ceiling as the order rate; and orders approved while the TX path is
busy are dropped and counted (`order_drop_count`, LED3), because the gateway
has no back-pressure.

---

## Hardware bugs

### 0. Replace loses the new order
- **Problem:** the parser turns an ITCH Replace (`U`) into DELETE + ADD on
  back-to-back cycles, but the order book only accepts an update when idle. The
  ADD is dropped, so the old price level disappears and the new one never
  appears. Not hit today: the SW sends only `A` and `X`.
- **Fix:** make the parser wait for `book_busy` before the ADD (fits the
  21-cycle budget), or add a one-entry buffer in the book. Needs a build.
- **Check:** `./sim/run_all_tb.sh integration_crv +REPLACE_PCT=20` passes
  (today: P1 fails and SVA `a_tvalid_idle` fires).
- **Owner:** HW.

### 1. Modify/delete of a missing price clobbers a level
- **Problem:** MODIFY and DELETE reuse ADD's search. If the price isn't in the
  book they hit whatever level sits at the insertion point. Happens when an
  order was pushed past level 16 and later cancelled, or when two orders share
  a price. Not hit by today's feed (at most 2 live orders).
- **Fix:** do nothing on MODIFY/DELETE without an exact match (`cmp_exact`).
  Shared prices need per-level order counts.
- **Check:** `./sim/run_all_tb.sh integration_crv +STALE_REFS=1` passes.
- **Owner:** HW.

### 2. Token bucket breaks at 32+ tokens
- **Problem:** `pre_trade_risk_gateway.sv` keeps the bucket in 5 bits. With
  `RATE_TOKENS` ≥ 32 the limiter misbehaves (32 or 64: one order per refill;
  1000: almost no limit). The board uses 16, but `replay` uses 1000 to "turn
  the limiter off" and doesn't get that.
- **Fix:** size the arithmetic from `$clog2(RATE_TOKENS)`; or add an
  elaboration check `RATE_TOKENS <= 31` and give `replay` ≤ 31 tokens with a
  faster refill.
- **Check:** a `risk_gateway_tb` case with `RATE_TOKENS = 32` (doesn't exist yet).
- **Owner:** HW.

### 3. Alpha rate limit uses a wrapping timestamp
- **Problem:** `alpha_engine_core.sv` checks `(now - last_trade) > RATE_LIMIT`
  on a 16-bit counter that wraps every 291 µs. A trade that comes
  k × 291 µs + 0–111 µs after the previous one is blocked: about 38 % of
  eligible orders at `SCALE=1.0`, at random.
- **Fix:** a per-asset cooldown counter (load `RATE_LIMIT` on a trade, allow at
  0). Needs a build (timing-critical cone).
- **Check:** a rate-limit test in `alpha_engine_tb` (none today);
  `board_mirror`'s golden file will change.
- **Owner:** HW.

### 4. Orders can leave before a bad frame is detected
- **Problem:** the gateway drops orders for 64 cycles after `rx_error` or
  `parser_error`. That catches the order from a frame's last message, but an
  order from an earlier message in the same frame may already be sent. Not hit
  today: the SW sends one message per frame.
- **Fix:** hold orders while an RX frame is in flight (holding until the frame
  ends would break FS-1).
- **Check:** an `integration_crv` case with corrupt multi-message frames (none yet).
- **Owner:** HW.

### 5. Parser takes 7 cycles, FS-2 says 1
- **Problem:** last ITCH byte → book update is 7 cycles (order-table BRAM read,
  a register stage, two arithmetic stages). Add orders don't need the table
  but take the same path.
- **Fix:** restate FS-2, or add a ~2-cycle path for Add orders only.
- **Check:** `parser` bench P-i prints the latency per message type.
- **Owner:** HW.

## Hardware testing and timing

### 6. Board test of this branch
- **Problem:** several things are verified only in simulation or STA:
  recovery after a cable unplug (the link watchdog in `clk_rst_gen.sv`),
  `DST_MAC` with a second network card, the RGMII pin constraints, and the
  full chain against `board_mirror`.
- **Fix:** follow `setup/README.md`; pull and replug the cable and check LED1
  and trades; capture with `tcpdump`, decode with `sim/tools/ouch_decode`, and
  compare with `sim/board_mirror/golden.txt`.
- **Check:** all of the above work on the board; write down what didn't.
- **Owner:** HW.

### 7. RGMII timing margin
- **Problem:** the pin constraints use preliminary JL2121 datasheet numbers and
  assume matched board traces. RX hold margin is 0.200 ns at IDELAY tap 8.
  If they're wrong, most received frames fail CRC (`rx_error`).
- **Fix:** set `RX_IDELAY_TAPS` to 11 (`commontrader_top.sv:41`, 0.469 /
  0.405 ns, the most balanced) on the next build; sweep around it if the board
  still shows errors.
- **Check:** STA on the next build; no `rx_error` on the board.
- **Owner:** HW.

### 8. Timing margin, then 250 MHz
- **Problem:** the worst path is +0.006 ns (`portfolio_state.sv:134-141`,
  position update), so the next RTL change may fail timing. The spec asked for
  250 MHz; the design runs at 225.
- **Fix:** register `net_position` and `quantity` one stage earlier (one more
  cycle of portfolio latency). For 250 MHz: a placement block for
  `u_order_book`, then a placer directive sweep.
- **Check:** WNS ≥ +0.1 ns on two builds; or WNS ≥ 0 at 250 MHz.
- **Owner:** HW.

### 9. Testbench gaps
- **Problem:** these bugs pass the bench's own checks; only the SVA checkers
  catch them. `cdc_fifo`: write when full, read when empty. `parser`:
  `parser_error` on the wrong cycle. `order_book`: `book_busy` stuck,
  `tob_updated` on the wrong asset. `risk_gateway`: output data from the wrong
  pipeline stage; the bucket never saturates. `tx_gen`: `tlast` while idle.
  `clk_rst_gen`: reset released off the clock edge. `alpha_engine_tb` has no
  cash-gate or rate-limit test.
- **Fix:** add a directed check for each to its bench.
- **Check:** a copy of the RTL with that bug fails the bench's own summary
  line, not just SVA.
- **Owner:** HW.

## Hardware features

### 10. Bigger order book and engine
- **Problem:** 5 assets × 16 levels, 1024 tracked orders (`ct_pkg.sv:27-30`).
  The book is ~10k flip-flops; the chip is 6.5 % used.
- **Fix:** raise `NUM_ASSETS` to 8 and check timing; move the book to block or
  distributed RAM if flip-flops or routing run out.
- **Check:** CRV benches pass at the new size, timing met.
- **Owner:** HW.

### 11. Configurable markets and strategy
- **Problem:** tickers are hardcoded in two places
  (`portfolio_state.sv:32-40`, `alpha_engine_core.sv:124-128`), and the pair
  strategy trades assets 0/1 (`PAIR_A`, `PAIR_B`).
- **Fix:** one symbol table in `ct_pkg`, later a register (needs item 13).
- **Check:** changing markets needs no RTL edit outside `ct_pkg`.
- **Owner:** HW.

### 12. Leaner CDC FIFOs
- **Problem:** two clock-crossing FIFOs (`commontrader_top.sv:268` RX, 32
  entries; `:484` TX, 128) add latency and logic.
- **Fix:** run the parser front end in the RX clock domain, shrink the FIFOs,
  or use a different crossing. Changes reset sequencing in `clk_rst_gen.sv`.
- **Check:** same benches pass; per-packet latency measured before and after.
- **Owner:** HW.

### 13. PCIe register file and OUCH ingress
- **Problem:** risk limits and the kill switch can't be changed from the host
  (FS-10), and the board can't receive OUCH acknowledgements (FS-22/23).
- **Fix:** Owen's design. The limits are already gateway parameters, and the
  parser's UDP port check (`cut_through_parser.sv`, PACKET FILTER) is where an
  ingress path branches off.
- **Check:** Owen's call.
- **Owner:** Owen.

### 14. Small hardware cleanups
- **Problem:** loose ends: the empty `vivado/constraints/bitstream_drc_waivers.xdc`
  (and its project entry); the RX MAC matches preamble bytes without checking
  `sdr_data_valid` (harmless today); the gateway's `RATE_PERIOD` default
  (225_000) could be `CORE_CLK_HZ / 1000`; `sw/ui/src/lib/defaultAlphaEngineSource.js`
  holds an old copy of `alpha_engine_core.sv`.
- **Fix:** delete, gate, derive, regenerate.
- **Check:** benches still pass.
- **Owner:** HW (the UI copy with SW).

## HW ↔ SW

### 15. Symbol identity
- **Problem:** the SW sends every message with Stock Locate 1, so only the MSFT
  book is used and the pair strategy (assets 0/1) never sees asset 0. The
  market-data CSV has no symbol column.
- **Fix:** add a symbol column in `sw/data_pipeline/src/cmd_L1_to_L3.py` mapped
  to locates 0–4, or item 11. The DB schema (FS-15) may need it too.
- **Check:** `replay` and `board_mirror` run with real symbols.
- **Owner:** SW pipeline + HW.

### 16. Price range
- **Problem:** prices travel as uint32 × 10⁴, so the maximum is $429,496. The
  data peaks at $301,000; a higher price wraps silently.
- **Fix:** bound the feed, or change the scale (`PRICE_W` is shared by every block).
- **Check:** the SW rejects or clamps out-of-range prices.
- **Owner:** both.

### 17. Latency trailer is ignored
- **Problem:** every board order carries 2 bytes of latency after the OUCH
  message (FS-12); the SW decodes the 47-byte message and drops them.
- **Fix:** read the trailer in `OnlineSimulation` and show it in the UI.
- **Check:** the UI shows per-order board latency.
- **Owner:** SW.

### 18. Order acknowledgements
- **Problem:** the SW sends a reply for every order; the board drops it at its
  port filter. Nothing reconciles `UserRefNum`.
- **Fix:** decide whether acks are in scope; the RTL side is item 13.
- **Check:** a team decision written here.
- **Owner:** team.

## Software

### 19. Online mode on native Windows
- **Problem:** the `pymodule` Windows build excludes `online_simulation.cpp`
  (`CT_NO_ONLINE_SIM`), so Windows users need WSL2. `socket_compat.h` now wraps
  Winsock, so the exclusion may no longer be needed.
- **Fix:** try the build without it on Windows.
- **Check:** `make pymodule` with online support builds and runs on Windows.
- **Owner:** SW.

### 20. Compile API is synthesis-only
- **Problem:** `sw/service/src/compile_manager.py` /
  `vivado/scripts/compile_alpha_engine.tcl` do out-of-context synthesis and a
  report only: no full bitstream, partial reconfiguration or JTAG flash.
- **Fix:** add a full-chip flow; check NF-3 (< 80 % utilization) in it.
- **Check:** a student strategy reaches the board from the UI.
- **Owner:** SW.

### 21. Database tables not populated
- **Problem:** `book_snapshots`, `orders` and `order_events` in
  `sw/service/src/db.py` stay empty: `engine_sim.SimulationResult` doesn't expose
  book depth or order lifecycle events. `db.py` also opens a connection per
  call, which won't keep up with per-tick writes.
- **Fix:** extend `orderbook.cpp` / `bindings.cpp` (agree with their owner
  first); batch writes (design doc: every 200 records or 50 ms).
- **Check:** a run fills all six tables.
- **Owner:** SW.

### 22. UI: depth ladder and order blotter
- **Problem:** the L2/L3 ladder (FS-18) and an order-lifecycle blotter aren't built.
- **Fix:** sync with Nikola before starting.
- **Check:** both show live data in an online run.
- **Owner:** Nikola.

### 23. `DatabaseL1Reader` is a stub
- **Problem:** `read_ticks` in `cmd_L1_to_L3.py` is `pass`; only `CSVL1Reader` is used.
- **Fix:** implement it or delete it (tied to item 15 if the pipeline is reworked).
- **Check:** no stub left.
- **Owner:** SW.

## Process

### 24. No CI for the RTL
- **Problem:** xsim needs a Vivado install, which GitHub runners don't have.
- **Fix:** a self-hosted runner; until then run `./sim/run_all_tb.sh` before
  pushing RTL changes.
- **Check:** PRs touching `rtl/` or `tb/` show an RTL check.
- **Owner:** team.

### 25. Most Python code has no tests
- **Problem:** only the bindings are tested (`sw/service/tests/test_bindings.py`,
  in software CI). `routes.py`, `db.py`, `compile_manager.py`,
  `stream_manager.py` and `sw/data_pipeline` have none.
- **Fix:** pytest cases for the routes and the DB first.
- **Check:** software CI runs them.
- **Owner:** SW.

### 26. CODEOWNERS is placeholders
- **Problem:** `.github/CODEOWNERS` lists `@owner-alpha` and friends, and paths
  that no longer exist (`/sw/market_sim/`, `/sw/api/`).
- **Fix:** fill in real usernames and paths, or delete the file.
- **Check:** PRs get reviewers assigned automatically.
- **Owner:** team.
