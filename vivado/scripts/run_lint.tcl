#==============================================================================
# run_lint.tcl -- Vivado's RTL linter on the synthesis sources.
#
# Run it through run_lint.py, which finds Vivado and prints the summary, in
# any terminal:
#   python vivado/scripts/run_lint.py
# Or directly, from the repo root:
#   vivado -mode batch -nojournal -tempDir vivado/build/tmp -log vivado/build/lint.log -source vivado/scripts/run_lint.tcl
#
# With the project open, the same check from the Tcl console:
#   synth_design -top commontrader_top -part xc7a200tfbg484-2 -lint
#
# The report is at the end of the log ("RTL Linter Report"). The messages we
# know about, and why each is accepted, are in vivado/README.md, "Lint". A
# message not in that table is new: fix it or add it with a reason.
#==============================================================================

set PART_NUM "xc7a200tfbg484-2"
set REPO [file normalize [file join [file dirname [info script]] .. ..]]

# Work from the repo root with relative paths: the repo path has a space
# ("UW Programming") and read_verilog splits a path with a space into two files.
cd $REPO

# Same file list as the build: verif/filelists/synth.f, paths relative to the repo.
set files {}
set fh [open verif/filelists/synth.f r]
foreach line [split [read $fh] "\n"] {
    set f [string trim $line]
    if {$f eq "" || [string index $f 0] eq "#"} { continue }
    lappend files $f
}
close $fh
read_verilog -sv $files

# SYNTHESIS selects the real Xilinx primitives, as in the build. No
# -include_dirs: no RTL file uses `include.
synth_design -top commontrader_top -part $PART_NUM -lint -verilog_define SYNTHESIS
