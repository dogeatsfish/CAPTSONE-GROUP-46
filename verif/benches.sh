#==============================================================================
# Bench manifest -- read by verif/run_tb.py and create_sim_sets.tcl, not executed.
#
# ONE definition of what benches exist, what their top module is called, and
# which filelist builds them. verif/run_tb.py and vivado/scripts/create_sim_sets.tcl
# READ this file with regular expressions (bash does not source it any more), so
# keep the formats: one [name]="top" line per bench inside BENCH_TOP=( ... ), and
# plain names separated by white space in the other arrays.
#
# Adding a bench: drop a filelist in verif/filelists/<name>.f, add one line here,
# and the runners pick it up. Nothing else to touch.
#
#   BENCH_TOP[<name>]  = top-level module name
#   BENCH_ORDER        = execution order for the regression (units, then chip)
#   BENCH_SLOW         = benches that take minutes, not seconds; run_tb.py
#                        --quick skips them (and says so in its summary)
#   BENCH_CRV          = constrained-random benches (read +SEED); run_tb.py
#                        --seeds sweeps these by default
#==============================================================================

declare -A BENCH_TOP=(
  [clk_rst_gen]="clk_rst_gen_tb"
  [cdc_fifo]="axis_cdc_fifo_tb"
  [rx_mac]="tb_rx_mac_core"
  [tx_mac]="tx_mac_core_tb"
  [parser]="cut_through_parser_tb"
  [order_book]="order_book_array_tb"
  [order_book_crv]="order_book_crv_tb"
  [alpha_engine]="alpha_engine_core_tb"
  [risk_gateway]="tb_pre_trade_risk_gateway"
  [portfolio_state]="portfolio_state_tb"
  [tx_gen]="outbound_tx_generator_tb"
  [integration]="commontrader_top_tb"
  [replay]="commontrader_replay_tb"
  [integration_crv]="commontrader_crv_tb"
  [board_mirror]="commontrader_board_mirror_tb"
)

# Unit benches first, integration last: if a block is broken, its own bench
# should be what tells you, not the full-chip run.
BENCH_ORDER=(
  clk_rst_gen
  cdc_fifo
  rx_mac
  tx_mac
  parser
  order_book
  order_book_crv
  alpha_engine
  risk_gateway
  portfolio_state
  tx_gen
  integration
  replay
  integration_crv
  board_mirror
)

# Slow benches (board_mirror: 6-12 minutes, the rest 20-35 s each).
BENCH_SLOW=(
  board_mirror
)

# Constrained-random benches: the seed sweep (run_tb.py --seeds) runs these.
BENCH_CRV=( order_book_crv integration_crv )
