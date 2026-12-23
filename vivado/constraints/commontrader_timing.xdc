#==============================================================================
# commontrader_timing.xdc  --  clock + CDC constraints for commontrader_top
#
# BOARD-INDEPENDENT. These derive from the RTL, not the Alinx board, and are what
# synthesis needs to be meaningful and what makes the clock-domain crossings
# safe. Pin LOCs and I/O standards are board-specific and live in
# commontrader_pins.xdc. The RGMII I/O timing is in section 7 below.
#
# Clock domains (rtl/common/clk_rst_gen.sv):
#   rgmii_rx_clk  125 MHz  input from the PHY; clocks RX MAC, TX MAC, FIFO PHY sides
#   core_clk      225 MHz  MMCM output (VCO 1125 MHz, /5); clocks parser/book/alpha/risk/tx_gen
#   board_clk     200 MHz  board oscillator; reset debounce, PHY reset timer,
#                          MMCM sequencer and link-flap watchdog (clk_rst_gen)
# The only legal crossings are the two CDC FIFOs (rtl/common/cdc_fifo.sv), the
# kill_switch and trading_hold synchronisers (commontrader_top) and the
# reset/status and core_used synchronisers in clk_rst_gen. Everything below
# exists to constrain them.
#==============================================================================

#------------------------------------------------------------------------------
# 1. Primary clocks.
#    (The pin LOC / IOSTANDARD for each is set in commontrader_pins.xdc.)
#------------------------------------------------------------------------------
create_clock -name rgmii_rx_clk -period 8.000 [get_ports rgmii_rx_clk]
create_clock -name board_clk -period 5.000 [get_ports sys_clk_p]

# core_clk (225 MHz) is produced by the MMCM (CLKFBOUT_MULT_F=9.0, CLKOUT0_DIVIDE_F=5.0)
# and is AUTO-DERIVED by Vivado from rgmii_rx_clk -- do NOT declare it by hand.
# After synthesis, confirm all three clocks exist with:  report_clocks

#------------------------------------------------------------------------------
# 2. Clock-domain crossing: treat all three clocks as ASYNCHRONOUS.
#
#    core_clk is derived from rgmii_rx_clk through the MMCM, so the two are
#    technically related (methodology flags this as TIMING-47). The design
#    crosses between them ONLY through gray-code CDC FIFOs and synchronisers, so
#    the tool is told not to time those paths; the CDC hardware guarantees
#    safety, and section 5 still bounds the skew of the gray pointers.
#    The core clock is referenced by the BUFG output pin, so this does not
#    depend on the auto-generated clock's name.
#
#    NOTE: if the second -group returns empty (get_pins found nothing), run
#    report_clocks, read the generated core-clock name, and replace the second
#    -group with:  -group [get_clocks <core_clk_name>]
#------------------------------------------------------------------------------
set_clock_groups -name async_phy_core -asynchronous \
  -group [get_clocks -of_objects [get_ports rgmii_rx_clk]] \
  -group [get_clocks -of_objects [get_pins -hierarchical -filter {NAME =~ *u_bufg_core/O}]] \
  -group [get_clocks -of_objects [get_ports sys_clk_p]]

