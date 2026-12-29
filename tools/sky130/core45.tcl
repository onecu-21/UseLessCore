# Floorplan, placement and timing of a block without its RAMs.
set P /OpenROAD-flow-scripts/flow/platforms/nangate45
set top $::env(TOP)
proc note {s} { puts "=== [clock format [clock seconds] -format %H:%M:%S] $s"; flush stdout }
read_lef $P/lef/NangateOpenCellLibrary.tech.lef
read_lef $P/lef/NangateOpenCellLibrary.macro.mod.lef
read_liberty $P/lib/NangateOpenCellLibrary_typical.lib
read_verilog build/sky/${top}_ng.v
note link
link_design $top
create_clock -name clk -period 2.5 [get_ports clk]
set_false_path -from [all_inputs -no_clocks]
set_false_path -to [all_outputs]
report_design_area
note floorplan
initialize_floorplan -utilization 55 -aspect_ratio 1.0 -core_space 5 -site FreePDK45_38x28_10R_NP_162NW_34O
source $P/make_tracks.tcl
source $P/setRC.tcl
set_routing_layers -signal metal2-metal10 -clock metal5-metal10
note pins
place_pins -hor_layers metal5 -ver_layers metal6
note "global placement"
global_placement -density 0.65
write_def build/sky/${top}_gp.def
estimate_parasitics -placement
report_worst_slack -max
note "repair design"
if {[catch {repair_design} e]} { puts "repair_design: $e" }
report_design_area
note "detailed placement"
if {[catch {detailed_placement} e]} { puts "detailed_placement: $e" }
estimate_parasitics -placement
report_worst_slack -max
report_checks -path_delay max -format full_clock_expanded -digits 3
report_design_area
write_def build/sky/${top}_dp.def
report_cell_usage -verbose
note done
exit
