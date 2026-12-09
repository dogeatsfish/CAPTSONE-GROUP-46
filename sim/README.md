# Simulation and Verification

Every testbench runs on Vivado's **xsim** (Vivado 2025.2). Put its tools on
`PATH` first, e.g. Git Bash on Windows:
`export PATH="/c/AMDDesignTools/2025.2/Vivado/bin:$PATH"`.

```bash
./sim/run_all_tb.sh                     # all 15 benches, about 11 minutes (6 of them board_mirror)
./sim/run_all_tb.sh --quick             # skip the slow bench (board_mirror): about 5 minutes
./sim/run_all_tb.sh --quick -j 2        # two benches at a time: about 4 minutes
./sim/run_all_tb.sh parser order_book   # just these
./sim/run_all_tb.sh +SEED=42            # pass a plusarg to every bench
./sim/regression_crv.sh                 # both random benches, seeds 1..20, with coverage
./sim/run_xsim.sh parser --gui          # build one bench, open the waveform viewer
```

A bench **passes** when its last line says `N checks, 0 failures` and its log
has no `[SVA-FAIL]`. No summary line counts as a failure, so a bench that
silently stops checking can't look green. Logs: `sim/logs/xsim/<bench>.log`.
The summary table shows the seconds each bench took.

- `--quick` is for everyday edits. Its last line says it was not a full
  regression; run the full set before a commit that touches `rtl/` or `tb/`.
- `-j N` runs N benches at once (at most 4). Each bench is several simulator
  processes. On an 8 GB laptop stay at `-j 2`: it saves about a minute (230 s
  against 293 s) and the simulators take about 0.45 GB. More than 2 has not
  been tried.
- Slow benches are listed in `BENCH_SLOW` in `sim/benches.sh`.

All times here are from a 4-core / 8-thread laptop (i5-1035G7, 8 GB) with
nothing else running. About 15 s of every bench is xsim compiling the design.

## How it fits together

```
sim/benches.sh              bench name -> top module, and the run order
sim/filelists/<bench>.f     source files for that bench, in compile order
        \                          /
         sim/run_xsim.sh <bench>        xvlog -> xelab -> xsim in sim/xsim_<bench>/
                 |
         sim/run_all_tb.sh              runs the benches (one by one, or -j N at once),
                                        reads each summary line, counts [SVA-FAIL],
                                        exits 1 on any failure
```

Everything the scripts write is gitignored (`sim/xsim_*`, `sim/logs`,
`sim/obj_tools`). `sim/clean.sh` deletes it; you never need it to pick up edits.

## The benches

| Bench | What it checks | Time |
|---|---|---|
| `clk_rst_gen` | reset debounce, PHY reset, MMCM sequencing, link-flap and lock-loss recovery (real ms timers) | 48 s |
| `cdc_fifo` | Gray-pointer FIFO, full/empty corners, almost-full | 15 s |
| `rx_mac`, `tx_mac` | RGMII in/out, preamble/header/FCS, CRC errors, EtherType filter, runts | 17 s, 13 s |
| `parser` | ITCH decode, order table, UDP checksum, packet filter, FS-2 latency | 16 s |
| `order_book` | directed book transactions, top-of-book strobes | 17 s |
| `order_book_crv` | **random** book traffic vs an independent reference book, after every transaction | 18 s |
| `alpha_engine`, `portfolio_state` | strategy decisions; cash and position updates | 17 s, 13 s |
| `risk_gateway` | all six checks, 8-entry order queue (`frame_open`/`frame_good`/`frame_bad`), blacklist, token refunds | 29 s |
| `tx_gen` | OUCH bytes, IPv4/UDP wrapping, start gate | 14 s |
| `integration` | **whole chip**, hand-built packets, field-by-field OUCH check. T9c / T9d: a two-message frame with a bad / good FCS (the order waits for the verdict, then is dropped / leaves). T9 also checks the bad-frame counter and LED. T11: latency probe, prints the `[LAT]` table | 22 s |
| `replay` | whole chip, 400 events of the SW's market data, book vs a Python model; each order's latency against its own frame | 23 s |
| `integration_crv` | whole chip, **random** traffic, error frames, every egress frame decoded; checks B1–B4: no order from a bad frame reaches the TX generator; B2b: `rx_bad_frame_count` equals the bad-FCS frames sent; F7: each order's latency against its own frame | 30 s |
| `board_mirror` | whole chip **as built** (no parameter overrides), fed exactly what the SW sends, decoded with the SW's own code; 28 orders in the golden file. It also waits out the alpha cooldown within the software's real gap; each order's latency against its own frame | 6 min |

**Latency bound per order** (`lat_tracker` in `tb/common/ct_tb_pkg.sv`, used
by the three benches above). The 2-byte trailer of each order is checked
against the frame that caused it, not against the longest frame of the run:

```
latency <= max( LAT_MAX,                                           free-flowing order
                ticks from its stamp to the end of its frame + 27, waited for the frame verdict
                ticks from its stamp to the previous order's accept + 210 )   waited for the TX generator
```

