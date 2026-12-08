#==============================================================================
# bitstream_drc_waivers.xdc  --  DRC severity waivers for write_bitstream
#
# These downgrade *bitstream-blocking* DRCs to warnings for signals that are
# intentionally not routed to board pins. Keep this file SEPARATE from the pin
# constraints so the waiver is obvious and easy to remove. See docs/reports/DRC_fix.md.
#
# Add to the implementation run's constraint set (constrs_1), or attach as a
# write_bitstream pre-hook (Vivado GUI: impl run > write_bitstream > tcl.pre).
#==============================================================================
# NO WAIVERS ARE ACTIVE.
#
# The UCIO-1 waiver that used to be here covered the order_drop_count[15:0]
# top-level port, which had no LOC. That port no longer exists (order_drop_count
# is an internal signal), and every remaining top-level port has a LOC in
# commontrader_pins.xdc. The waiver was global, so keeping it would only hide a
# genuinely unplaced port in future. This file can be deleted together with its
# constrs_1 entry in the Vivado project.
