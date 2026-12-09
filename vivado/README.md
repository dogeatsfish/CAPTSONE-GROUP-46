# Building the Bitstream

Synthesis → implementation → bitstream for `commontrader_top` on the AX7A200B.
Simulation (including the Vivado GUI flow) is in [`../sim/README.md`](../sim/README.md).

```
constraints/commontrader_pins.xdc      pin locations, I/O standards
constraints/commontrader_timing.xdc    clocks, clock-domain crossings, RGMII pin timing, CDC waivers
create_sim_sets.tcl, run_bench.tcl     GUI simulation helpers (create_sim_sets.tcl deletes and
                                       recreates every sim_<bench> set from sim/filelists/;
                                       re-run it when a testbench file is added)
scripts/compile_alpha_engine.tcl       out-of-context alpha engine build (Compile API)
bitstream/commontrader_top.bit         last released bitstream
```

The project file (`CAPSTONE.xpr`), run directories and `report_*` folders are
gitignored.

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

Open the implemented design and run:

```tcl
report_timing_summary      ;# WNS >= 0 and WHS >= 0 on every clock, 0 failing endpoints
report_clocks              ;# rgmii_rx_clk 8 ns, board_clk 5 ns, core_clk_unbuf 4.444 ns
report_cdc                 ;# no Critical (FIFO reads and reset flops are waived)
report_bus_skew            ;# 4 Gray-pointer buses within 4.0 ns
report_utilization         ;# well under 80 % (NF-3); last build 7.6 %
report_timing -from [get_ports {rgmii_rxd[*] rgmii_rx_ctl}] -delay_type min_max   ;# RX pins
report_timing -to   [get_ports {rgmii_txd[*] rgmii_tx_ctl}] -delay_type min_max   ;# TX pins
```

Also search the logs: `latch` (must be 0), `Common 17-55` (a constraint matched
nothing), `Vivado_Tcl 4-926` (a waiver failed).

| You see | It means |
|---|---|
| no 225 MHz clock | `SYNTHESIS` define missing |
| CDC Critical | a new crossing without a synchroniser, or a waiver didn't apply |
| WNS < 0 | list paths with `report_timing -max_paths 200 -slack_lesser_than 0` first. Last build's worst path was the parser checksum adder at +0.072 ns, so look there ([TODO.md](../TODO.md) item 1). Then pipeline the cone, or try `Performance_ExplorePostRoutePhysOpt` |
| RX hold or setup failing | change `RX_IDELAY_TAPS` in `commontrader_top.sv` (78 ps per tap) |

Timing history and the current numbers: [`../rtl/README.md`](../rtl/README.md#timing).

## 3. Bitstream and programming

**Generate Bitstream**, then Hardware Manager → Open Target → Program Device.
LED1 should start blinking once a second (needs a gigabit link). Then follow
[`../setup/README.md`](../setup/README.md).
