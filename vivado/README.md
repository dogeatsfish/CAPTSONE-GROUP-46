# Building the Bitstream

Synthesis → implementation → bitstream for `commontrader_top` on the AX7A200B.
Simulation is in [`../verif/README.md`](../verif/README.md).

```text
constraints/commontrader_pins.xdc      pin locations, I/O standards
constraints/commontrader_timing.xdc    clocks, clock crossings, RGMII pin timing, CDC waivers
scripts/run_lint.py, run_lint.tcl      RTL lint (section 4)
scripts/make_reports.tcl               post-implementation reports (section 2)
scripts/check_warnings.py              checks the reports against the known warnings
scripts/create_sim_sets.tcl,
  run_bench.tcl                        GUI simulation (verif/README.md)
scripts/compile_alpha_engine.tcl       out-of-context alpha engine build (Compile API)
bitstream/commontrader_top.bit         last released bitstream
```

Everything the scripts generate goes to `vivado/build/` (gitignored). The
project file `CAPSTONE.xpr` and its run folders are gitignored too.

## 1. Before you run synthesis

| Check | Why |
|---|---|
| Part is `xc7a200tfbg484-2` | `-1L` is the 0.9 V part, with the wrong timing models |
| Top is `commontrader_top` | otherwise a testbench gets synthesized |
| `-verilog_define SYNTHESIS` in the synthesis options | **the one people forget.** Without it you get the simulation models: no MMCM, no 225 MHz clock |
| Both XDC files in `constrs_1` | no constraints, no meaningful timing |

```tcl
set_property -name {STEPS.SYNTH_DESIGN.ARGS.MORE OPTIONS} -value {-verilog_define SYNTHESIS} -objects [get_runs synth_1]
set_property top commontrader_top [current_fileset]
```

## 2. After implementation: what to check

Write the reports and check them, from the repo root:

```bash
python vivado/scripts/check_warnings.py --make   # write the reports (1 to 2 min, no synthesis)
python vivado/scripts/check_warnings.py          # check them
```

`--make` runs Vivado in batch on the newest routed checkpoint. In the GUI with
the implemented design open, `source {<repo>/vivado/scripts/make_reports.tcl}`
does the same. The reports go to `vivado/build/impl_reports/`, replacing the
last build's.

`check_warnings.py` prints WNS and WHS and flags any warning not on its known
list. Also check by eye:

- WNS and WHS at least 0 on every clock.
- No Critical in the CDC report.
- Utilization under 80 % (NF-3); last build 7.9 %.
- The logs have no `latch`, `Common 17-55` (a constraint matched nothing) or
  `Vivado_Tcl 4-926` (a waiver failed).

| You see | It means |
|---|---|
| no 225 MHz clock | the `SYNTHESIS` define is missing |
| CDC Critical | a new crossing without a synchroniser, or a waiver didn't apply |
| WNS < 0 | see the tight paths in [`../rtl/README.md`](../rtl/README.md#timing), then pipeline the path or try `Performance_ExplorePostRoutePhysOpt` |
| RX setup or hold failing | change `RX_IDELAY_TAPS` in `commontrader_top.sv` (78 ps per tap) |

If a build misses by 0.2 ns or less, try overconstraining before changing RTL
(not yet tried here): add 0.15 ns of setup uncertainty on `core_clk_unbuf`
before placement and remove it before routing, with two one-line Tcl hooks:

```tcl
# overconstrain_on.tcl:   set_clock_uncertainty -setup 0.150 [get_clocks core_clk_unbuf]
# overconstrain_off.tcl:  set_clock_uncertainty -setup 0     [get_clocks core_clk_unbuf]
set_property STEPS.PLACE_DESIGN.TCL.PRE {<path>/overconstrain_on.tcl}  [get_runs impl_1]
set_property STEPS.ROUTE_DESIGN.TCL.PRE {<path>/overconstrain_off.tcl} [get_runs impl_1]
```

## 3. Bitstream and programming

A full build takes about 40 minutes on a 4-core laptop: synthesis 5,
implementation 30, bitstream 3.

**Generate Bitstream**, then Hardware Manager → Open Target → Program Device.
LED1 blinks once a second once a gigabit link is up. Then follow
[`../setup/README.md`](../setup/README.md).

Never accept Vivado's offer to save constraints after typing one in the Tcl
console: it rewrites both XDC files and drops their comments.

## 4. Lint

Vivado's linter finds width mismatches, mixed signed and unsigned arithmetic
and unused signals. Run it after an RTL change, before a build (about 2 min):

```bash
python vivado/scripts/run_lint.py
```

The full report is at the end of `vivado/build/lint.log`. These messages are
known and accepted; anything else is new.

| Rule | Where | Why it is accepted |
|---|---|---|
| ASSIGN-1 | `outbound_tx_generator.sv`, IP checksum folds | the real ranges fit |
| ASSIGN-1 | `pre_trade_risk_gateway.sv`, token bucket sum | real range −1 to 27, sized on purpose |
| ASSIGN-1 | `pre_trade_risk_gateway.sv`, `refund_q` | at most 10, fits 4 bits |
| ASSIGN-1 | `alpha_engine_core.sv`, `s1_ema_delta_raw` | the sum fits 34 signed bits |
| ASSIGN-10 | `alpha_engine_core.sv`, `depth_rd_data` unread | port for student engines |
| ASSIGN-6 | `commontrader_top.sv`, `reduce_miss_count`, `ts_wrapped` | status for a logic analyser and the future register file |
| ASSIGN-6 | `commontrader_top.sv`, `rx_fifo_wr_ready` | the RX MAC can't pause the PHY |
| ASSIGN-6 | `portfolio_state.sv`, `trade_in[timestamp]` | the portfolio doesn't use the timestamp |