#------------------------------------------------------------------------------
# 3. ASYNC_REG on every synchroniser flop: keeps the stages of each
#    synchroniser in the same slice (best metastability MTBF) and stops the
#    tools optimising, replicating or retiming through them.
#
#    - RX/TX FIFO gray-pointer syncs: wq1/wq2_rgray (read ptr -> write domain),
#      rq1/rq2_wgray (write ptr -> read domain), inside each cdc_fifo.
#    - Control syncs: kill_meta/sync, trading_hold_meta/sync (commontrader_top).
#    - Reset syncs: core_rst_meta/sync, phy_rst_meta/sync (clk_rst_gen). The
#      output stages core_rst_q / phy_rst_q (active high) and core_up_q are
#      deliberately NOT marked: the first two drive the whole domain and must
#      stay replicable (max_fanout).
#    - board_clk syncs (clk_rst_gen): sys_rst_sync_1/2, rx_tog_meta/sync,
#      lock_meta/sync, core_up_meta/sync, core_used_meta/sync.
#
#    clk_rst_gen (and commontrader_top for trading_hold) also carries
#    (* ASYNC_REG = "TRUE" *) in the RTL; the lines here repeat it so this
#    list is complete in one place. None of these use -quiet: if a get_cells
#    matches nothing (a flop was renamed or pruned),
#    set_property raises a Critical Warning (Common 17-55) instead of silently
#    dropping the constraint. Check names with report_cdc / get_cells -hier.
#------------------------------------------------------------------------------
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *wq1_rgray_reg*}]
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *wq2_rgray_reg*}]
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *rq1_wgray_reg*}]
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *rq2_wgray_reg*}]
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *kill_meta_reg*}]
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *kill_sync_reg*}]
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *trading_hold_meta_reg*}]
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *trading_hold_sync_reg*}]
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *core_rst_meta_reg*}]
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *core_rst_sync_reg*}]
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *phy_rst_meta_reg*}]
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *phy_rst_sync_reg*}]
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *sys_rst_sync_1_reg*}]
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *sys_rst_sync_2_reg*}]
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *rx_tog_meta_reg*}]
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *rx_tog_sync_reg*}]
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *lock_meta_reg*}]
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *lock_sync_reg*}]
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *core_up_meta_reg*}]
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *core_up_sync_reg*}]
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *core_used_meta_reg*}]
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *core_used_sync_reg*}]

#------------------------------------------------------------------------------
# 4. Asynchronous control inputs. hw_kill_switch has no clock; sys_rst_n is an
#    async board reset. Both are synchronised internally, so there is no launch
#    edge to time against -- cut them so they do not create bogus I/O paths.
#    (Do NOT add the RGMII data inputs here -- those get real set_input_delay
#    in section 7.)
#------------------------------------------------------------------------------
set_false_path -from [get_ports hw_kill_switch_n]
set_false_path -from [get_ports sys_rst_n]

#------------------------------------------------------------------------------
# 5. Gray-pointer bus skew.
#
#    The async clock group in section 2 cuts the FIFO pointer crossings from
#    setup/hold analysis, but set_bus_skew is NOT overridden by clock groups.
#    A gray pointer is only safe if all of its bits reach the first
#    synchroniser stage within one capture period of each other; otherwise the
#    receiver can sample a mix of two non-adjacent codes. 4.0 ns is just under
#    the faster clock's period (core_clk, 4.444 ns), the bound xpm_cdc_gray
#    uses (min of the two periods). Check with report_bus_skew.
#------------------------------------------------------------------------------
# RX FIFO: write side rgmii_rx_clk, read side core_clk
set_bus_skew -from [get_cells -hierarchical -filter {NAME =~ *u_rx_fifo/u_fifo/wgray_reg*}] \
             -to   [get_cells -hierarchical -filter {NAME =~ *u_rx_fifo/u_fifo/rq1_wgray_reg*}] 4.000
set_bus_skew -from [get_cells -hierarchical -filter {NAME =~ *u_rx_fifo/u_fifo/rgray_reg*}] \
             -to   [get_cells -hierarchical -filter {NAME =~ *u_rx_fifo/u_fifo/wq1_rgray_reg*}] 4.000
# TX FIFO: write side core_clk, read side rgmii_rx_clk
set_bus_skew -from [get_cells -hierarchical -filter {NAME =~ *u_tx_fifo/u_fifo/wgray_reg*}] \
             -to   [get_cells -hierarchical -filter {NAME =~ *u_tx_fifo/u_fifo/rq1_wgray_reg*}] 4.000
set_bus_skew -from [get_cells -hierarchical -filter {NAME =~ *u_tx_fifo/u_fifo/rgray_reg*}] \
             -to   [get_cells -hierarchical -filter {NAME =~ *u_tx_fifo/u_fifo/wq1_rgray_reg*}] 4.000

