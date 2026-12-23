# Verification

`verif/` holds the testbenches (`tb/`) and `run_tb.py`, the one script that runs them on either simulator from any terminal. Run the Verilator suite after every change to `rtl/` or `verif/tb/`:

```bash
python verif/run_tb.py --sim verilator
```

Use `python3` where `python` is not found.

## Usage

```bash
python verif/run_tb.py --sim verilator              # all 17 benches, about 3 min once built (6 to 9 when most rebuild)
python verif/run_tb.py --sim verilator parser       # one bench
python verif/run_tb.py -j 4                         # all 17 on xsim, and two of them again with the real Xilinx primitives
python verif/run_tb.py -j 4 --no-synth              # the same without those two
python verif/run_tb.py --list                       # bench names
python verif/run_tb.py parser -v                    # also print the simulator output
python verif/run_tb.py parser --gui                 # xsim: open the waveform viewer
python verif/run_tb.py --lint                       # Verilator warnings in every bench, about 1 min
python verif/run_tb.py --clean                      # empty verif/build
```

`--quick` skips `board_mirror` and the two runs with the real primitives, and `-j N` runs N benches at once. A plusarg is a run-time option written `+NAME=value`, and the script passes it to every bench. `--clean-all` also deletes the WSL build caches, so the next Verilator run rebuilds everything. `--lint` must show no warnings. It also reads `verilator_waivers.vlt`, which waives the few warnings a bench causes in `rtl/`, such as a `force` on a register. `--help` lists the rest.

## Reading the output

```text
  bench               checks   fails    time   result
  --------------------------------------------------------
  risk_gateway           199       0     20s   pass   cover SVA 18/20
  --------------------------------------------------------

PASSED: 1 of 1 benches, 199 checks, 20s wall
Logs: verif/build/logs/verilator/
```

