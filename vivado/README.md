# Building the Bitstream

Synthesis → implementation → bitstream for `commontrader_top` on the AX7A200B.
Simulation (including the Vivado GUI flow) is in [`../verif/README.md`](../verif/README.md).

```text
constraints/commontrader_pins.xdc      pin locations, I/O standards
constraints/commontrader_timing.xdc    clocks, clock-domain crossings, RGMII pin timing, CDC waivers
scripts/create_sim_sets.tcl            GUI simulation helpers, sourced in the open project
scripts/run_bench.tcl                  (create_sim_sets.tcl deletes and recreates every
                                       sim_<bench> set from verif/filelists/; re-run it when a
                                       testbench file is added)
scripts/compile_alpha_engine.tcl       out-of-context alpha engine build (Compile API)
scripts/run_lint.py                    RTL linter on the synthesis sources (section 4):
scripts/run_lint.tcl                   the .py finds Vivado and runs the .tcl
scripts/make_reports.tcl               post-implementation reports into build/impl_reports/ (section 2)
scripts/check_warnings.py              checks those reports against the known warnings (--make runs the .tcl)
bitstream/commontrader_top.bit         last released bitstream
```

The project file (`CAPSTONE.xpr`), run directories and `build/` are gitignored.
Everything the scripts generate (logs, reports, Vivado temp files) goes to
`vivado/build/`. To clean up, delete that folder.

## 1. Before you run synthesis

| Check | Why |
|---|---|
| Part is `xc7a200tfbg484-2` (Settings → General) | `-1L` is the 0.9 V part: wrong timing models |
| Top is `commontrader_top` | otherwise a testbench gets synthesized |
| `-verilog_define SYNTHESIS` in synth_design More Options | **the one people forget.** Without it you get the simulation models (no MMCM, no real clock) |
| Both XDC files in `constrs_1` | no constraints, no meaningful timing |

```tcl
set_property -name {STEPS.SYNTH_DESIGN.ARGS.MORE OPTIONS} -value {-verilog_define SYNTHESIS} -objects [get_runs synth_1]
set_property top commontrader_top [current_fileset]
```

## 2. After implementation: what to check

Write the reports of the latest build into `vivado/build/impl_reports/`. The folder
always holds the latest build only, each run clears the old reports. There are
two ways.

In the GUI, with the implemented design open, in the Tcl console:

```tcl
source {<repo>/vivado/scripts/make_reports.tcl}
```

Or from a terminal, in the repo root:

```bash
python vivado/scripts/check_warnings.py --make
```

This runs Vivado in batch mode on the newest routed checkpoint
(`CAPSTONE.runs/impl_1/*_routed.dcp`). It takes about 1 to 2 minutes and does no
synthesis or implementation. Then check the result, in any terminal:

```bash
python vivado/scripts/check_warnings.py
```

The reports are timing_summary, cdc, cdc_details, methodology, drc, clocks,
bus_skew, utilization, utilization_hier, worst_setup, worst_hold, rx_input and
tx_output (all `.rpt`), and `build_info.txt` with the checkpoint and the time.
Look for these things. WNS and WHS at least 0 on every clock with 0 failing
endpoints. No Critical in the CDC report (FIFO reads and reset flops are
waived). The 4 Gray-pointer buses within 4.0 ns in bus_skew. Utilization well
under 80 % (NF-3), last build 7.9 %. The clocks are rgmii_rx_clk 8 ns,
board_clk 5 ns and core_clk_unbuf 4.444 ns.

Also search the logs for `latch` (must be 0), `Common 17-55` (a constraint
matched nothing) and `Vivado_Tcl 4-926` (a waiver failed).

| You see | It means |
|---|---|
| no 225 MHz clock | `SYNTHESIS` define missing |
| CDC Critical | a new crossing without a synchroniser, or a waiver didn't apply |
| WNS < 0 | list paths with `report_timing -max_paths 200 -slack_lesser_than 0` first. The last build's tightest paths, and the next step for the worst one, are listed in [`../rtl/README.md`](../rtl/README.md#timing): look there. Then pipeline the cone, or try `Performance_ExplorePostRoutePhysOpt` |
| RX hold or setup failing | change `RX_IDELAY_TAPS` in `commontrader_top.sv` (78 ps per tap) |