`LAT_MAX` is 32 and a free-flowing order takes 21 or more, so this catches an
order that is 12 or more cycles late. Exact stage counts are checked for one
Add by `integration` T11. `integration_crv` adds a top-up after its first
phase: for every message-type × book-depth bin still unhit, it builds that
situation on purpose, so those bins no longer depend on the seed.

The chip-level benches except `board_mirror` set `SIM_FAST_TIMERS` on
`commontrader_top`, which shrinks the 5 ms / 10 ms / 1 ms reset timers to
microseconds (forced off in synthesis). `clk_rst_gen` and `board_mirror` use the
real timers.

**Real Xilinx primitives.** Every bench normally runs behavioural stand-ins
for IDDR, IDELAYE2, ODDR and the MMCM (the `ifdef SYNTHESIS` branches).
`SYNTH=1` builds against Vivado's own simulation models instead, with the
real timers and a core clock made from the RX clock. Run it before a board
test or after touching a clock or pin block:

```bash
SYNTH=1 ./sim/run_all_tb.sh integration board_mirror
```

The two took about 20 minutes on 2026-12-09 (Vivado was running beside them),
with the same check counts and the same 28-order golden as without `SYNTH`.

## Plusargs

| Bench | Plusarg (default) | Meaning |
|---|---|---|
| `order_book_crv` | `+SEED` (`0xC0FFEE01`), `+NTXN` (2000) | seed, transactions |
| `integration_crv` | `+SEED` (`0xBEEF0001`), `+NPKT_A` (80), `+NPKT_B` (20), `+NPKT_C` (30), `+ERR_PCT` (20) | seed, packets per phase (A mixed, B min gap, C order burst), % error frames |
| | `+REPLACE_PCT` (10), `+STALE_REFS` (1), `+SHARED_PCT` (20) | % Replace messages; 1 = also target orders whose level left the book (the book counts a `reduce_miss_count`); % of Adds that join an existing price |
| `replay` | `+FRAMES`, `+LENS`, `+TOB` | stimulus files (default `sim/replay_*.hex`) |
| `board_mirror` | `+FRAMES`, `+LENS`, `+GAPS`, `+GOLDEN`, `+CAPTURE` | stimulus, expected orders, capture file |

Random benches print their seed first, so a failing log tells you how to rerun:

```bash
./sim/run_all_tb.sh order_book_crv +SEED=3237998081       # reproduce one seed
for s in 1 42 777; do ./sim/run_all_tb.sh -q order_book_crv +SEED=$s || break; done
./sim/regression_crv.sh --seeds 1 100                     # doesn't stop at the first failure
```

`regression_crv.sh` builds each bench once, reruns it per seed, and merges the
coverage databases (`sim/xsim_regression_<bench>/xcrg_report/`); it lists any
coverage bin no seed reached.

## Stimulus generators

**`replay`: `sim/csv_to_itch.py`** turns the SW's market-data CSV
(`sw/data_pipeline/data/synthetic_mbo_stream.csv`) into Ethernet frames and runs
a reference order book alongside, so the bench knows the expected top of book.
`run_all_tb.sh` regenerates `sim/replay_*.hex` (gitignored) before each run.

```
CSV row  A -> ITCH Add,  X -> ITCH Cancel     price x 10^4, order_id % 5 -> Stock Locate
   -> 8 messages per frame -> MoldUDP64 -> UDP -> IPv4 -> Ethernet + FCS -> replay_frames.hex
   -> reference book after each frame                                   -> replay_tob.hex
```

Options: `--symbols N`, `--only-ticker SYM`, `--price-scale`, and `--sw-compat`
(one message per frame, locate 1, as the SW sends it).

**`board_mirror`: `sim/tools/`** compiles the SW's
`sw/engine/network/src/protocol.cpp` (read-only) into two small tools:

```
synthetic_mbo_stream.bin --itch_dump--> sim/board_mirror/*.hex (checked in)
   --> bench: RGMII in -> commontrader_top -> RGMII out --> capture
   --ouch_decode (SW's from_ouch)--> compared with sim/board_mirror/golden.txt (checked in)
```

```bash
WSL_DISTRO=Ubuntu-24.04 ./sim/tools/board_mirror.sh stimulus   # rebuild the .hex input
WSL_DISTRO=Ubuntu-24.04 ./sim/tools/board_mirror.sh check      # SW decode vs golden
WSL_DISTRO=Ubuntu-24.04 ./sim/tools/board_mirror.sh golden     # accept a new golden
```

g++ isn't in Git Bash, so on Windows the tools build in WSL (pick a distro that
has g++). When the chip's output changes on purpose (strategy, risk limits, TX
format, or the SW protocol), the bench fails its golden check: confirm the new
orders are right, run `golden`, rerun. The bench caps the SW's multi-second
gaps at 50 µs but keeps waiting, within the software's real gap, while the token
bucket is empty or an alpha cooldown is running, so it accepts the same orders
the board would.

