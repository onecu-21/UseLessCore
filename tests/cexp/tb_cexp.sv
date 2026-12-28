// Prints the expansion of every 16-bit instruction: input, output, illegal.
module tb_cexp;
  logic [15:0] c;
  logic [31:0] instr;
  logic illegal;
  rv_cexp #(.EXT_D(1'b1)) u_dut (.c, .instr, .illegal);
  initial begin
    for (int i = 0; i < 65536; i++) begin
      c = 16'(i);
      #1;
      if (c[1:0] != 2'b11) $display("%h %h %b", c, instr, illegal);
    end
    $finish;
  end
endmodule
