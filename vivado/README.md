# Bitstream build

`vivado/` holds the constraints and the scripts that build and check the bitstream for `commontrader_top` on the AX7A200B. A build is synthesis, implementation and bitstream generation in the Vivado project. After a build, check it from the repo root:

```bash
python vivado/scripts/check_warnings.py --make   # write the reports (1 to 2 min, no synthesis)
python vivado/scripts/check_warnings.py          # check them
```

This table lists what the folder holds.

| Path                                           | Holds                                                                  |
| ---------------------------------------------- | ---------------------------------------------------------------------- |
| `constraints/commontrader_pins.xdc`            | pin locations, I/O standards                                           |
| `constraints/commontrader_timing.xdc`          | clocks, clock crossings, RGMII pin timing, CDC waivers                 |
| `scripts/run_lint.py`, `run_lint.tcl`          | RTL lint (section 4)                                                   |
| `scripts/make_reports.tcl`                     | post-implementation reports (section 2)                                |
| `scripts/check_warnings.py`                    | checks the reports against the known warnings                          |
| `scripts/create_sim_sets.tcl`, `run_bench.tcl` | simulation in the Vivado GUI ([`verif/README.md`](../verif/README.md)) |
| `scripts/compile_alpha_engine.tcl`             | out-of-context alpha engine build, used by the software's Compile API  |
| `bitstream/commontrader_top.bit`               | last released bitstream                                                |

The scripts write everything they generate to `vivado/build/`. That folder, the project file `CAPSTONE.xpr` and its run folders are gitignored.

## 1. Before you run synthesis

The Vivado project file is not in the repo, so every computer has its own. To make one, create an RTL project for part `xc7a200tfbg484-2`, add the 15 files listed in `verif/filelists/synth.f` as design sources, and add both XDC files as constraints. Then check the settings in this table. Each one fails quietly when it is wrong.

| Setting                                                       | Why                                                                                                |
| ------------------------------------------------------------- | -------------------------------------------------------------------------------------------------- |
| Part is `xc7a200tfbg484-2`                                    | `-1L` is the 0.9 V part, with the wrong timing models                                              |
| Top is `commontrader_top`                                     | otherwise a testbench gets synthesized                                                             |
| Synthesis strategy `Flow_PerfOptimized_high`                  | the strategy timing was closed with                                                                |
| `-verilog_define SYNTHESIS` in the synthesis options          | The one people forget. Without it you get the simulation models, with no MMCM and no 225 MHz clock |
| Implementation strategy `Performance_ExplorePostRoutePhysOpt` | the strategy timing was closed with. It adds a physical optimization pass after routing            |
| Both XDC files in `constrs_1`                                 | without constraints the timing report means nothing                                                |

These commands set all of them in the Tcl console. Set the strategy before the define, because choosing a strategy can reset the other synthesis options. Vivado then shows the synthesis strategy with a `*`, which only means an option was changed.

```tcl
set_property top commontrader_top [current_fileset]
set_property strategy Flow_PerfOptimized_high [get_runs synth_1]
set_property -name {STEPS.SYNTH_DESIGN.ARGS.MORE OPTIONS} -value {-verilog_define SYNTHESIS} -objects [get_runs synth_1]
set_property strategy Performance_ExplorePostRoutePhysOpt [get_runs impl_1]
```

## 2. Checks after implementation

`check_warnings.py --make` runs Vivado in batch on the newest routed checkpoint and writes the reports to `vivado/build/impl_reports/`, replacing the last build's. With the implemented design open in the GUI, `source {<repo>/vivado/scripts/make_reports.tcl}` does the same.

`check_warnings.py` then prints WNS and WHS, the worst setup and hold slack. Slack is the time to spare on a path, and it must not be negative. The script also flags any warning that is not on its known list. Check these by eye as well:

- WNS and WHS are at least 0 ns on every clock.
- The CDC report has no Critical item.
- Utilization is under 80 % (NF-3). The last build used 7.8 %.
- The logs have no `latch`, no `Common 17-55` (a constraint matched nothing) and no `Vivado_Tcl 4-926` (a waiver failed).

This table lists what the common failures mean.

| You see                  | It means                                                                                  |
| ------------------------ | ----------------------------------------------------------------------------------------- |
| no 225 MHz clock         | the `SYNTHESIS` define is missing                                                         |
| CDC Critical             | a new crossing without a synchroniser, or a waiver didn't apply                           |
| WNS < 0 ns               | see the tight paths in [`rtl/README.md`](../rtl/README.md#timing), then pipeline the path |
| RX setup or hold failing | change `RX_IDELAY_TAPS` in `commontrader_top.sv` (78 ps per tap)                          |

If a build misses by 0.2 ns or less, you can try overconstraining before you change RTL. Add 0.15 ns of setup uncertainty on `core_clk_unbuf` before placement and remove it before routing, with two one-line Tcl hooks. This has not been tried on this design.

```tcl
# overconstrain_on.tcl:   set_clock_uncertainty -setup 0.150 [get_clocks core_clk_unbuf]
# overconstrain_off.tcl:  set_clock_uncertainty -setup 0     [get_clocks core_clk_unbuf]
set_property STEPS.PLACE_DESIGN.TCL.PRE {<path>/overconstrain_on.tcl}  [get_runs impl_1]
set_property STEPS.ROUTE_DESIGN.TCL.PRE {<path>/overconstrain_off.tcl} [get_runs impl_1]
```

## 3. Bitstream and programming

A full build takes about 40 minutes on a 4-core laptop. Synthesis takes 5 minutes, implementation 30 and the bitstream 3.

1. Click Generate Bitstream.
2. Open Hardware Manager, then Open Target, then Program Device.
3. Check that LED1 blinks once a second. It does so once a gigabit link is up.
4. Continue with [`setup/README.md`](../setup/README.md).

Decline Vivado's offer to save constraints after you type one in the Tcl console. It rewrites both XDC files and drops their comments.

## 4. Lint

Vivado's linter finds width mismatches, mixed signed and unsigned arithmetic and unused signals. Run it after an RTL change, before a build. It takes about 2 minutes.

```bash
python vivado/scripts/run_lint.py
```

The full report is at the end of `vivado/build/lint.log`. The messages in this table are known and accepted. Anything else is new.

| Rule      | Where                                                    | Why it is accepted                                       |
| --------- | -------------------------------------------------------- | -------------------------------------------------------- |
| ASSIGN-1  | `outbound_tx_generator.sv`, IP checksum folds            | the real ranges fit                                      |
| ASSIGN-1  | `pre_trade_risk_gateway.sv`, token bucket sum            | real range 0 to 27, sized on purpose                     |
| ASSIGN-1  | `pre_trade_risk_gateway.sv`, `refund_q`                  | at most 10, fits 4 bits                                  |
| ASSIGN-1  | `alpha_engine_core.sv`, `s1_ema_delta_raw`               | the sum fits 34 signed bits                              |
| ASSIGN-10 | `alpha_engine_core.sv`, `depth_rd_data` unread           | port for student engines                                 |
| ASSIGN-6  | `commontrader_top.sv`, `reduce_miss_count`, `ts_wrapped` | status for a logic analyser and the future register file |
| ASSIGN-6  | `commontrader_top.sv`, `rx_fifo_wr_ready`                | the RX MAC can't pause the PHY                           |
| ASSIGN-6  | `portfolio_state.sv`, `trade_in[timestamp]`              | the portfolio doesn't use the timestamp                  |
