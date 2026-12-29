create_clock -name clk -period 1.0 [get_ports clk]
set inputs [all_inputs -no_clocks]
set_input_delay 0.1 -clock clk $inputs
set_output_delay 0.1 -clock clk [all_outputs]