A bench passes when its last line is `N checks, 0 failures` and its log has no `[SVA-FAIL]`. A bench with no summary line or with 0 checks fails. `cover SVA 18/20` counts the cover points of the [assertion checkers](#assertions-sva). The bench has 20, and 18 of them happened at least once. A bench never fails on it, because one bench doesn't reach every situation. A run of the whole suite fails if a cover point happened in no bench at all.

Logs are in `verif/build/logs/<simulator>/`. Everything generated goes to `verif/build/`, which is gitignored.

GitHub runs the Verilator suite on every pull request that touches `rtl/` or `verif/` (`.github/workflows/hardware-ci.yml`). It runs the benches with full [coverage](#coverage) and fails if any point is unhit. It also fails on any Verilator warning (`--lint`) and checks that `mutants.txt` still matches the RTL. A second job runs at the same time on another machine and tries the random benches on 16 new [seeds](#random-benches-and-seeds). A nightly run (`hardware-nightly.yml`) runs five jobs at once: each random bench on 100 new seeds at 10 times its default length, and every mutant. A pull request that changes `hardware-nightly.yml` runs it too, so an edit is tested before it merges. On GitHub, a failure shows at the top of the run page with its first error line and the command that replays it, and the job summary has a table of what failed. Seeds that fail with the same error are shown as one line.

### Before a push

Day to day, run only the Verilator suite. Once before a push, run these five.

| Step | Command                                                                    | Time                                  |
| ---- | -------------------------------------------------------------------------- | ------------------------------------- |
| 1    | `python verif/run_tb.py --lint`                                            | about 1 min                           |
| 2    | `python verif/run_tb.py -j 4` (xsim, with the real Xilinx primitives)      | about 14 min with `-j 4`              |
| 3    | `python verif/run_tb.py --sim verilator --coverage-kinds line,expr,toggle` | 1 min, 3 to 4 cold                    |
| 4    | `python verif/run_tb.py --sim verilator --random-seeds 20`                 | about 5 min, estimate                 |
| 5    | `python verif/mutate.py`                                                   | about 6 min cached, 30 cold, estimate |

If the push changes `rtl/` or `vivado/constraints/`, also run these two ([`vivado/README.md`](../vivado/README.md), sections 2 and 4). Simulation cannot see a timing miss.

| Step | Command                                                        | Time         |
| ---- | -------------------------------------------------------------- | ------------ |
| 6    | `python vivado/scripts/run_lint.py`                            | about 2 min  |
| 7    | a Vivado build, then `python vivado/scripts/check_warnings.py` | about 40 min |

If it changes the chip's decision path, also run `python verif/tools/board_mirror.py prove`, about 2 minutes ([Profit](#profit)). A new bitstream is only needed for a board session or a release.

## Two simulators

|            | xsim (Vivado 2025.2)                                                                                 | Verilator (5.054 or newer)              |
| ---------- | ---------------------------------------------------------------------------------------------------- | --------------------------------------- |
| Use it for | the reference run before a push, waveforms, `--synth`                                                | everyday work                           |
| Full run   | about 6 min with `-j 4 --no-synth`, most of it `board_mirror`. About 14 min with the real primitives | about 3 min once built                  |
| Rebuilds   | everything, every run                                                                                | only what changed                       |
| Runs       | on Windows directly                                                                                  | in WSL. The script re-runs itself there |

The directed benches give the same check counts on both. The random benches draw different numbers on each simulator, so their counts differ.

Verilator differs from xsim in two ways.

- It has no X value. `clk_rst_gen` runs with `+verilator+rand+reset+1` because two reset flops have no initial value.
- `randomize()` uses an external solver. That is `dv-solve` if the script finds it (seconds), otherwise z3 (minutes).

### Verilator setup (once)

On Windows, Verilator lives in WSL Ubuntu 24.04. The version in `apt` is too old, so build it from source. The build takes about 15 minutes.

```bash
sudo apt install git make autoconf g++ flex bison help2man perl python3 python3-venv ccache libfl2 libfl-dev zlib1g-dev z3
git clone https://github.com/verilator/verilator ~/verilator-src
cd ~/verilator-src && git checkout v5.054
autoconf && ./configure --prefix=$HOME/verilator-5.054 && make -j2 && make install
python3 -m venv ~/z3venv && ~/z3venv/bin/pip install dv-solve==0.7.0
```

The script finds Verilator in `VERILATOR`, on `PATH` or in `~/verilator-*/bin`. It finds the solver in `VERILATOR_SOLVER`, on `PATH` or in `~/z3venv/bin`. `WSL_DISTRO` picks the distro.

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

This table lists the 17 benches with their xsim times on a 4-core laptop.

| Bench              | What it checks                                                                                                                                                            | Time        |
| ------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------- |
| `clk_rst_gen`      | reset debounce and sequencing, PHY reset, MMCM lock loss, link-flap watchdog, kill key (real ms timers)                                                                   | 4 min       |
| `cdc_fifo`         | Gray-pointer FIFO, full and empty corners                                                                                                                                 | 15 s        |
| `rx_mac`, `tx_mac` | RGMII in and out, preamble, header, FCS, every single-bit CRC error, EtherType filter, runts, underrun, transmit clock and error pins, resets in mid-frame                | 17 s, 13 s  |
| `parser`           | ITCH decode, order table, UDP checksum, packet filter, latency, resets at any point of a packet                                                                           | 16 s        |
| `order_book`       | directed book updates, top-of-book strobes, depth corners, every bit of price and quantity, resets in mid-update                                                          | 17 s        |
| `order_book_crv`   | random book traffic against an independent reference book, resets in mid-update                                                                                           | 18 s        |
| `alpha_engine`     | strategy decisions                                                                                                                                                        | 17 s        |
| `alpha_engine_crv` | both strategies on random quotes, positions and cash against an independent model, resets in mid-run                                                                      | 70 s        |
| `portfolio_state`  | cash, positions, cost basis, profit                                                                                                                                       | 13 s        |
| `risk_gateway`     | all five checks, order queue, frame verdicts, blacklist, token refunds                                                                                                    | 29 s        |
| `risk_gateway_crv` | random orders, frame verdicts, back-pressure and kill presses against a cycle-exact model                                                                                 | 76 s        |
| `tx_gen`           | OUCH bytes, IPv4/UDP wrapping, orders waiting behind each other, high order numbers                                                                                       | 14 s        |
| `integration`      | whole chip with hand-built packets: bad and good frames, counters and LEDs, latency (T11 prints the `[LAT]` table)                                                        | 22 s        |
| `replay`           | whole chip, 400 events of the SW's market data against a Python model                                                                                                     | 23 s        |
| `integration_crv`  | whole chip, random traffic and error frames, every order followed to the pins, cash and positions, coverage of the chip's decisions, resets and link drops in mid-traffic | 38 s        |
| `board_mirror`     | whole chip as built, fed exactly what the SW sends, decoded with the SW's own code against a golden file                                                                  | 6 to 13 min |

The chip-level benches except `board_mirror` set `SIM_FAST_TIMERS`, which shrinks the millisecond reset timers to microseconds.

`replay`, `integration_crv` and `board_mirror` check every order's 2-byte latency trailer against the frame that caused it (`lat_tracker` in `tb/common/ct_tb_pkg.sv`). An order 12 or more cycles late fails. They also compare each order the gateway releases with the frame at the pins, field by field, and fail if an order has no frame or if the chip's cash or positions differ from what the orders add up to (`order_scoreboard`, same file).

### Real Xilinx primitives

Benches normally use stand-ins for IDDR, IDELAYE2, ODDR and the MMCM. `--synth` (or `SYNTH=1`) uses Vivado's models instead, with a core clock made from the RX clock. It works on xsim only, so CI cannot run it. A full xsim run repeats `integration` and `board_mirror` this way, in the rows `integration_synth` and `board_mirror_synth`. `--no-synth` leaves those two out to save time. Keep them in before a board test and after a change to a clock, reset or pin block, because the stand-ins can't show a mistake there. This runs only the two:

```bash
python verif/run_tb.py --synth integration board_mirror
```

## Random benches and seeds

Four benches are constrained-random (CRV): `order_book_crv`, `alpha_engine_crv`, `risk_gateway_crv` and `integration_crv`. They draw random stimulus within rules and check the chip against a reference model. All four use `randomize()` and covergroups, and they fail if a required bin is empty. They build the rare bins on purpose at the end, so coverage does not depend on the seed. Each reference model is written separately from the RTL, so an RTL bug can't be copied into it.

The seed also sets the run's knobs, such as how many frames are bad, how often orders come back to back and which prices the book sees. So two seeds differ in the kind of traffic, not only in the order of it. Each bench prints its knobs next to the seed.

`alpha_engine_crv` runs both strategies on the same random quotes, positions and cash, and checks every order cycle for cycle against its model. It also sends empty and crossed book sides, values too wide for 16 bits, and resets in the middle of a run. `risk_gateway_crv` steps a model of the gateway every cycle, so each order must leave in the predicted cycle. Between orders it holds the last order on the bus, as the alpha engine does, and it presses the kill switch during resets.

In `integration_crv`, three more covergroups record what the chip decided. They cover the strategy's buy, sell or no trade with the inventory it had, every gateway result, and each fill that takes a position through zero. Random traffic misses some of these bins. Phase S walks one asset's position through every sign change and sends orders over the value cap. Phase D fills the order queue, forces the token bucket empty, then presses and releases the kill switch. Max quantity and blacklist rejects can't happen in the built chip, so `risk_gateway` and `risk_gateway_crv` cover them, and check C7 makes sure they never occur here.

Phase R restarts the chip in the middle of traffic, with the reset key, a link drop, or the reset key while the kill key is held. After each restart it checks that the chip is empty and whether trading is on or off as it should be.

A seed is the number that fixes a random run. Random benches print their seed first. Use it to rerun one case, sweep a range of seeds, or try new ones.

```bash
python verif/run_tb.py order_book_crv +SEED=3237998081   # reproduce one seed
python verif/run_tb.py --sim verilator --seeds 1 100     # sweep, doesn't stop at a failure
python verif/run_tb.py --sim verilator --random-seeds 3  # 3 new seeds for each random bench
```

`--random-seeds` draws new seeds on every run and prints them before it starts. For each failure it prints the command that replays it. CI runs 16 after the Verilator suite, and you run 20 [before a push](#before-a-push), so each run tries seeds that no run has tried before.

A seed gives a different stream on each simulator. Reproduce a failure on the simulator that found it. On xsim, `--seeds` and `--random-seeds` also merge coverage and list any bin no seed reached.

This table lists the plusargs each bench reads, with the defaults.

| Bench                    | Plusargs (default)                                                                                                                                                                                                                     |
| ------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `alpha_engine_crv`       | `+SEED`, `+NUPD` (3000 top-of-book updates)                                                                                                                                                                                            |
| `risk_gateway_crv`       | `+SEED`, `+NORD` (3000 orders)                                                                                                                                                                                                         |
| `order_book_crv`         | `+SEED`, `+NTXN` (2000 transactions)                                                                                                                                                                                                   |
| `integration_crv`        | `+SEED`, `+NPKT_A` (80), `+NPKT_B` (20), `+NPKT_C` (30) packets per phase, `+NRST` (8) restarts, `+STALE_REFS` (1), and three that the seed draws if you don't set them, `+ERR_PCT` (% error frames), `+REPLACE_PCT` and `+SHARED_PCT` |
| `replay`, `board_mirror` | stimulus and golden file paths (set by the script)                                                                                                                                                                                     |

## Coverage

Coverage shows which RTL lines, branches, expression terms and port bits the benches exercised. It runs on Verilator only.

```bash
python verif/run_tb.py --sim verilator --coverage                           # line and branch
python verif/run_tb.py --sim verilator --coverage-kinds line,expr,toggle    # also expressions and port toggles
```

The script merges the runs into `verif/build/coverage/`. `summary*.txt` holds the per-file tables, `unhit*.txt` lists every miss as `file:line  source`, and `annotated/` holds the marked-up sources. All four kinds are at 100 %, and CI fails when one is not. `--coverage-kinds` skips `board_mirror` unless you name it.

Leave a line out of coverage only when no input can reach it. Wrap it and give the reason:

```systemverilog
// unreachable: the FSM encoding has no state 7
// verilator coverage_off
default: state <= IDLE;
// verilator coverage_on
```

## Mutation testing

A mutant is the RTL with one line broken on purpose. A good bench fails on it. `verif/mutants.txt` lists the mutants and the benches that should catch each. `verif/mutate.py` first runs the benches it needs on the unmodified RTL, and stops if one fails, because a bench that always fails would catch every mutant. Then it applies each mutant to a copy (never to `rtl/`) and runs its benches on Verilator.

```bash
python verif/mutate.py                          # all of them
python verif/mutate.py t_kill_unlatched ps_step # chosen mutants
python verif/mutate.py --check                  # check the list only
```

This table lists the results a mutant can get.

| Result                      | Meaning                                                           |
| --------------------------- | ----------------------------------------------------------------- |
| `CAUGHT`                    | a bench failed. The goal                                          |
| `SURVIVED (line ran)`       | the line ran but no check noticed, which is a checking gap        |
| `SURVIVED (line never ran)` | no bench reached the line, which is a stimulus gap                |
| `EQUIVALENT`                | survived, with a reason in the list why it can't change behaviour |
| `BROKEN`, `STALE`           | didn't build in time, or its `find` text no longer matches        |

The score is caught / (mutants − broken − equivalent). In the last full run (nightly jobs of 2026-12-23, commit `0c40219`) 243 of 246 mutants were caught and 3 are equivalent, so the score was 100 %. Builds are cached, so a rerun only rebuilds what changed. Every new check comes with a mutant that proves it. The list is written by hand, so 100 % means that the benches catch every mutant someone thought of. It can't show a check that nobody thought of.

## Assertions (SVA)

SVA is SystemVerilog Assertions, small checkers that watch signals in every bench. Each `tb/sva/<module>_sva.sv` holds a checker and a `bind`, so every instance of the module is checked in every bench that lists the file. The RTL doesn't change. A failure prints `[SVA-FAIL] <module>.<property>`. A cover point counts how often a situation occurred, and the counts print as `[SVA-COVER]` at the end. When `run_tb.py` runs the whole suite, with no bench named, it adds up each cover point over every bench and fails if one is still 0. The failure lists the checker and the cover point.

| Checker                  | Checks                                                                                                                                                         |
| ------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `cdc_fifo`               | no write when full, no read when empty, Gray pointers move one bit and pass both synchroniser stages                                                           |
| `rx_mac_core`            | bad-frame bit only on the last beat, valid only while streaming                                                                                                |
| `cut_through_parser`     | spacing between messages, output holds until taken, frame verdicts well-formed, checksum flags match their byte compares, no byte while the order table clears |
| `order_book_array`       | output holds until taken, `book_busy` 8 cycles or fewer, `tob_updated` only after a store                                                                      |
| `alpha_engine_core`      | an order exactly 4 cycles after its trigger, never without one                                                                                                 |
| `pre_trade_risk_gateway` | output holds, queue of 8 or fewer, nothing out once killed, bucket within its limit                                                                            |
| `outbound_tx_generator`  | one 77-byte frame per trade                                                                                                                                    |
| `clk_rst_gen`            | RX reset releases only once the core is out of reset and ready, each on its own clock                                                                          |

## Stimulus generators

Two benches read stimulus that a tool makes from the software's data.

For `replay`, `tools/csv_to_itch.py` turns the SW's market-data CSV into Ethernet frames (8 ITCH messages per frame) plus the expected top of book after each frame. `run_tb.py` regenerates them before each run. `--sw-compat` sends one message per frame with locate 1, as the SW does.

For `board_mirror`, `tools/` compiles the SW's own `protocol.cpp` into an encoder and a decoder. The encoder makes the checked-in input frames. The decoder checks the chip's output against `board_mirror/golden.txt`. Hardware CI rebuilds the frames and fails if they differ from the checked-in ones. On Windows these build in WSL.

```bash
WSL_DISTRO=Ubuntu-24.04 python verif/tools/board_mirror.py stimulus   # rebuild the input
WSL_DISTRO=Ubuntu-24.04 python verif/tools/board_mirror.py golden     # accept a new golden
```

When the chip's output changes on purpose (strategy, risk limits, TX format), the golden check fails. Confirm the new orders are right, run `golden`, then rerun the bench. `golden` takes the newest run of the bench, on either simulator, and prints which one. It stops if the RTL or the input frames have changed since that run, or if the run used other frames.

## Profit

Two modes of `tools/board_mirror.py` show what the board's orders would earn in the SW's exchange, without a board. Both fill the orders in the SW's own order book and account code, compiled read-only, so the numbers are the ones an online run with the board would give. The market data never reacts to the board's orders, and the board never hears about its fills (TODO "The board's own trades are missing from the feed").

`pnl` prices the orders of the last `board_mirror` run. `model` gets the orders from `tools/board_model.py`, a Python copy of the chip's decision path, and prices the whole 61,348-record file in about 15 seconds.

```bash
CAPTURE=verif/build/verilator/board_mirror/board_mirror_capture.txt python verif/tools/board_mirror.py pnl
python verif/tools/board_mirror.py model                  # the whole file
python verif/tools/board_mirror.py model --count 5000     # the first 5,000 records
BIN=<file.bin> python verif/tools/board_mirror.py model   # another data file
```

Each prints three results, because the SW's exchange can treat the unfilled part of an order in three ways.

| Result                     | The unfilled part              | Use it for                                                                                                                         |
| -------------------------- | ------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------- |
| auto-fill                  | fills at the order's own price | what the UI shows (`ONLINE_AUTO_FILL` in `sw/service/config/config.py`). Optimistic, the board can sell to one bid again and again |
| book fills only            | stays in the book              | what the engine gives with auto-fill off. Later board orders trade with it, and those self-trades distort the profit               |
| book fills, rest cancelled | is cancelled                   | the closest to a real market. Each quote is used once                                                                              |

### Proving the model

The model copies the default strategy with the build's parameters, and it must give exactly the chip's orders. After a change to the decision path (parser, order book, alpha engine, risk gateway, portfolio, TX generator, or their parameters in `commontrader_top.sv`), rerun this proof. It runs the bench on 2,000 records from the market open, the burstiest part of the file, then has `model-check` compare the chip's orders with the model's, line by line. It takes about 2 minutes, and it fails if the bench fails or any order differs.

```bash
python verif/tools/board_mirror.py prove
```

If the orders differ, fix `board_model.py` until they match. A student's own alpha engine is not in the model, so price its orders with `pnl` after a bench run. Longer bench runs are slow, because the bench waits for the rate limiter between records. 5,000 records from the start of the file take about 30 minutes.

## Writing a new bench

1. Write `tb/<block>/<name>_tb.sv`, ending with exactly one `$display("  <name>_tb : %0d checks, %0d failures", checks, errors);`
2. Write `filelists/<bench>.f` with the sources in compile order, the SVA file of each RTL module, and the testbench last.
3. Add one line each to `BENCH_TOP` and `BENCH_ORDER` in `tools/benches.txt`.
4. Run it on Verilator, and add a mutant that the new checks catch.

## xsim pitfalls (2025.2)

Each of these cost time once. Run a new bench on both simulators.

- Drive stimulus mid-cycle with blocking assignments (`@(negedge clk); #2; d = v;`), not `d <= v` on the active edge.
- Sample single-cycle pulses on the opposite edge, or they read as 0.
- Use `int` counters, not `logic` flags, between processes.
- Mask `byte` before widening (`{24'h0, b & 8'hFF}`), because it is signed.
- `dist` weights are ignored if the variable is in any other constraint.
- `insert()`/`delete(i)` on a queue of packed structs can leave a stale element. Rebuild with `push_back`.
- `get_inst_coverage(covered, total)` crashes. Use the no-argument form.
- `repeat (int'(mem[i]))` segfaults xelab. Assign to an `int` first.
- `default disable iff` is unsupported.
- `$past` works only inside a property, with a literal count. Elsewhere keep a registered copy.
- A function call passed directly as a task argument inside a loop never leaves the loop. Assign it to a variable first.
- A coverpoint with only an `ignore_bins` gets no automatic bins, so its coverage and its crosses stay near 0. List every bin instead.
- `wait (int'(dut.enum_signal) == N)` never wakes. Mirror the enum into an `int` with an `always` block and wait on that.
- `release` of a net driven by a submodule takes effect only when the driver next changes. Force the idle value before `release`.
- Two processes that act on the same clock edge can run in a different order than on Verilator. Don't set a value on the edge where another process samples it.

## Vivado GUI

`run_tb.py` is faster for pass and fail. For waveforms in the Vivado project, use the Tcl console. Keep the braces, because the path has a space.

```tcl
source {<repo>/vivado/scripts/create_sim_sets.tcl}   ;# one sim set per bench; re-run after adding a bench
source {<repo>/vivado/scripts/run_bench.tcl}         ;# once per session
run_bench sim_order_book_crv {SEED=42}               ;# run one bench to the end
run_all_bench                                        ;# every bench, pass/fail table
```

## Requirements

This table lists what proves each requirement of the design report. FS numbers are functional requirements and NF numbers are non-functional. "SW" rows are outside `verif/`, and their status comes from [`TODO.md`](../TODO.md).

| ID    | Requirement                            | Proved by                                                                                                                                                                                                                                                        |
| ----- | -------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| FS-1  | cut-through decoding, no frame buffer  | `integration` T11: the book update follows the last message byte, before the FCS. The parser has no frame buffer                                                                                                                                                 |
| FS-2  | fields to the book within 1 cycle      | `parser` P-i to P-l (per message type). Restated as 2 cycles for an Add (`rtl/README.md`)                                                                                                                                                                        |
| FS-3  | 1 Gb/s line rate, no buffering delay   | `rx_mac` T9 and `integration_crv` phase B, frames at the minimum gap. The RX path has no back-pressure                                                                                                                                                           |
| FS-4  | data integrity error on the last cycle | `rx_mac` T2, T5, T6. `integration` T9 to T9d. `integration_crv` B1 to B4                                                                                                                                                                                         |
| FS-5  | timestamps of 5 ns or better           | core clock tick 4.44 ns. `integration` T5, `lat_tracker`                                                                                                                                                                                                         |
| FS-6  | 5 assets, zero-wait access             | `order_book` T8 and T9, `order_book_crv`                                                                                                                                                                                                                         |
| FS-7  | two strategies, 4 cycles               | `alpha_engine` A and B (EMA and pairs), A6 to A8, `alpha_engine_crv`. SVA `alpha_engine_core`                                                                                                                                                                    |
| FS-8  | sandbox interface                      | the `alpha_engine_core` port list is fixed. Checking a user's engine against it is not built (TODO "Compile API is synthesis-only")                                                                                                                              |
| FS-9  | reconfigure the sandbox live           | not built (TODO "Compile API is synthesis-only")                                                                                                                                                                                                                 |
| FS-10 | host control, execution freeze         | kill switch: `integration` T10, T15 (after a link drop) and T16 (held through a reset, or pressed without a link), `clk_rst_gen` T10 to T12, `risk_gateway` T7, `integration_crv` D1 and D2. Host control not built (TODO "PCIe register file and OUCH ingress") |
| FS-11 | risk limits and bad-data suppression   | `risk_gateway` T1 to T11, `risk_gateway_crv`, `integration` T9, `integration_crv` S10 and B1 to B4                                                                                                                                                               |
| FS-12 | latency in every order                 | `integration` T5 and T11, `lat_tracker` in `replay`, `integration_crv`, `board_mirror`                                                                                                                                                                           |
| FS-13 | order in a standard protocol           | `tx_gen`, `integration` T3 and T4, `board_mirror` (the SW's decoder)                                                                                                                                                                                             |
| FS-14 | market event simulator                 | SW                                                                                                                                                                                                                                                               |
| FS-15 | database logging                       | SW, partly built (TODO "Database tables not populated")                                                                                                                                                                                                          |
| FS-16 | HDL code submission                    | SW, synthesis only (TODO "Compile API is synthesis-only")                                                                                                                                                                                                        |
| FS-17 | C/C++ through HLS                      | not built                                                                                                                                                                                                                                                        |
| FS-18 | live order book and PnL in the UI      | SW, ladder and blotter not built (TODO "UI: depth ladder and order blotter")                                                                                                                                                                                     |
| FS-19 | latency histogram in the UI            | not built (TODO "Latency trailer is ignored")                                                                                                                                                                                                                    |
| FS-20 | browser code editor                    | SW                                                                                                                                                                                                                                                               |
| FS-21 | HLS in the editor                      | not built                                                                                                                                                                                                                                                        |
| FS-22 | OUCH ingress over PCIe                 | not built (TODO "PCIe register file and OUCH ingress")                                                                                                                                                                                                           |
| FS-23 | portfolio state for the engine         | `portfolio_state` T1 to T12, `alpha_engine` D1, `integration_crv` S0 to S9                                                                                                                                                                                       |
| NF-2  | free Vivado edition                    | every build. No paid IP                                                                                                                                                                                                                                          |
| NF-3  | under 80 % of the device               | utilization report (`rtl/README.md`, "Timing")                                                                                                                                                                                                                   |
| NF-4  | timing closed                          | `vivado/scripts/check_warnings.py` (WNS and WHS)                                                                                                                                                                                                                 |
