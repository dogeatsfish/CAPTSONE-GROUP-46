#==============================================================================
# Create one Vivado simulation fileset per bench, matching verif/tools/benches.txt.
#
#   Vivado's Project Manager runs ONE "top module" per simulation set --
#   that's why sim_1 (with every testbench dumped into it) only ever
#   elaborates whichever one its top happens to point at. This script gives
#   every bench its own set (sim_<bench>), each with just its own verif/tb/ files
#   and its own top, so you switch between them with the dropdown at the
#   top of the Sources panel instead of hand-editing "Set as Top" each time.
#
#   Run from Vivado's Tcl Console (Window > Tcl Console) with the CAPSTONE
#   project already open:
#
#     source {<repo>/vivado/scripts/create_sim_sets.tcl}
#
#   Reads verif/tools/benches.txt and verif/filelists/*.f directly instead of hardcoding
#   the bench -> top -> tb-file mapping a second time, so it can't drift from
#   what the Python runner (verif/run_tb.py) already uses.
#
#   Only manages filesets named sim_<bench>: each one is deleted and recreated
#   from its file list, so re-run this whenever a testbench file is added.
#   Does not touch sim_1, the design sources or the constraints.
#
#   Design sources (rtl/) are NOT duplicated per set -- every simset pairs
#   with sources_1 by default (set explicitly below), which already has the
#   full rtl/ hierarchy, so Vivado pulls in whatever the chosen top needs.
#==============================================================================

set repo_root [file normalize "[get_property DIRECTORY [current_project]]/.."]

proc read_lines {path} {
  set fh [open $path r]
  set out {}
  while {[gets $fh line] >= 0} {
    set line [string trim $line]
    if {$line ne "" && [string index $line 0] ne "#"} {
      lappend out $line
    }
  }
  close $fh
  return $out
}

# Pull [bench]="top_module" pairs straight out of the BENCH_TOP array in
# benches.txt -- the same associative array verif/run_tb.py also reads.
set benches_sh [open [file join $repo_root verif tools benches.txt] r]
set benches_text [read $benches_sh]
close $benches_sh
# Drop the comment lines, their example [name]="top" is not a bench
regsub -all -line {^\s*#.*$} $benches_text {} benches_text

# A fileset cannot be deleted while it is the active simset, so make sure the
# default sim_1 is active before the loop -- that guarantees none of the
# sim_<bench> sets we recreate below are the active one.
if {[llength [get_filesets -quiet sim_1]] > 0} {
  catch {current_fileset -simset [get_filesets sim_1]}
}

set created 0

foreach {whole bench top} [regexp -all -inline {\[(\w+)\]="([^"]+)"} $benches_text] {
  set setname "sim_$bench"

  # Every verif/tb/ line of the filelist goes into the set, in filelist order: the
  # shared verif/tb/common/ package and monitor, the SVA bind files in verif/tb/sva/, and
  # the testbench itself, which is always the last line. The RTL comes from
  # sources_1 (see the header).
  set flist [file join $repo_root verif filelists ${bench}.f]
  if {![file exists $flist]} {
    puts "WARNING: no filelist for bench '$bench' at $flist -- skipping"
    continue
  }
  set srcs [read_lines $flist]
  set tbfiles {}
  foreach src $srcs {
    if {[string match "verif/tb/*" $src]} {
      lappend tbfiles [file join $repo_root $src]
    }
  }
  set tbfile [lindex $tbfiles end]

  # Recreate from scratch each run so a half-built set from an interrupted run
  # can't linger -- these sim_<bench> sets are entirely script-managed, so a
  # delete+recreate yields the identical result and is safely idempotent.
  if {[llength [get_filesets -quiet $setname]] > 0} {
    delete_fileset $setname
  }

  create_fileset -simset $setname
  set_property SOURCE_SET sources_1 [get_filesets $setname]
  # $tbfiles is a proper Tcl list, so a path containing spaces
  # (".../UW Programming/...") stays a SINGLE element -- add_files list-splits
  # a bare string on whitespace.
  add_files -fileset $setname -norecurse $tbfiles
  set_property top $top [get_filesets $setname]
  set_property top_lib xil_defaultlib [get_filesets $setname]

  puts "created $setname -> top $top ($tbfile, [llength $tbfiles] tb files)"
  incr created
}

puts ""
puts "Done: $created simulation sets created/refreshed."
puts ""
puts "Switch benches via the dropdown at the top of the Sources panel, or from"
puts "the Tcl console:"
puts "  current_fileset -simset sim_order_book_crv"
puts "  launch_simulation"
