# Floorplan, placement and timing of the whole P-core without RAMs.
set P /OpenROAD-flow-scripts/flow/platforms/sky130hd
proc note {s} { puts "=== [clock format [clock seconds] -format %H:%M:%S] $s"; flush stdout }
read_lef $P/lef/sky130_fd_sc_hd.tlef
read_lef $P/lef/sky130_fd_sc_hd_merged.lef
read_liberty $P/lib/sky130_fd_sc_hd__tt_025C_1v80.lib
read_verilog build/sky/p_core_sky.v
note link
link_design p_core
set_dont_use {*probe* *lpflow*}
create_clock -name clk -period 10 [get_ports clk]
set_false_path -from [all_inputs -no_clocks]
set_false_path -to [all_outputs]
report_design_area
note floorplan
initialize_floorplan -utilization 50 -aspect_ratio 1.0 -core_space 10 -site unithd
source $P/make_tracks.tcl
source $P/setRC.tcl
set_routing_layers -signal met1-met5 -clock met3-met5
note pins
place_pins -hor_layers met3 -ver_layers met2
note "global placement"
global_placement -density 0.60 -pad_left 0 -pad_right 0
write_def build/sky/p_core_gp.def
report_design_area
estimate_parasitics -placement
note "timing after placement"
report_worst_slack -max
note "repair design"
if {[catch {repair_design} e]} { puts "repair_design: $e" }
report_design_area
estimate_parasitics -placement
report_worst_slack -max
report_checks -path_delay max -format full_clock_expanded -digits 3
write_def build/sky/p_core_rd.def
note "repair timing"
if {[catch {repair_timing -setup -repair_tns 0} e]} { puts "repair_timing: $e" }
estimate_parasitics -placement
report_worst_slack -max
report_checks -path_delay max -format full_clock_expanded -digits 3
report_design_area
note "detailed placement"
if {[catch {detailed_placement} e]} { puts "detailed_placement: $e" }
report_design_area
write_def build/sky/p_core_dp.def
report_cell_usage -verbose
note done
exit
