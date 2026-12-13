# Verification

`verif/` holds the testbenches (`tb/`) and one script that runs them on either
simulator from any terminal: `verif/run_tb.py`. Use `python3` where `python`
is not found.

## Quick start

```bash
python verif/run_tb.py --sim verilator              # all 15 benches, about 1 min (3 the first time)
python verif/run_tb.py --sim verilator parser       # one bench
python verif/run_tb.py                              # all 15 on xsim, about 10 min
python verif/run_tb.py --list                       # bench names
python verif/run_tb.py parser -v                    # also print the simulator output
python verif/run_tb.py parser --gui                 # xsim: open the waveform viewer
python verif/run_tb.py --clean                      # empty verif/build
```

Other options: `--quick` skips `board_mirror`, `-j N` runs N benches at once,
`+NAME=value` passes a plusarg to every bench, `--synth` uses the real Xilinx
primitives (below). `--clean-all` also deletes the WSL build caches, so the
next Verilator run rebuilds everything.

A bench **passes** when its last line is `N checks, 0 failures` and its log has
no `[SVA-FAIL]`. A bench with no summary line fails. Logs are in
`verif/build/logs/<simulator>/`. Everything generated goes to `verif/build/`
(gitignored).

GitHub runs the Verilator suite on every pull request that touches `rtl/` or
`verif/` (`.github/workflows/hardware-ci.yml`).

### Before a push

Day to day, run only the Verilator suite. Once before a push, run these three:

| Step | Command | Time |
|---|---|---|
| 1 | `python verif/run_tb.py` (xsim) | about 10 min |
| 2 | `python verif/run_tb.py --sim verilator --coverage-kinds line,expr,toggle` | 1 min, 3 to 4 cold |
| 3 | `python verif/mutate.py` | 3 min cached, 11 cold |

Before a release, also sweep the random benches
(`python verif/run_tb.py --sim verilator --seeds 1 20`) and check the build
(`python vivado/scripts/check_warnings.py`: timing met, no new warnings).

### Words used here

| Word | Meaning |
|---|---|
| SVA | SystemVerilog Assertions: small checkers that watch signals in every bench |
| CRV | constrained random verification: random stimulus within rules, checked against a reference model |
| Seed | the number that fixes a random run |
| Plusarg | a run-time option written `+NAME=value` |

## Two simulators

| | xsim (Vivado 2025.2) | Verilator (5.054 or newer) |
|---|---|---|
| Use it for | the reference run before a push, waveforms, `--synth` | everyday work |
| Full run | about 10 min (6 of them `board_mirror`) | about 1 min |
| Rebuilds | everything, every run | only what changed |
| Runs | on Windows directly | in WSL; the script re-runs itself there |

The directed benches give the same check counts on both. The two random
benches draw different numbers on each simulator, so their counts differ.

Verilator differences:

- No X value. `clk_rst_gen` runs with `+verilator+rand+reset+1` because two
  reset flops have no initial value.
- `randomize()` uses an external solver: `dv-solve` if found (seconds),
  otherwise z3 (minutes).

### Verilator setup (once)