# CDC-1 waiver for the FIFO data path. Each cdc_fifo stores its data in LUTRAM
# written on the write clock and read asynchronously on the read clock, so
# report_cdc sees a 1-bit path with no synchroniser into the read-side logic
# (CDC-1 Critical: 61 rows in the H2 run, rx_fifo -> parser and tx_fifo ->
# tx_mac). It is safe by construction: a word is only read after its write
# pointer has crossed through the gray synchroniser (two read-clock cycles),
# so the RAM output is stable when it is sampled. The waiver is limited to
# paths that START at the FIFO memory; any other CDC-1 still reports.
# Object lists: mem_reg is RAM32M/RAM64M (PRIMITIVE_LEVEL MACRO) wrapping
# RAMD32/RAMD64E (INTERNAL, not LEAF). create_waiver rejects the MACRO cells
# (Vivado_Tcl 4-926), so -from takes the CLK pins of the cells inside and -to
# the input pins of the primitives in the read-side module.
# Waivers are implementation-only; synthesis skips them (Project 1-236).
create_waiver -type CDC -id {CDC-1} -user CommonTrader \
  -from [get_pins -of_objects [get_cells -hierarchical -filter {NAME =~ *u_rx_fifo/u_fifo/mem_reg* && PRIMITIVE_LEVEL != MACRO}] -filter {REF_PIN_NAME == CLK}] \
  -to   [get_pins -of_objects [get_cells -hierarchical -filter {NAME =~ u_parser/* && IS_PRIMITIVE}] -filter {DIRECTION == IN}] \
  -description {RX CDC FIFO LUTRAM read; safe by gray-pointer handshake (cdc_fifo.sv)}
create_waiver -type CDC -id {CDC-1} -user CommonTrader \
  -from [get_pins -of_objects [get_cells -hierarchical -filter {NAME =~ *u_tx_fifo/u_fifo/mem_reg* && PRIMITIVE_LEVEL != MACRO}] -filter {REF_PIN_NAME == CLK}] \
  -to   [get_pins -of_objects [get_cells -hierarchical -filter {NAME =~ u_tx_mac/* && IS_PRIMITIVE}] -filter {DIRECTION == IN}] \
  -description {TX CDC FIFO LUTRAM read; safe by gray-pointer handshake (cdc_fifo.sv)}
# The bad-frame counter in commontrader_top reads the same RX FIFO word (the
# error bit) as the parser, under the same not-empty flag: 16 CDC-1 rows, one
# per counter bit's clock enable.
create_waiver -type CDC -id {CDC-1} -user CommonTrader \
  -from [get_pins -of_objects [get_cells -hierarchical -filter {NAME =~ *u_rx_fifo/u_fifo/mem_reg* && PRIMITIVE_LEVEL != MACRO}] -filter {REF_PIN_NAME == CLK}] \
  -to   [get_pins -of_objects [get_cells -hierarchical -filter {NAME =~ rx_bad_frame_count_reg* && IS_PRIMITIVE}] -filter {DIRECTION == IN}] \
  -description {RX CDC FIFO LUTRAM read into the bad-frame counter enable; safe by gray-pointer handshake (cdc_fifo.sv)}
# The same two FIFO reads also report as CDC-15 (clock enable controlled CDC
# structure), one row per captured bit: 193 into the parser, 32 into tx_mac at
# build H5. Same safety argument as the CDC-1 waivers above.
create_waiver -type CDC -id {CDC-15} -user CommonTrader \
  -from [get_pins -of_objects [get_cells -hierarchical -filter {NAME =~ *u_rx_fifo/u_fifo/mem_reg* && PRIMITIVE_LEVEL != MACRO}] -filter {REF_PIN_NAME == CLK}] \
  -to   [get_pins -of_objects [get_cells -hierarchical -filter {NAME =~ u_parser/* && IS_PRIMITIVE}] -filter {DIRECTION == IN}] \
  -description {RX CDC FIFO LUTRAM read into the parser, captured under the synchronised not-empty; safe by gray-pointer handshake (cdc_fifo.sv)}
create_waiver -type CDC -id {CDC-15} -user CommonTrader \
  -from [get_pins -of_objects [get_cells -hierarchical -filter {NAME =~ *u_tx_fifo/u_fifo/mem_reg* && PRIMITIVE_LEVEL != MACRO}] -filter {REF_PIN_NAME == CLK}] \
  -to   [get_pins -of_objects [get_cells -hierarchical -filter {NAME =~ u_tx_mac/* && IS_PRIMITIVE}] -filter {DIRECTION == IN}] \
  -description {TX CDC FIFO LUTRAM read into tx_mac, captured under the synchronised not-empty; safe by gray-pointer handshake (cdc_fifo.sv)}

# CDC-7 waiver for the reset output flops in clk_rst_gen (14 rows in the H2
# run: core_rst_q + its max_fanout replicas, and phy_rst_q). The board_clk
# reset request presets each flop asynchronously, alongside the meta/sync
# stages. When the preset releases, D is still 1 (sync has not risen yet),
# so q stays 1 whatever the recovery timing and only falls one cycle after
# the ASYNC_REG sync stage. ASYNC_REG on q itself would block replication.
# core_up_q is cleared the same way and has core_ready gated into its D. On
# release its D is 0 (sync has not risen yet), so it stays 0 in the same way.
create_waiver -type CDC -id {CDC-7} -user CommonTrader \
  -from [get_pins -hierarchical -filter {NAME =~ u_clk_rst/core_rst_req_n_reg*/C || NAME =~ u_clk_rst/phy_rst_req_n_reg*/C}] \
  -to   [get_pins -hierarchical -filter {NAME =~ u_clk_rst/core_rst_q_reg*/PRE || NAME =~ u_clk_rst/phy_rst_q_reg*/PRE || NAME =~ u_clk_rst/core_up_q_reg*/CLR}] \
  -description {Reset output flop: async assert; on release D still equals q, so q only changes after the ASYNC_REG sync stage (clk_rst_gen.sv)}

#------------------------------------------------------------------------------
# 6. Unclocked status outputs. The five LEDs and the PHY hardware reset are
#    driven by registers but have no timing relationship with anything outside
#    the FPGA (a human eye; a reset pin held for 10 ms). Cut them so they do not
#    show up as unconstrained outputs (check_timing no_output_delay, TIMING-18).
#------------------------------------------------------------------------------
set_false_path -to [get_ports {led_heartbeat_n led_kill_n led_drop_n led_overflow_n led_rx_bad eth_phy_rst_n}]

#------------------------------------------------------------------------------
# 7. RGMII I/O Timing (JL2121 PHY strapped for RGMII-ID: 2.0 ns delay both ways)
#
#    Source for every number below: JL2121(D) datasheet DS009 v1.09-Preliminary
#    (JLSemi, Nov 2021), section 4.7 AC Specifications. The same numbers are in
#    the RGMII v2.0 specification (Table 2) and the Realtek RTL8211F datasheet
#    (Rev 1.7, Table 60), the part the JL2121 copies. The strapping (RXDLY=1,
#    TXDLY=1) is from the AX7A200B manual, Table 3-2-1. Board trace skew between
#    the RGMII clock and data lines is assumed matched (not in any document).
#------------------------------------------------------------------------------
# --- RX (input): PHY delays RX clock by 2.0 ns (center-aligned at FPGA pins) ---
# Center-aligned DDR template (UG903), both edges. dv_bre / dv_are are how long
# the data is valid before / after each clock edge at the FPGA pins.
#
# With RXDLY=1 the PHY is the transmitter "with delay integrated" (datasheet
# 4.7.4): TsetupT >= 1.2 ns and TholdT >= 1.2 ns (typ 2.0) at its output pins.
# That gives -max 2.8 / -min 1.2 for the 4.0 ns unit interval. (The generic
# RGMII v2.0 receive window would be 1.0 / 1.0.)
#
# The previous values (2.5 / 2.5, i.e. -max 1.5 / -min 2.5) claimed a 5 ns valid
# window inside a 4 ns unit interval, which is physically impossible. They were
# "relaxed" to absorb the BUFIO-vs-IBUF skew.
#
# That skew depends on the corner. In the H1 routed run the BUFIO clock reached
# the IDDR 1.03 ns after the pad at the fast corner (data 0.46 ns) but 3.33 ns at
# the slow corner (data 1.32 ns): setup +1.74 ns, HOLD -1.00 ns. The fix is a
# fixed IDELAYE2 on all five RX inputs (rx_mac_core, RX_IDELAY_TAPS in
# commontrader_top), not wider numbers here. Check both sides with
#   report_timing -delay_type min_max -from [get_ports {rgmii_rxd[*] rgmii_rx_ctl}]
set per    8.000   ;# 125 MHz
set dv_bre 1.200   ;# data valid BEFORE clock edge (JL2121 TsetupT min)
set dv_are 1.200   ;# data valid AFTER  clock edge (JL2121 TholdT min)

set_input_delay -clock rgmii_rx_clk -max [expr $per/2 - $dv_bre] [get_ports {rgmii_rxd[*] rgmii_rx_ctl}]
set_input_delay -clock rgmii_rx_clk -min $dv_are                 [get_ports {rgmii_rxd[*] rgmii_rx_ctl}]
set_input_delay -clock rgmii_rx_clk -max [expr $per/2 - $dv_bre] -clock_fall -add_delay [get_ports {rgmii_rxd[*] rgmii_rx_ctl}]
set_input_delay -clock rgmii_rx_clk -min $dv_are                 -clock_fall -add_delay [get_ports {rgmii_rxd[*] rgmii_rx_ctl}]

# --- TX (output): FPGA forwards edge-aligned clock/data; PHY delays TX clock ---
create_generated_clock -name rgmii_tx_clk_out -divide_by 1 \
  -source [get_pins u_tx_mac/u_oddr_clk/C] [get_ports rgmii_tx_clk]

# The ODDRs launch clock and data on the same edges (edge-aligned at the FPGA
# pins) and the PHY's 2.0 ns internal TXC delay (TXDLY=1) centres the clock in
# the data eye inside the PHY. What the FPGA must then guarantee is the plain
# RGMII transmitter skew: datasheet 4.7.3 TskewT, data-to-clock output skew
# -500 .. +500 ps.
#
# With the default edge pairing Vivado checks setup rise -> fall (half period,
# 4.0 ns) and hold rise -> rise (same edge) against the forwarded clock, so:
#   -max = half period - TskewT max = 4.0 - 0.5 = 3.5  (data may lag  <= 0.5 ns)
#   -min = -(TskewT min)            = 0.5              (data may lead <= 0.5 ns)
# The previous -max 1.5 allowed up to 2.5 ns of lag. The last routed run (with
# -max 1.5) had WNS 2.181 ns, i.e. about 0.32 ns of lag, which passes the new
# -max 3.5 with ~0.18 ns to spare; WHS 0.221 ns is unchanged (same -min).
set tskew_t 0.500  ;# JL2121 TskewT (|min| = max = 500 ps)
set_output_delay -clock rgmii_tx_clk_out -max [expr $per/2 - $tskew_t] [get_ports {rgmii_txd[*] rgmii_tx_ctl}]
set_output_delay -clock rgmii_tx_clk_out -min $tskew_t                 [get_ports {rgmii_txd[*] rgmii_tx_ctl}]
set_output_delay -clock rgmii_tx_clk_out -max [expr $per/2 - $tskew_t] -clock_fall -add_delay [get_ports {rgmii_txd[*] rgmii_tx_ctl}]
set_output_delay -clock rgmii_tx_clk_out -min $tskew_t                 -clock_fall -add_delay [get_ports {rgmii_txd[*] rgmii_tx_ctl}]
