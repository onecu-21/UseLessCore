// The floating-point units alone, for the comparison with TestFloat.
module tb_fpu
  import rv_fp_pkg::*;
(
    input  logic        clk,
    input  logic        rst_n,
    input  logic [31:0] instr,
    input  logic [2:0]  rm,
    input  logic [63:0] a,
    input  logic [63:0] b,
    input  logic [63:0] c,
    output logic [63:0] result,
    output logic [4:0]  flags,
    input  logic        div_start,
    output logic        div_busy,
    output logic        div_done,
    output logic [63:0] div_result,
    output logic [4:0]  div_flags
);
  rv_fpu u_fpu (.clk, .instr, .rm, .a, .b, .c, .result, .flags);
  rv_fdiv u_fdiv (
      .clk, .rst_n, .start(div_start), .kill(1'b0), .is_sqrt(instr[30]), .d(instr[25]), .rm, .a, .b,
      .busy(div_busy), .done(div_done), .take(1'b1), .result(div_result), .flags(div_flags)
  );
endmodule