Timing history and the current numbers: [`../rtl/README.md`](../rtl/README.md#timing).

**A build that misses by a little (about 0.2 ns or less).** Before changing
RTL, make placement aim higher than the real target: add setup uncertainty on
the core clock before placement and take it off before routing (Vivado's
methodology guide, "Overconstraining the Design"; never more than 0.5 ns).
Not yet tried on this design. Two one-line Tcl files, hooked to the run:

```tcl
# overconstrain_on.tcl:   set_clock_uncertainty -setup 0.150 [get_clocks core_clk_unbuf]
# overconstrain_off.tcl:  set_clock_uncertainty -setup 0     [get_clocks core_clk_unbuf]
set_property STEPS.PLACE_DESIGN.TCL.PRE {<path>/overconstrain_on.tcl}  [get_runs impl_1]
set_property STEPS.ROUTE_DESIGN.TCL.PRE {<path>/overconstrain_off.tcl} [get_runs impl_1]
```

## 3. Bitstream and programming

How long a build takes on a 4-core / 8-thread laptop (i5-1035G7, 8 GB), with
the Explore directives on every implementation step:

| Step | Usual | 2026-12-08 run, simulations running beside it |
|---|---|---|
| Synthesis | about 5 min | 8.5 min |
| Implementation | about 30 min | 41.5 min (placement 22, routing 9) |
| Bitstream | about 3 min | 3 min (half of it reloading the routed design) |

Don't accept Vivado's offer to save constraints after typing a constraint or
waiver in the Tcl console: it rewrites both XDC files in its own form and
drops their comments. Edit the files by hand instead.

**Generate Bitstream**, then Hardware Manager → Open Target → Program Device.
LED1 should start blinking once a second (needs a gigabit link). Then follow
[`../setup/README.md`](../setup/README.md).

## 4. Lint

Vivado's linter checks the RTL for width mismatches, mixed signed/unsigned
arithmetic and unused signals. Run it after an RTL change, before a build:

```bash
python vivado/scripts/run_lint.py
```

The same command works in Git Bash, PowerShell, cmd, Linux and WSL (`python3`
where `python` is not found), from the repo root. It finds Vivado (on `PATH`,
in `XILINX_VIVADO`, or in the usual install folders), takes about 2 minutes
and prints the linter's summary table. The full report is at the end of
`vivado/build/lint.log`. Run of 2026-12-13, after the readability pass: 10
messages, none a bug. Every one is listed here; a message not in the table
is new.

| Rule | Where | Why it is accepted |
|---|---|---|
| ASSIGN-1 | `outbound_tx_generator.sv`, IP checksum folds (`ip_csum_fold1_q`, `ip_csum_pre_q`) | the operands' real ranges fit (at most 65,538, then at most 65,535) |
| ASSIGN-1 | `pre_trade_risk_gateway.sv`, token bucket (the signed sum into the next bucket) | real range -1 to 27, sized on purpose (comment there) |
| ASSIGN-1 | `pre_trade_risk_gateway.sv`, token refunds (`refund_q`) | at most 10, fits 4 bits |
| ASSIGN-1 | `alpha_engine_core.sv`, EMA delta plus inventory (`s1_ema_delta_raw`) | prices are below 2^32, so the delta is below 2^32 in size and the inventory below 2^31: the sum fits 34 signed bits |
| ASSIGN-10 | `alpha_engine_core.sv`: `depth_rd_data` unread | port for student engines; the default engine doesn't use depth |
| ASSIGN-6 | `commontrader_top.sv`: `reduce_miss_count`, `ts_wrapped` | status for a logic analyser and the future register file (TODO "PCIe register file and OUCH ingress") |
| ASSIGN-6 | `commontrader_top.sv`: `rx_fifo_wr_ready` | the RX MAC can't pause the PHY, so it never looks at the FIFO's ready |
| ASSIGN-6 | `portfolio_state.sv`: `trade_in[timestamp]` | the portfolio does not use the trade's timestamp; the field stays in the shared trade struct |