On Windows it lives in WSL Ubuntu 24.04 (`apt`'s Verilator is too old). The
build takes about 15 minutes.

```bash
sudo apt install git make autoconf g++ flex bison help2man perl python3 python3-venv ccache libfl2 libfl-dev zlib1g-dev z3
git clone https://github.com/verilator/verilator ~/verilator-src
cd ~/verilator-src && git checkout v5.054
autoconf && ./configure --prefix=$HOME/verilator-5.054 && make -j2 && make install
python3 -m venv ~/z3venv && ~/z3venv/bin/pip install dv-solve
```

The script finds Verilator in `VERILATOR`, on `PATH` or in `~/verilator-*/bin`,
and the solver in `VERILATOR_SOLVER`, on `PATH` or in `~/z3venv/bin`.
`WSL_DISTRO` picks the distro.

## Layout

```text
verif/
  run_tb.py            runs the benches, reads the summary lines, exits 1 on any failure
  mutate.py            mutation testing (below), mutants listed in mutants.txt
  filelists/<bench>.f  source files for each bench, in compile order
  tb/                  testbenches: <block>/, sva/ (assertions), common/ (shared code)
  tools/               benches.txt (bench list, also read by the Vivado Tcl),
                       csv_to_itch.py, and the board_mirror tools
  board_mirror/        checked-in input frames and golden orders
  build/               everything generated (gitignored)
```

## The benches

xsim times on a 4-core laptop.

| Bench | What it checks | Time |
|---|---|---|
| `clk_rst_gen` | reset debounce and sequencing, PHY reset, MMCM lock loss, link-flap watchdog (real ms timers) | 48 s |
| `cdc_fifo` | Gray-pointer FIFO, full and empty corners | 15 s |
| `rx_mac`, `tx_mac` | RGMII in and out, preamble, header, FCS, CRC errors, EtherType filter, runts, underrun | 17 s, 13 s |
| `parser` | ITCH decode, order table, UDP checksum, packet filter, latency | 16 s |
| `order_book` | directed book updates, top-of-book strobes, depth corners | 17 s |
| `order_book_crv` | **random** book traffic against an independent reference book | 18 s |
| `alpha_engine` | strategy decisions | 17 s |
| `portfolio_state` | cash, positions, cost basis, profit | 13 s |
| `risk_gateway` | all six checks, order queue, frame verdicts, blacklist, token refunds | 29 s |
| `tx_gen` | OUCH bytes, IPv4/UDP wrapping | 14 s |
| `integration` | **whole chip** with hand-built packets: bad and good frames, counters and LEDs, latency (T11 prints the `[LAT]` table) | 22 s |
| `replay` | whole chip, 400 events of the SW's market data against a Python model | 23 s |
| `integration_crv` | whole chip, **random** traffic and error frames, every output frame decoded | 30 s |
| `board_mirror` | whole chip **as built**, fed exactly what the SW sends, decoded with the SW's own code against a golden file | 6 min |

The chip-level benches except `board_mirror` set `SIM_FAST_TIMERS`, which
shrinks the millisecond reset timers to microseconds.

`replay`, `integration_crv` and `board_mirror` check every order's 2-byte
latency trailer against the frame that caused it (`lat_tracker` in
`tb/common/ct_tb_pkg.sv`). An order 12 or more cycles late fails.

**Real Xilinx primitives.** Benches normally use stand-ins for IDDR,
IDELAYE2, ODDR and the MMCM. `--synth` (or `SYNTH=1`) uses Vivado's models
instead, with a core clock made from the RX clock. Run it before a board test
or after touching a clock or pin block (xsim only, about 20 minutes):

```bash
python verif/run_tb.py --synth integration board_mirror
```

## Random benches and seeds

`order_book_crv` and `integration_crv` use `randomize()` and covergroups, and
fail if a required bin is empty. Rare bins are built on purpose at the end, so
coverage does not depend on the seed. The reference book is written separately
from the RTL, so an RTL bug can't be copied into it.

Random benches print their seed first. To rerun or sweep:

```bash
python verif/run_tb.py order_book_crv +SEED=3237998081   # reproduce one seed
python verif/run_tb.py --sim verilator --seeds 1 100     # sweep, doesn't stop at a failure
```

A seed gives a different stream on each simulator, so reproduce a failure on
the simulator that found it. On xsim, `--seeds` also merges coverage and lists
any bin no seed reached.

| Bench | Plusargs (default) |
|---|---|
| `order_book_crv` | `+SEED`, `+NTXN` (2000 transactions) |
| `integration_crv` | `+SEED`, `+NPKT_A` (80), `+NPKT_B` (20), `+NPKT_C` (30) packets per phase, `+ERR_PCT` (20) % error frames, `+REPLACE_PCT` (10), `+STALE_REFS` (1), `+SHARED_PCT` (20) |
| `replay`, `board_mirror` | stimulus and golden file paths (set by the script) |

## Coverage

```bash
python verif/run_tb.py --sim verilator --coverage                           # line and branch
python verif/run_tb.py --sim verilator --coverage-kinds line,expr,toggle    # also expressions and port toggles
```

Verilator only. The runs are merged into `verif/build/coverage/`:
`summary*.txt` (per-file tables), `unhit*.txt` (every miss as
`file:line  source`) and `annotated/`. All four kinds are at 100 %: line 1474,
branch 1643, expression 659 terms, port toggle 2887 bits. `--coverage-kinds`
skips `board_mirror` unless you name it.

To leave a line out on purpose, wrap it and give the reason:

```systemverilog
// unreachable: the FSM encoding has no state 7
// verilator coverage_off
default: state <= IDLE;
// verilator coverage_on
```

## Mutation testing

A mutant is the RTL with one line broken on purpose; a good bench fails on it.
`verif/mutants.txt` lists 150 mutants and the benches that should catch each.
`verif/mutate.py` applies each to a copy (never to `rtl/`) and runs those
benches on Verilator.

```bash
python verif/mutate.py                          # all of them
python verif/mutate.py t_kill_unlatched ps_step # chosen mutants
python verif/mutate.py --check                  # check the list only
```

| Result | Meaning |
|---|---|
| `CAUGHT` | a bench failed. The goal |
| `SURVIVED (line ran)` | the line ran but no check noticed: a checking gap |
| `SURVIVED (line never ran)` | no bench reached the line: a stimulus gap |
| `EQUIVALENT` | survived, with a reason in the list why it can't change behaviour |
| `BROKEN`, `STALE` | didn't build, or its `find` text no longer matches |

Score = caught / (mutants − broken − equivalent). Today 147 caught, 3
equivalent: 100 %. Builds are cached, so a rerun only rebuilds what changed.
Every new check comes with a mutant that proves it.

## Assertions (SVA)

Each `tb/sva/<module>_sva.sv` holds a checker and a `bind`, so every instance
of the module is checked in every bench that lists the file. The RTL doesn't
change. Failures print `[SVA-FAIL] <module>.<property>`; cover counts print as
`[SVA-COVER]` at the end.

| Checker | Checks |
|---|---|
| `cdc_fifo` | no write when full, no read when empty, Gray pointers move one bit |
| `rx_mac_core` | bad-frame bit only on the last beat, valid only while streaming |
| `cut_through_parser` | spacing between messages, output holds until taken, frame verdicts well-formed, checksum flags match their byte compares |
| `order_book_array` | output holds until taken, `book_busy` 8 cycles or fewer, `tob_updated` only after a store |
| `alpha_engine_core` | an order exactly 4 cycles after its trigger, never without one |
| `pre_trade_risk_gateway` | output holds, queue of 8 or fewer, nothing out once killed, bucket within its limit |
| `outbound_tx_generator` | one 77-byte frame per trade |
| `clk_rst_gen` | RX reset releases after core reset, each on its own clock |

## Stimulus generators

**`replay`.** `tools/csv_to_itch.py` turns the SW's market-data CSV into
Ethernet frames (8 ITCH messages per frame) plus the expected top of book
after each frame. `run_tb.py` regenerates them before each run.
`--sw-compat` sends one message per frame with locate 1, as the SW does.

**`board_mirror`.** `tools/` compiles the SW's own `protocol.cpp` into an
encoder (makes the checked-in input frames) and a decoder (checks the chip's
output against `board_mirror/golden.txt`). On Windows these build in WSL.

```bash
WSL_DISTRO=Ubuntu-24.04 ./verif/tools/board_mirror.sh stimulus   # rebuild the input
WSL_DISTRO=Ubuntu-24.04 ./verif/tools/board_mirror.sh golden     # accept a new golden
```

When the chip's output changes on purpose (strategy, risk limits, TX format),
the golden check fails: confirm the new orders are right, run `golden`, rerun.

## Writing a new bench

1. `tb/<block>/<name>_tb.sv`, ending with exactly one
   `$display("  <name>_tb : %0d checks, %0d failures", checks, errors);`
2. `filelists/<bench>.f`: sources in compile order, the SVA file of each RTL
   module, the testbench last.
3. One line each in `BENCH_TOP` and `BENCH_ORDER` in `tools/benches.txt`.
4. Run it on Verilator, and add a mutant that the new checks catch.

## xsim pitfalls (2025.2)

- Drive stimulus mid-cycle with blocking assignments
  (`@(negedge clk); #2; d = v;`), not `d <= v` on the active edge.
- Sample single-cycle pulses on the opposite edge, or they read as 0.
- Use `int` counters, not `logic` flags, between processes.
- Mask `byte` before widening (`{24'h0, b & 8'hFF}`): it is signed.
- `dist` weights are ignored if the variable is in any other constraint.
- `insert()`/`delete(i)` on a queue of packed structs can leave a stale
  element. Rebuild with `push_back`.
- `get_inst_coverage(covered, total)` crashes. Use the no-argument form.
- `repeat (int'(mem[i]))` segfaults xelab. Assign to an `int` first.
- `default disable iff` is unsupported.
- `$past` only inside a property, with a literal count. Elsewhere keep a
  registered copy.
- A function call passed directly as a task argument inside a loop never
  leaves the loop. Assign it to a variable first.
- `wait (int'(dut.enum_signal) == N)` never wakes. Mirror the enum into an
  `int` with an `always` block and wait on that.
- `release` of a net driven by a submodule takes effect only when the driver
  next changes. Force the idle value before `release`.

## Vivado GUI

`run_tb.py` is faster for pass and fail. For waveforms in the Vivado project,
in the Tcl console (keep the braces, the path has a space):

```tcl
source {<repo>/vivado/scripts/create_sim_sets.tcl}   ;# one sim set per bench; re-run after adding a bench
source {<repo>/vivado/scripts/run_bench.tcl}         ;# once per session
run_bench sim_order_book_crv {SEED=42}               ;# run one bench to the end
run_all_bench                                        ;# every bench, pass/fail table
```

## Requirements

What proves each requirement of the design report (FS functional, NF
non-functional). "SW" rows are outside `verif/`; their status comes from
`TODO.md`.

| ID | Requirement | Proved by |
|---|---|---|
| FS-1 | cut-through decoding, no frame buffer | `integration` T11: the book update follows the last message byte, before the FCS. The parser has no frame buffer |
| FS-2 | fields to the book within 1 cycle | `parser` P-i to P-l (per message type). Restated as 2 cycles for an Add (`rtl/README.md`) |
| FS-3 | 1 Gb/s line rate, no buffering delay | `rx_mac` T9 and `integration_crv` phase B, frames at the minimum gap. The RX path has no back-pressure |
| FS-4 | data integrity error on the last cycle | `rx_mac` T2, T5, T6. `integration` T9 to T9d. `integration_crv` B1 to B4 |
| FS-5 | timestamps of 5 ns or better | core clock tick 4.44 ns. `integration` T5, `lat_tracker` |
| FS-6 | 5 assets, zero-wait access | `order_book` T8 and T9, `order_book_crv` |
| FS-7 | two strategies, 4 cycles | `alpha_engine` A and B (EMA and pairs), A6 to A8. SVA `alpha_engine_core` |
| FS-8 | sandbox interface | the `alpha_engine_core` port list is fixed. Checking a user's engine against it is not built (TODO "Compile API is synthesis-only") |
| FS-9 | reconfigure the sandbox live | not built (TODO "Compile API is synthesis-only") |
| FS-10 | host control, execution freeze | kill switch: `integration` T10, `risk_gateway` T7. Host control not built (TODO "PCIe register file and OUCH ingress") |
| FS-11 | risk limits and bad-data suppression | `risk_gateway` T1 to T11, `integration` T9 |
| FS-12 | latency in every order | `integration` T5 and T11, `lat_tracker` in `replay`, `integration_crv`, `board_mirror` |
| FS-13 | order in a standard protocol | `tx_gen`, `integration` T3 and T4, `board_mirror` (the SW's decoder) |
| FS-14 | market event simulator | SW |
| FS-15 | database logging | SW, partly built (TODO "Database tables not populated") |
| FS-16 | HDL code submission | SW, synthesis only (TODO "Compile API is synthesis-only") |
| FS-17 | C/C++ through HLS | not built |
| FS-18 | live order book and PnL in the UI | SW, ladder and blotter not built (TODO "UI: depth ladder and order blotter") |
| FS-19 | latency histogram in the UI | not built (TODO "Latency trailer is ignored") |
| FS-20 | browser code editor | SW |
| FS-21 | HLS in the editor | not built |
| FS-22 | OUCH ingress over PCIe | not built (TODO "PCIe register file and OUCH ingress") |
| FS-23 | portfolio state for the engine | `portfolio_state` T1 to T12, `alpha_engine` D1 |
| NF-2 | free Vivado edition | every build. No paid IP |
| NF-3 | under 80 % of the device | utilization report, last build 7.9 % (`vivado/README.md`) |
| NF-4 | timing closed | `vivado/scripts/check_warnings.py` (WNS and WHS) |
