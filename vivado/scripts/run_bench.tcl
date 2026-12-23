#==============================================================================
# run_bench -- launch a Vivado project-flow simulation the way you actually
# want it: run to $finish (not the 1000 ns default) and with plusargs applied.
#
#   Source once per Vivado session (project already open):
#     source {<repo>/vivado/scripts/run_bench.tcl}
#
#   Then:
#     run_bench sim_integration                          ;# run to $finish
#     run_bench sim_order_book_crv {SEED=42 NTXN=50000}  ;# with plusargs
#     run_bench sim_order_book_crv {SEED=7} 20us         ;# bounded 20 us run
#
# WHY THIS EXISTS -- two Vivado-2025.2 project-flow gotchas it works around:
#
#   * The generated run script ends in `run 1000ns` (the xsim.simulate.runtime
#     property, default 1000ns), so every bench is chopped off at 1 us. We set
#     that property to -all so it becomes `run -all` and runs to $finish. This
#     persists on the simset, so the GUI "Run Behavioral Simulation" button
#     honours it too after the first call.
#
#   * Plusargs go through the xsim.simulate.xsim.more_options property as
#     -testplusarg NAME=value. Note: the STANDALONE xsim.exe crashes on the '='
#     in that value, but launch_simulation runs xsim IN-PROCESS (a Tcl command,
#     not the exe), and that path handles -testplusarg NAME=value correctly --
#     verified seed=42 actually takes effect. (Do NOT try to route these through
#     a `-f` response file here: the in-process xsim command has no -f option
#     and errors "Unknown option '-f'".)
#
# On seeds: these benches read the seed via $value$plusargs("SEED=%d") and call
# srandom(), so they need the SEED *plusarg*. `-sv_seed` seeds SystemVerilog
# constraint randomization only and will NOT change these benches' seed -- pass
# SEED=<n> as a plusarg, not -sv_seed.
#
# On data files: commontrader_replay_tb reads verif/build/replay/replay_*.hex and
# commontrader_board_mirror_tb reads verif/board_mirror/* by a repo-relative
# path, but the project flow runs xsim from the deep run dir
# (<proj>.sim/<simset>/behav/xsim), so those defaults can't resolve. run_bench
# auto-supplies the file plusargs (BENCH_DATA_FILES below) pointing back up to
# the repo's verif/ dir (a spaceless relative path -- absolute paths would break
# on the space in the ".../UW Programming/..." project location). Generate the
# replay fixtures first with
#   python verif/tools/csv_to_itch.py --events 400 --out verif/build/replay/replay
#==============================================================================

# top module -> {PLUSARG repo-relative file ...} for the benches that read data files
set BENCH_DATA_FILES [dict create \
  commontrader_replay_tb       {FRAMES verif/build/replay/replay_frames.hex \
                                LENS   verif/build/replay/replay_lens.hex \
                                TOB    verif/build/replay/replay_tob.hex} \
  commontrader_board_mirror_tb {FRAMES verif/board_mirror/frames.hex \
                                LENS   verif/board_mirror/lens.hex \
                                GAPS   verif/board_mirror/gaps.hex \
                                GOLDEN verif/board_mirror/golden.txt}]

proc run_bench {simset {plusargs {}} {runtime -all}} {
  set fs [get_filesets -quiet $simset]
  if {[llength $fs] == 0} {
    error "No simulation set '$simset'. Run create_sim_sets.tcl first, or check the name.\n       Available: [join [lsort [get_filesets -quiet sim_*]] {, }]"
  }

  # Some benches read data files relative to cwd; from the run dir the repo is five
  # levels up (xsim/behav/<simset>/<proj>.sim/vivado -> repo). Point each file the
  # caller did not give back up to the repo.
  global BENCH_DATA_FILES
  set top [get_property top $fs]
  if {[dict exists $BENCH_DATA_FILES $top]} {
    set repo [file normalize "[get_property DIRECTORY [current_project]]/.."]
    dict for {name path} [dict get $BENCH_DATA_FILES $top] {
      set given 0
      foreach pa $plusargs { if {[regexp "^\\+?$name=" $pa]} { set given 1 } }
      if {$given} { continue }
      if {![file exists "$repo/$path"]} {
        puts "WARNING: $repo/$path not found"
        if {$top eq "commontrader_replay_tb"} {
          puts "         generate it with: python verif/tools/csv_to_itch.py --events 400 --out verif/build/replay/replay"
        }
      }
      lappend plusargs "$name=../../../../../$path"
    }
  }

  # 1) Run length. -all -> `run -all` (to $finish); or e.g. 20us for a bounded run.
  set_property -name {xsim.simulate.runtime} -value $runtime -objects $fs

  # 2) Plusargs -> -testplusarg NAME=value ... straight into more_options.
  set opts {}
  foreach pa $plusargs {
    lappend opts -testplusarg [string trimleft $pa +]   ;# accept SEED=42 or +SEED=42
  }
  # Always set it (empty when no plusargs) so a previous parameterized run's
  # plusargs can't silently leak into this one.
  set_property -name {xsim.simulate.xsim.more_options} -value $opts -objects $fs

  if {[llength $plusargs] > 0} {
    puts "plusargs:"
    foreach pa $plusargs { puts "    +[string trimleft $pa +]" }
  }
  puts "launching $simset  (runtime = $runtime)"
  current_fileset -simset $fs
  launch_simulation -simset $fs
}