## Writing a new bench

1. `tb/<block>/<name>_tb.sv`, ending with exactly one
   `$display("  <name>_tb : %0d checks, %0d failures", checks, errors);`
2. `sim/filelists/<bench>.f`: sources in compile order, then the
   `tb/sva/<module>_sva.sv` of each RTL module it includes, then the testbench last.
3. One line in `BENCH_TOP` and one in `BENCH_ORDER` in `sim/benches.sh`.

## Random stimulus and coverage

`order_book_crv` and `integration_crv` use SystemVerilog classes (`rand`,
`constraint`, `randomize()`) and covergroups, and fail if a required bin is
empty. Shared code is in `tb/common/`: `ct_tb_pkg.sv` (reference book, CRC,
`check_egress_frame()`, which decodes one OUCH frame at the pins) and
`rgmii_tx_monitor.sv` (captures frames at the TX pins). The reference book is
written independently of the RTL (sorted list, find/insert/delete), so a bug in
the RTL search can't be copied into it.

## Assertions (SVA)

`tb/sva/<module>_sva.sv` holds a checker and a `bind` line, so every instance of
that module is checked in every bench that lists the file. The RTL and
`synth.f` don't change.

| Checker | Checks |
|---|---|
| `cdc_fifo` | no write when full, no read when empty, Gray pointers move 1 bit. The wrapper `axis_cdc_fifo` guards the same two things as the FIFO inside it, so a missing guard in the wrapper can't be seen at the ports: the bench checks it on internal signals |
| `rx_mac_core` | bad-frame bit (`tuser`) only on a `tlast` beat; `tvalid` only while streaming; `tlast` only with `tvalid` |
| `cut_through_parser` | ≥ 21 cycles between messages; resolver idle at each; output holds until `tready`; no `msg_done` while the output register is full; `frame_good`/`frame_bad` never together, only after `frame_open`, never while an update is in the output register; `frame_open` never rises with a verdict pending; the two checksum flags equal the byte-counter compares they replace, every cycle |
| `order_book_array` | tvalid and tdata hold until tready; a rejected REDUCE never pulses `tob_updated`; `book_busy` ≤ 8 cycles; `tob_updated` only after STORE |
| `alpha_engine_core` | an order appears exactly `FS7_BUDGET` (4) cycles after the trigger, never without one; order valid for one cycle |
| `pre_trade_risk_gateway` | output holds until `tready`; queue pointers in order, ≤ 8 entries; no output once the kill switch is latched; bucket ≤ `RATE_TOKENS` |
| `outbound_tx_generator` | `tready` low during a frame; one 77-byte frame per trade, one `tlast` |
| `clk_rst_gen` | RX reset releases after core reset; each releases on its own clock edge |

Failures print `[SVA-FAIL] <module>.<property>`. xsim ignores `cover property`,
so each checker counts its conditions and prints `[SVA-COVER] <instance> <name>
<hits>` at the end; the status column shows how many were hit.

## xsim pitfalls (2025.2)

- **Drive stimulus mid-cycle with blocking assignments** (`@(negedge clk); #2; d = v;`),
  not `d <= v` on the active edge; that races the DUT.
- **Sample single-cycle pulses on the opposite edge**, or they read as 0.
- **Use `int` counters, not `logic` flags, between processes**; a flag can read
  its reset value and the check passes vacuously.
- **Mask `byte` before widening** (`{24'h0, b & 8'hFF}`); `byte` is signed.
- `dist` weights are ignored if the variable is in any other constraint. Keep
  weighted fields in their own small class.
- `insert()`/`delete(i)` on a queue of packed structs can leave a stale element;
  rebuild with `push_back`.
- `get_inst_coverage(covered, total)` crashes the kernel; use the no-argument form.
- `repeat (int'(mem[i]))` segfaults xelab; assign to an `int` first.
- `default disable iff` is unsupported; `$past` outside a property needs an
  explicit clock: `$past(x, 1, 1, @(posedge clk))`.
- `-testplusarg NAME=value` on the xsim command line breaks on the `=`;
  `run_xsim.sh` passes plusargs through a `-f` file instead.

## Vivado GUI (waveforms in the IDE)

The scripts above are faster for pass/fail. For the Vivado GUI, with the project
open, in the Tcl console (keep the braces: the path has a space):

```tcl
source {<repo>/vivado/scripts/create_sim_sets.tcl}   ;# one set per bench; deletes and recreates them, re-run after adding a testbench file
source {<repo>/vivado/scripts/run_bench.tcl}         ;# each session
run_bench sim_order_book_crv {SEED=42}       ;# run to $finish with plusargs
run_all_bench                                ;# every bench, pass/fail table
```

`run_bench` works around the project flow's 1000 ns default run time and
supplies `replay`'s data-file paths. Pick a set from the dropdown at the top of
the Sources panel to use the GUI buttons afterwards.
