// The floating-point units alone, for the comparison with TestFloat: either the
// pipelined one of the P-core with its divider, or the one of the E-core.
module tb_fpu
  import rv_fp_pkg::*;
#(
    parameter bit E_CORE = 1'b0
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [31:0] instr,
    input  logic [2:0]  rm,
    input  logic [63:0] a,
    input  logic [63:0] b,
    input  logic [63:0] c,
    output logic [63:0] result,
    output logic [4:0]  flags,
    output logic        serial,    // one operation at a time, from start to done, also divisions
    input  logic        start,
    output logic        done,
    input  logic        div_start,
    output logic        div_busy,
    output logic        div_done,
    output logic [63:0] div_result,
    output logic [4:0]  div_flags
);
  assign serial = E_CORE;
  logic unused;
  if (E_CORE) begin : g_e
    logic mul_done;
    logic [63:0] mul_result;
    e_fpu u_fpu (
        .clk, .rst_n, .mul_start(1'b0), .mul_div(1'b0), .fp_start(start), .mul_w(1'b0), .instr, .rm, .a, .b, .c,
        .mul_done, .mul_result, .fp_done(done), .fp_result(result), .fp_flags(flags)
    );
    assign {div_busy, div_done, div_result, div_flags} = '0;
    assign unused = &{1'b0, mul_done, mul_result, div_start};
  end else begin : g_p
    logic need_prod, skip, odd;
    logic [52:0] man_a, man_b;
    rv_fpu u_fpu (
        .clk, .hold(1'b0), .prod_in('0), .need_prod, .man_a, .man_b, .skip, .odd, .instr, .rm, .a, .b, .c,
        .result, .flags
    );
    assign done   = 1'b0;
    assign unused = &{1'b0, start, need_prod, skip, odd, man_a, man_b};
    rv_fdiv u_fdiv (
        .clk, .rst_n, .start(div_start), .kill(1'b0), .is_sqrt(instr[30]), .d(instr[25]), .rm, .a, .b,
        .busy(div_busy), .done(div_done), .take(1'b1), .result(div_result), .flags(div_flags)
    );
  end
endmodule
