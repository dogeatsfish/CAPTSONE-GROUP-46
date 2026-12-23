#==============================================================================
# make_reports.tcl -- post-implementation reports into vivado/build/impl_reports/.
#
# The folder always holds the latest build only: the old *.rpt files and
# build_info.txt are deleted first. Nothing is synthesised, placed or routed.
#
# GUI, with the implemented design open (Tcl console):
#   source {<repo>/vivado/scripts/make_reports.tcl}
# Terminal, from the repo root (it opens the newest *_routed.dcp or
# *_postroute_physopt.dcp of impl_1):
#   python vivado/scripts/check_warnings.py --make
# Or directly:
#   vivado -mode batch -nojournal -tempDir vivado/build/tmp -log vivado/build/make_reports.log -source vivado/scripts/make_reports.tcl
#   (add -tclargs <outdir> to write somewhere else)
#
# Then check the result:  python vivado/scripts/check_warnings.py
#==============================================================================

# The repo path has a space ("UW Programming"). Tcl words keep it in one piece,
# but batch mode works from the repo root with relative paths to be safe.
set script [info script]
if {$script ne ""} {
    set vivado_dir [file normalize [file join [file dirname $script] ..]]
} else {
    # No script path: take the project folder (CAPSTONE.xpr lives in vivado/)
    set vivado_dir [file normalize [get_property DIRECTORY [current_project]]]
}
set repo [file dirname $vivado_dir]

set outdir [file join $vivado_dir build impl_reports]
if {[info exists argv] && [llength $argv] > 0 && [string index [lindex $argv 0] 0] ne "-"} {
    set outdir [file normalize [lindex $argv 0]]
}

# Is a design open? In the GUI yes, in batch mode no.
set have_design 0
if {![catch {current_design} cd] && $cd ne ""} { set have_design 1 }

# The checkpoint in the bitstream: post-route phys_opt writes its own file after the routed
# one. Picked by time, so a file left over from an older build is never taken. "" if none.
proc newest_checkpoint {runs} {
    set best ""
    foreach c [glob -nocomplain -directory $runs *_routed.dcp *_postroute_physopt.dcp] {
        if {$best eq "" || [file mtime $c] > [file mtime $best]} { set best $c }
    }
    return $best
}

set ckp ""
if {$have_design} {
    # Another design, such as the synthesized one, would get the stamp of the routed checkpoint
    if {$cd ne "impl_1"} {
        puts "ERROR: make_reports: the open design is $cd, not impl_1. Open the implemented design (Open Implemented Design) and run this again."
        return -code error
    }
    puts "make_reports: using the open design $cd"
} else {
    cd $repo
    set runs [file join $vivado_dir CAPSTONE.runs impl_1]
    set ckp [newest_checkpoint $runs]
    if {$ckp eq ""} {
        puts "ERROR: make_reports: no *_routed.dcp or *_postroute_physopt.dcp in $runs. Run implementation first."
        exit 1
    }
    # Relative to the repo root when it lies below it
    if {[string first "$repo/" $ckp] == 0} { set ckp [string range $ckp [expr {[string length $repo] + 1}] end] }
    puts "make_reports: opening $ckp"
    open_checkpoint $ckp
    # Relative output path too, for the same reason
    if {[string first "$repo/" $outdir] == 0} { set outdir [string range $outdir [expr {[string length $repo] + 1}] end] }
}

# Latest build only: clear the old reports and the stamp, keep everything else
file mkdir $outdir
foreach f [concat [glob -nocomplain -directory $outdir *.rpt] [glob -nocomplain -directory $outdir build_info.txt]] {
    file delete -force $f
}

proc rpt {name args} {
    global outdir
    puts "make_reports: $name"
    uplevel #0 [concat $args [list -file [file join $outdir $name]]]
}

rpt timing_summary.rpt  report_timing_summary -max_paths 10
rpt cdc.rpt             report_cdc
rpt cdc_details.rpt     report_cdc -details
rpt methodology.rpt     report_methodology
rpt drc.rpt             report_drc
rpt clocks.rpt          report_clocks
rpt bus_skew.rpt        report_bus_skew
rpt utilization.rpt     report_utilization
rpt utilization_hier.rpt report_utilization -hierarchical
rpt worst_setup.rpt     report_timing -max_paths 20 -delay_type max
rpt worst_hold.rpt      report_timing -max_paths 20 -delay_type min
rpt rx_input.rpt        report_timing -from [get_ports {rgmii_rxd[*] rgmii_rx_ctl}] -delay_type min_max
rpt tx_output.rpt       report_timing -to [get_ports {rgmii_txd[*] rgmii_tx_ctl}] -delay_type min_max

# Stamp: which build these reports describe
set fmt "%Y-%m-%d %H:%M:%S"
if {$ckp eq ""} {
    # GUI: look for the newest checkpoint of the run folder of this project
    set ckp [newest_checkpoint [file join $vivado_dir CAPSTONE.runs impl_1]]
    set source "open design $cd"
} else {
    set source "checkpoint opened in batch mode"
}
set fh [open [file join $outdir build_info.txt] w]
puts $fh "source: $source"
if {$ckp ne ""} {
    puts $fh "checkpoint: $ckp"
    puts $fh "checkpoint_time: [clock format [file mtime $ckp] -format $fmt]"
} else {
    puts $fh "checkpoint: unknown"
}
puts $fh "report_time: [clock format [clock seconds] -format $fmt]"
close $fh

puts "make_reports: done, reports in $outdir"
