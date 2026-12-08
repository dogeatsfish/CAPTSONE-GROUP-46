# Verification Flow

Everything needed to run and extend the CommonTrader testbenches.

```
./sim/run_all_tb.sh                        # everything (~0.7 s warm, ~78 s cold)
./sim/run_all_tb.sh order_book_crv         # just one bench
./sim/run_all_tb.sh +SEED=42               # every bench, specific seed
./sim/run_all_tb.sh --sim xsim             # everything under Vivado (xsim)
./sim/regression_crv.sh                    # both CRV benches across seeds 1..20 (xsim)
./sim/clean.sh                             # reclaim build artifacts
```

Running under Vivado xsim (command line **and** GUI): **[`vivado/README.md`](../vivado/README.md)**.

Full plusarg reference and multi-seed soak recipes: **[section 2](#2-running-tests-and-soaking-seeds)**.

---

## 1. How the pieces fit together

The bench list and the source lists live in one place each (`sim/benches.sh` and
`sim/filelists/`). Every runner reads them from there, so nothing is duplicated
per script.

```
        sim/benches.sh            sim/filelists/<bench>.f
     (what benches exist,          (which sources build
      what their top module         each bench, in order)
      is called)
              \                         /
               \                       /
                +---------+-----------+
                          |
                  sim/run_xsim.sh
             (xvlog -> xelab -> xsim)
                          |
                  sim/run_all_tb.sh
              (loops the manifest, parses
               each bench's summary line,
               exits non-zero on any failure)
                          |
                  sim/run_<bench>_tb.sh
              (one-line convenience wrappers)
```

### `sim/benches.sh`

Pure data, sourced not executed. Two things:

- `BENCH_TOP[<name>]` — maps a bench name to its **top module**. The runner needs
  this because xelab wants `-top`, and the module name rarely matches the file
  name (`rx_mac` → `tb_rx_mac_core`).
- `BENCH_ORDER` — the regression order. Unit benches first, full-chip last, so a
  broken block is reported by its own bench rather than by the integration run.

### `sim/filelists/<bench>.f`

One source path per line, **in compile order** (packages before the modules that
import them). Plain text with no comments, because that is
what `xvlog -f` accepts.

### `sim/run_xsim.sh <bench> [+PLUSARGS] [--gui]`

Reads the two inputs above, then runs `xvlog` → `xelab` → `xsim`. `--gui` builds the bench and opens the
xsim waveform viewer instead of running headless; `SYNTH=1` defines `SYNTHESIS`
and elaborates against the real `unisims_ver` primitives — useful for checking
the DDR stages before board bring-up.

> **Verified on Vivado 2025.2** — all 12 benches pass under xsim (173,400 checks,
> 0 failures in the default-seed run). Full xsim + Vivado-GUI setup, and the
> 2025.2 quirks the flow works around, are in
> **[`vivado/README.md`](../vivado/README.md)**.

### `sim/run_all_tb.sh`

Runs every bench in `BENCH_ORDER`, writing per-bench logs to `sim/logs/xsim/`.
It also accepts plusargs and a bench subset — see
[section 2](#2-running-tests-and-soaking-seeds).

It keys off a single line every bench prints:

```
  <bench_name> : <N> checks, <M> failures
```

**A bench that builds and runs but prints no summary line is treated as a
FAILURE.** That is deliberate — otherwise a bench that silently stopped checking
anything would show up green.

Any `[SVA-FAIL]` line in the log (the bound assertions, [section 8](#8-assertions-sva))
also fails the bench, and the status column shows how many SVA covers were hit.

### `sim/clean.sh [--all]`

Removes build dirs, logs and waveforms. Nothing it deletes is source. You do
**not** need it to pick up edits — `run_xsim.sh` rebuilds each bench. Clean for disk space (173 MB → 1 MB)
or before archiving, not out of habit.

---

## 2. Running tests and soaking seeds

### `run_all_tb.sh` arguments

```
./sim/run_all_tb.sh [--sim xsim] [-q] [+PLUSARG=value ...] [bench ...]
```

| Argument | Effect |
|---|---|
| *(none)* | every bench, Vivado xsim |
| `--sim xsim` | accepted for old docs and habits; no effect. Any other value is an error. |
| `-q` | summary table only, no failure excerpts |
| `+NAME=value` | forwarded **verbatim to every bench that runs** |
| `<bench>` | run only the named bench(es); a typo fails immediately with the valid list |

Plusargs a bench does not read are simply ignored, so a global `+SEED=42` is safe
even though only the two constrained-random benches act on it.

### Plusargs by bench

| Bench | Plusarg | Default | Meaning |
|---|---|---|---|
| `order_book_crv` | `+SEED` | `0xC0FFEE01` | RNG seed |
| | `+NTXN` | `2000` | book transactions to generate |
| `integration_crv` | `+SEED` | `0xBEEF0001` | RNG seed |
| | `+NPKT_A` | `80` | phase A packets (mixed random traffic, error frames) |
| | `+NPKT_B` | `20` | phase B packets (minimum inter-frame gap, dense Deletes) |
| | `+NPKT_C` | `30` | phase C packets (order burst) |
| | `+ERR_PCT` | `20` | percent of phase A packets that are error frames |
| | `+REPLACE_PCT` | `0` | weight of ITCH Replace; non-zero fails today (known limitation L5) |
| | `+STALE_REFS` | `0` | 1 = also target orders evicted from the book; fails today (L6) |
| `replay` | `+FRAMES` | `sim/replay_frames.hex` | frame byte stream |
| | `+LENS` | `sim/replay_lens.hex` | per-frame lengths |
| | `+TOB` | `sim/replay_tob.hex` | expected top of book |
| `board_mirror` | `+FRAMES` | `sim/board_mirror/frames.hex` | frame byte stream |
| | `+LENS` | `sim/board_mirror/lens.hex` | per-frame lengths |
| | `+GAPS` | `sim/board_mirror/gaps.hex` | per-frame `{SW gap, capped gap}` |
| | `+GOLDEN` | `sim/board_mirror/golden.txt` | expected decoded orders |
| | `+CAPTURE` | `board_mirror_capture.txt` (in `sim/xsim_board_mirror/`) | OUCH frames captured at the pins |

Every randomised bench **prints its seed on the first line of output and again in
the failure summary**, so a failing log always tells you how to reproduce it.

### Soak recipes

Both runners exit non-zero on failure, so `|| break` stops at the first bad seed
and leaves its log in place.

```bash
# One bench across several seeds -- the usual quick soak
for s in 1 42 777 31337; do
  ./sim/run_all_tb.sh -q order_book_crv +SEED=$s || break
done

# Whole regression across 20 seeds, stopping at the first failure
for s in $(seq 1 20); do
  echo "=== seed $s ==="
  ./sim/run_all_tb.sh -q +SEED=$s || { echo "FAILED at seed $s"; break; }
done

# Deep soak of one bench (minutes, not seconds)
./sim/run_order_book_crv_tb.sh +SEED=7 +NTXN=200000

# Both constrained-random benches, one seed
./sim/run_all_tb.sh order_book_crv integration_crv +SEED=777

# Reproduce a specific reported failure
./sim/run_order_book_crv_tb.sh +SEED=3237998081
```

### `regression_crv.sh` — the CRV seed regression (xsim)

For the two constrained-random benches specifically, `sim/regression_crv.sh` runs
the multi-seed sweep for you. Unlike the `|| break` recipes above it **does not
stop on the first failure** — it runs the whole range and reports which seeds
failed. Each bench is elaborated once and re-run per seed, so it is far quicker
than a rebuild-per-seed loop.

```bash
./sim/regression_crv.sh                 # both CRV benches, seeds 1..20
./sim/regression_crv.sh --seeds 1 100   # seeds 1..100
./sim/regression_crv.sh +NPKT_C=400     # forward extra plusargs to every run
```

xsim-only. Per-seed logs land in `sim/xsim_regression_<bench>/run_seed<N>.log`,
and the summary ends with a compact `failing seeds:` line. (`+SEED=1` and
`+SEED=3` were the standing repros of the TX CDC FIFO overflow before it was
fixed — L1 in `docs/known_limitations.md`; both pass now.)

Each seed line also shows that seed's coverage total. Every seed writes an xsim
coverage database, and after the sweep `xcrg` merges them per bench and prints
the merged score per covergroup, plus any coverpoint or cross that no seed fully
covered. The merged text report is in
`sim/xsim_regression_<bench>/xcrg_report/functionalCoverageReport/`.

### Reading the result

```
BENCH                            CHECKS    FAILS   STATUS
order_book_crv                   177988        0   PASS
```

Per-bench logs land in `sim/logs/<simulator>/<bench>.log`. A bench that builds
and runs but prints **no summary line** is reported as a failure, not a pass --
otherwise a bench that silently stopped checking anything would look green.

Some checks are labelled `KNOWN GAP` — a defect that is understood, documented in
`docs/known_limitations.md`, and deliberately not fixed. Those report loudly but
do not fail the regression, and they invert into real failures once the
underlying defect is fixed. (The TX CDC FIFO overflow, L1, was made a hard check
and then fixed — its invariant `C1` now passes and guards against regression.)

---

## 3. The benches

| Bench | Testbench | What it proves |
|---|---|---|
| `cdc_fifo` | `tb/ip/cdc_fifo/axis_cdc_fifo_tb.sv` | Gray-pointer CDC FIFO, full/empty corners |
| `rx_mac` | `tb/rx_mac/rx_mac_tb.sv` | RGMII ingress, preamble/L2/FCS stripping, CRC error flag |
| `tx_mac` | `tb/ip/tx_mac/tx_mac_core_tb.sv` | Ethernet framing, padding, FCS generation |
| `parser` | `tb/parser/cut_through_parser_tb.sv` | ITCH decode, order-reference table, UDP checksum |
| `order_book` | `tb/order_book/order_book_array_tb.sv` | Directed book transactions, top-of-book strobes |
| `order_book_crv` | `tb/order_book/order_book_crv_tb.sv` | **Constrained random** book torture vs a reference model |
| `alpha_engine` | `tb/alpha_engine/alpha_engine_core_tb.sv` | EMA mean-reversion strategy, FS-7 cycle budget |
| `risk_gateway` | `tb/risk_gateway/risk_gateway_tb.sv` | Quantity/value/rate/kill-switch checks |
| `tx_gen` | `tb/tx_gen/outbound_tx_generator_tb.sv` | OUCH Enter Order encoding, IP/UDP wrapping |
| `integration` | `tb/top/commontrader_top_tb.sv` | **Full chip**, RGMII in → RGMII out, hand-built packets |
| `replay` | `tb/top/commontrader_replay_tb.sv` | **Full chip** with real recorded market data |
| `integration_crv` | `tb/top/commontrader_crv_tb.sv` | **Full chip, constrained random** — randomised traffic shape and timing, invariant checks |
| `board_mirror` | `tb/top/commontrader_board_mirror_tb.sv` | **Full chip as synthesised** (no parameter overrides), fed the frames the SW sends; output decoded by the SW's own parser and compared with a golden file (section 4b) |

The three that matter most, and why they are not redundant:

- **`integration`** proves one hand-built packet produces one correct OUCH order,
  field by field, through every block including both CDC FIFOs and both MACs.
- **`order_book_crv`** explores state space the directed benches cannot: 16-level
  sorted insert / tail eviction / shift-up-on-delete under randomised pressure,
  checked against a behavioural reference after **every** transaction.
- **`replay`** streams an actual recorded feed and cross-checks the book against
  an independent software model. Real data, real price distribution, real
  erroneous ticks.
- **`integration_crv`** randomises traffic shape and timing and checks invariants
  that need no golden model. This is what found the TX CDC FIFO overflow recorded
  as L1 in `docs/known_limitations.md` — **since fixed** (a write-side start gate
  on the TX FIFO); its invariant `C1` now passes and stands as a regression guard.

Benches pin known defects rather than hiding them: a check labelled `KNOWN GAP`
reports loudly, does not fail the regression, and inverts into a real failure the
moment the underlying defect is fixed. The TX CDC FIFO overflow (L1) went the full
route — `KNOWN GAP` → hard failure → fixed — and its check `C1` now passes, failing
again only if the defect returns. See `docs/known_limitations.md`.

---

## 4. The replay stimulus: `csv_to_itch.py` and the `.hex` files

The `.hex` files in `sim/` are **generated stimulus, not source.** They are
gitignored and rebuilt on demand.

### What the script does

The software team's pipeline emits an MBO (market-by-order) CSV. The hardware
expects ITCH messages inside MoldUDP64 inside UDP inside IPv4 inside Ethernet.
`csv_to_itch.py` bridges the two, and simultaneously runs a **reference order
book** so the testbench has something to check against.

```
sw/data_pipeline/data/synthetic_mbo_stream.csv
   |  timestamp, message_type, order_id, side, price, size
   |
   |  per row:
   |    'A' -> ITCH Add Order    (36 B)      'X' -> ITCH Order Cancel (23 B)
   |    'C' -> ITCH Order Delete (19 B, legacy CSVs only)
   |    price * 10^4 -> uint32 (OUCH 5.0 has 4 implied decimals)
   |    order_id % N -> ITCH Stock Locate  (the CSV has NO symbol column)
   v
   batch --per-frame messages (default 8)
   |
   +--> MoldUDP64 header ---> UDP (+ checksum) ---> IPv4 ---> Ethernet (+ FCS)
   |                                                              |
   |                                                              v
   |                                                    replay_frames.hex
   |                                                    replay_lens.hex
   |
   +--> reference price-level book (mirrors order_book_array.sv,
        NOT a matching engine -- it never crosses trades)
                                                              |
                                                              v
                                                     replay_tob.hex
```

### The output files

| File | Format | Loaded into |
|---|---|---|
| `replay_frames.hex` | one byte per line, hex; all frames concatenated | `logic [7:0] fr_bytes[]` |
| `replay_lens.hex` | one frame length per line (4 hex digits) | `logic [15:0] fr_lens[]` |
| `replay_tob.hex` | one 128-bit word per line, `{bid_px, bid_qty, ask_px, ask_qty}`, **`NUM_ASSETS` lines per frame** | `logic [127:0] exp_tob[]` |
| `replay_meta.txt` | human-readable summary | — |

All three are read with `$readmemh`. That is why the stimulus is a flat hex file rather than, say, a DPI call or
a CSV parsed in SystemVerilog.

**The frames do not contain the preamble.** `build_frame()` starts at the
destination MAC. The testbench prepends `7 x 0x55` + `0xD5` itself, because
preamble length is a property of the transmitter, not of the frame.

### Running it

```bash
python3 sim/csv_to_itch.py --events 4000 --out sim/replay
./sim/run_replay_tb.sh                    # uses whatever is in sim/
./sim/run_replay_tb.sh --events 4000      # regenerate, then run
```

Two flags exist because the corresponding decisions are **not settled** — see
`docs/hw_sw_interface.md`:

- `--symbols N` — how many Stock Locates to spread events across. The CSV has no
  symbol column at all, so any assignment is a test-harness choice.
- `--price-scale` — fixed-point multiplier, default `10^4`. At that scale the
  feed's maximum price leaves only 1.43x of uint32 headroom.

Two more flags select a stream shape:

- `--only-ticker SYM` — route every event to one ticker's Stock Locate.
- `--sw-compat` — build the stream the way `make hardware-test` sends it: one
  message per datagram, locate 1 (MSFT), the CSV order id as the ITCH reference,
  a MoldUDP64 session of ten zero bytes and a sequence number counting from 1.
  The ITCH timestamp is still 0 and there is no pacing.

An `X` row becomes an ITCH Cancel for the CSV size. The reference book applies it
the way the parser does: the remaining shares set the level quantity, and 0
remaining removes the level. The script warns if two live orders would share a
parser order-table slot (the low 10 bits of the reference).

---

## 4b. The board mirror: `sim/tools/` and `sim/board_mirror/`

`board_mirror` runs `commontrader_top` exactly as synthesis builds it (default
parameters, real reset timers) and drives it with the frames the software sends
to the board (`make -C sw/engine run SCALE=1.0 ITCH_ADDR=192.168.0.1`). Both ends
use the software's own code, compiled read-only from
`sw/engine/network/src/protocol.cpp`:

```
sw/data_pipeline/data/synthetic_mbo_stream.bin
   |  sim/tools/itch_dump.cpp: protocol::to_itch + to_moldudp64, one message
   |  per datagram, locate 1, sequence from 1, SW pacing gaps (capped)
   v
sim/board_mirror/{frames,lens,gaps}.hex, meta.txt        (checked in)
   |  board_mirror bench: RGMII in -> commontrader_top -> RGMII out
   v
sim/xsim_board_mirror/board_mirror_capture.txt          (one OUCH frame per line)
   |  sim/tools/ouch_decode.cpp: FCS, IPv4, UDP :50001, then the SW's
   |  ouch_frame_len + from_ouch, as OnlineSimulation::ouch_udp_loop does
   v
sim/board_mirror/golden.txt                              (checked in)
```

The bench decodes every frame itself as well, and M7 compares its decode with
`golden.txt` line by line. A difference means the board would send something
different, or the software would read it differently.

**Pacing.** At `SCALE=1.0` the software waits seconds between records; the
stimulus caps each gap at 50 µs (`--max-gap-us`). Two things depend on time:

- The risk gateway's token bucket. After a capped gap the bench keeps idling
  while the bucket is empty, up to the software's real gap, so no order is
  refused that the board would accept (M5).
- The alpha engine's `RATE_LIMIT`, compared on the 16-bit wrapping timestamp.
  For gaps over 291 µs the board's outcome depends on where in the wrap an order
  lands; the bench's is fixed by the simulated gaps. See
  `docs/known_limitations.md`.

**Tools.** `sim/tools/board_mirror.sh` builds both tools with g++ into
`sim/obj_tools/` (gitignored) and runs them. Git Bash has no g++, so on Windows
it goes through WSL; pick a distro that has g++ with `WSL_DISTRO`:

```bash
WSL_DISTRO=Ubuntu-24.04 ./sim/tools/board_mirror.sh stimulus   # rewrite the .hex files (60 records)
./sim/run_all_tb.sh board_mirror                               # run the bench
WSL_DISTRO=Ubuntu-24.04 ./sim/tools/board_mirror.sh check      # SW decode vs golden
WSL_DISTRO=Ubuntu-24.04 ./sim/tools/board_mirror.sh golden     # accept the capture as the new golden
```

**When to regenerate.** After an intended change to what the chip sends (alpha
strategy, risk limits, TX format), or to the wire protocol in `sw/`: run the
bench (M7 fails), check the new orders are right, then `golden` and run again.
`stimulus` only needs re-running if the input side changed (`protocol.cpp`'s ITCH
encoder, the `.bin` file, or the options).

The bench takes about 2-3 minutes: 22 ms of simulated reset, then the stream.

---

## 5. Writing a new bench

1. Write `tb/<block>/<name>_tb.sv`. It **must** print, once, at the end:

   ```systemverilog
   $display("  <name>_tb : %0d checks, %0d failures", checks, errors);
   ```

2. Add `sim/filelists/<bench>.f` listing its sources in compile order. Add the
   `tb/sva/<module>_sva.sv` file of every RTL module the bench includes, just
   before the testbench line (the testbench stays last).
3. Add one line to `BENCH_TOP` and one to `BENCH_ORDER` in `sim/benches.sh`.
4. Optionally add a `sim/run_<bench>_tb.sh` wrapper (copy any existing one).

The runners pick it up. Nothing else to touch.

---

## 6. Portability rules — learned the hard way

Every one of these came from a bug that made a bench pass in one configuration
and fail in another. Follow them or the xsim migration will hurt.

**Never drive stimulus with a non-blocking assignment on a clock edge.**

```systemverilog
// WRONG -- races the DUT's capture flops
@(posedge clk); data <= value;

// RIGHT -- change the bus mid-phase, blocking
@(negedge clk); #2; data = value;
```

Whether the DUT flop sees the old or new value depends on the simulator's NBA
ordering. On the DDR RGMII bus this landed nibbles half a byte out of phase and every frame
decoded to garbage.

**Never sample combinational DUT outputs exactly on the active edge.** Sample on
the opposite edge (mid-cycle, everything settled, no `#delay` needed). Single
cycle pulses like `tlast` and `rx_error` read as 0 otherwise.

**Monitors must only WRITE scoreboard state, never read what the test owns.**
A value written by a test task and read back inside a monitor process silently
optimises to a stale copy. Record in the monitor, compare in the test.

**Use `int` counters, not sticky `logic` flags, for cross-process state.** A
`logic` flag written by a monitor and read by the test can read as its reset
value — and the failure mode is a check that passes *vacuously*. A counter also
tells you how many times the condition fired.

**Mask signed types before widening.** `byte` is signed; `crc ^ frame_data[i]`
sign-extends anything `>= 0x80`. Write `crc ^ {24'h0, (frame_data[i] & 8'hFF)}`.

---

## 7. Constrained random

`order_book_crv` and `integration_crv` generate stimulus with SystemVerilog
classes: `rand` fields, `constraint` blocks and `randomize()`. `+SEED` seeds the
main process before any object is created, so a run is reproducible from the
seed it prints.

**Shared code** is in `tb/common/`:

| File | Contents |
|---|---|
| `ct_tb_pkg.sv` | `ref_book` (reference price-level book), CRC-32, `check_egress_frame()` (decodes and checks one OUCH frame at the pins), `LOT_SIZE`, latency window |
| `rgmii_tx_monitor.sv` | captures every frame at the RGMII TX pins into a queue |

**Reference model.** `ref_book` is a sorted list per asset and side, written as
find / insert / delete / truncate. It does not copy `order_book_array`'s
comparator, so a bug in the RTL search cannot be copied into the model.
`integration_crv` also models the parser's order-reference table.

**Coverage.** Each bench has covergroups and fails if any required bin is empty,
one check per coverpoint or cross:

| Bench | Covergroup | Covers |
|---|---|---|
| `order_book_crv` | `cg_book` | message type, side, asset (incl. out of range), book depth before the update, level hit, outcome (new / aggregate / evict / drop / modify / delete), spacing (back-to-back / short / long), top-of-book change, and crosses of type with depth, level and spacing |
| `integration_crv` | `cg_msg` | ITCH type, how an Execute/Cancel reduces the order (partial / exact / more than it has), side, asset, book depth, book outcome |
| | `cg_pkt` | phase, error-frame type, messages per packet, inter-frame gap |

Both benches also print what the stimulus **reached** (counts per outcome, per
message type, per error type), so a green run that skipped the interesting paths
is visible.

**What `integration_crv` checks.** Top of book after every packet against the
model, in all three phases, at the minimum inter-frame gap. Every egress frame
is decoded at the pins: Ethernet, IPv4 with header checksum, UDP, every OUCH
field, FCS, UserRefNum order and the latency field. It also checks the flow
invariants, that phase C reached the drop path, and that at least one frame was
checked. Error frames (bad FCS, bad UDP checksum, wrong port, IPv6 EtherType,
TCP) carry messages; the ones the filters must drop are left out of the model,
so a leaking filter fails the next top-of-book check.

**Two features are off by default** because they fail on the current RTL:
`+REPLACE_PCT` (L5 in `docs/known_limitations.md`) and `+STALE_REFS` (L6).

**xsim 2025.2 limits found while writing these benches:**

- A variable with a `dist` constraint loses its weights (draws uniformly) if it
  also appears in any other constraint, a `solve ... before`, or an inline
  `randomize() with`. The benches keep weighted fields in their own small
  classes (`book_kind`, `msg_kind`, `pkt_kind`), randomise those first, and pass
  the results to the dependent classes as plain values.
- `insert()` / `delete(i)` on a queue of packed structs can leave a stale
  element. `ref_book` rebuilds its list with `push_back` instead, and checks its
  own ordering after every change.
- `get_inst_coverage(covered, total)` crashed the simulator kernel on these
  covergroups. The benches call the no-argument form, which returns a
  percentage.
- `repeat (int'(mem[i])) @(posedge clk);` (a cast of a memory element as the
  repeat count) crashes xelab with a segmentation fault after static
  elaboration. Assign the count to an `int` first (`board_mirror` does).

---

## 8. Assertions (SVA)

Concurrent assertions live in `tb/sva/`, one file per RTL module. Each file holds
a checker module and a `bind` statement at the bottom, so every instance of the
module gets the checker with no RTL change. `synth.f` does not list them, so
synthesis and timing never see them. A bench gets a module's checks by listing
its `_sva.sv` file in `sim/filelists/<bench>.f` (before the testbench line);
`vivado/create_sim_sets.tcl` adds the same files to the GUI simulation sets.

| File | Checks |
|---|---|
| `cdc_fifo_sva.sv` | no write when full, no read when empty, each Gray pointer changes by at most one bit per clock |
| `rx_mac_core_sva.sv` | `rx_error` only one cycle after `tlast` and only for one cycle; `tvalid` only in `STREAM_PAYLOAD`; `tlast` only with `tvalid` |
| `cut_through_parser_sva.sv` | at least 21 cycles between `msg_done` pulses; resolve FSM in `R_IDLE` at every `msg_done`; `parser_error` one cycle, two cycles after `tlast` |
| `order_book_array_sva.sv` | `s_axis_tvalid` only in `IDLE` (fires on L5 with `+REPLACE_PCT`); `book_busy` falls within 8 cycles; `tob_updated` only right after `STORE` and never while that book is busy |
| `pre_trade_risk_gateway_sva.sv` | approved order exactly 5 cycles after its input, with the same tdata/tuser; `token_bucket` â‰¤ `RATE_TOKENS` |
| `outbound_tx_generator_sva.sv` | `tready` low from accept until the last byte; one 77-byte frame per accepted trade with a single `tlast`; `tlast` only with `tvalid`; every frame starts from an accept |
| `clk_rst_gen_sva.sv` | `phy_rst_n` releases only while `core_rst_n` is released; each domain reset releases on a rising edge of its own clock |

**Reporting.** A failing assertion prints `[SVA-FAIL] <module>.<property>: ...`
through `$error`. That does not change the bench's own `N checks, M failures`
line, so `run_all_tb.sh` and `regression_crv.sh` count `[SVA-FAIL]` lines (and
xsim's default `Assertion failed`) separately and fail the bench or seed on any.
xsim's exit status stays 0 either way.

**Covers.** xsim 2025.2 ignores `cover property` and `cover sequence` (warning
XSIM 43-4127), so each checker counts its conditions in plain counters and
prints `[SVA-COVER] <instance> <name> <hits>` from a `final` block. Zero hits is
not a failure (a unit bench need not reach every condition); `run_all_tb.sh`
shows how many covers were hit per bench. To list them:

```
grep '\[SVA-COVER\]' sim/logs/xsim/integration_crv.log
```

**xsim 2025.2 limits found while writing these:**

- `default disable iff` is not supported (XSIM 43-3980). Every property has its
  own `disable iff`.
- `$past` / `$rose` outside a property (in an action block or an `always`
  block) needs the clock passed explicitly: `$past(x, 1, 1, @(posedge clk))`
  (XSIM 43-4463).
- An elaboration-time `$error` in a generate block stops `xelab` with an error,
  so a parameter check written that way turns into a BUILD/RUN ERROR.
- In a `bind`, a port can be connected to an expression in the target's scope,
  e.g. `.in_idle(state == IDLE)`. That is how the checkers see FSM states
  without knowing the RTL's enum types.