#------------------------------------------------------------------------------
# run_all_bench ?plusargs? -- the project-flow equivalent of verif/run_tb.py:
# run every sim_<bench> set to $finish, then print a pass/fail table keyed off
# each bench's "<N> checks, <M> failures" line (parsed from its simulate.log).
#
#   run_all_bench                 ;# run the whole regression
#   run_all_bench {SEED=42}       ;# forward a plusarg to every bench (benches
#                                  # that don't read it just ignore it)
#
# NOTE: this drives the full Project Manager flow (compile+elaborate+simulate)
# for every bench sequentially in the GUI -- correct, but slow (board_mirror
# alone takes minutes) and it churns the simulation window. For a fast headless
# regression, python verif/run_tb.py --sim xsim is the better tool; it exercises
# the same xsim on the same sources.
#------------------------------------------------------------------------------
proc run_all_bench {{plusargs {}}} {
  # Unit-first / integration-last, matching verif/tools/benches.txt BENCH_ORDER.
  set order {clk_rst_gen cdc_fifo rx_mac tx_mac parser order_book order_book_crv \
             alpha_engine alpha_engine_crv risk_gateway risk_gateway_crv \
             portfolio_state tx_gen integration replay \
             integration_crv board_mirror}
  # Append any other sim_* sets that exist but aren't listed, so none are missed.
  foreach fs [lsort [get_filesets -quiet sim_*]] {
    set b [string range $fs 4 end]
    if {[lsearch -exact $order $b] < 0} { lappend order $b }
  }

  set projdir [get_property DIRECTORY [current_project]]
  set proj    [get_property NAME [current_project]]
  set rows {} ; set tot_checks 0 ; set tot_fails 0 ; set failed {}

  foreach b $order {
    set ss "sim_$b"
    if {[llength [get_filesets -quiet $ss]] == 0} { continue }
    puts "\n########## $ss ##########"
    if {[catch {run_bench $ss $plusargs} err]} {
      puts "  launch error: $err"
      lappend rows [list $b - - "BUILD/RUN ERROR"] ; lappend failed $b
      catch {close_sim -quiet} ; continue
    }
    set log [file join $projdir "$proj.sim" $ss behav xsim simulate.log]
    set c "?" ; set f "?"
    set sva_fails 0
    if {[file exists $log]} {
      set fh [open $log r] ; set txt [read $fh] ; close $fh
      foreach line [split $txt \n] {
        if {[regexp {([0-9]+) checks, ([0-9]+) failures} $line -> cc ff]} { set c $cc ; set f $ff }
        # Same rule as parse_log in verif/run_tb.py: an assertion line is a failure
        if {[string first {[SVA-FAIL]} $line] >= 0 || [string first {Assertion failed} $line] >= 0} {
          incr sva_fails
        }
      }
    }
    catch {close_sim -quiet}
    if {$c eq "?"} {
      lappend rows [list $b ? ? "NO SUMMARY"] ; lappend failed $b
    } else {
      incr f $sva_fails
      set status [expr {$f == 0 ? "PASS" : "FAIL"}]
      # A bench that checked nothing has not passed
      if {$f == 0 && $c == 0} { set f 1 ; set status "NO CHECKS" }
      incr tot_checks $c ; incr tot_fails $f
      lappend rows [list $b $c $f $status]
      if {$f != 0} { lappend failed $b }
    }
  }

  puts "\n==================================================================="
  puts [format "%-22s %10s %8s   %s" BENCH CHECKS FAILS STATUS]
  puts "-------------------------------------------------------------------"
  foreach r $rows { puts [format "%-22s %10s %8s   %s" {*}$r] }
  puts "-------------------------------------------------------------------"
  puts [format "%-22s %10s %8s" TOTAL $tot_checks $tot_fails]
  if {[llength $failed] == 0} {
    puts "\nREGRESSION PASSED  ($tot_checks checks across [llength $rows] benches, XSim project flow)"
  } else {
    puts "\nREGRESSION FAILED  -> [join $failed { }]"
  }
}
