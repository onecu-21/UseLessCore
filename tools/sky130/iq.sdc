create_clock -name clk -period 6.0 [get_ports clk]
set inputs [all_inputs -no_clocks]
set_input_delay 1.0 -clock clk $inputs
set_output_delay 1.0 -clock clk [all_outputs]
