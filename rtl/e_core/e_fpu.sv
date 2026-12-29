// Multiplier, divider and floating-point unit of the E-core.
//
// The core runs one instruction at a time here, so the integer multiplier and
// divider also works on the mantissas: 16 bits of a product or one digit of a
// quotient or root per cycle. Additions, conversions and comparisons take five
// cycles, single-precision products one more, and double-precision ones three
// more. Divisions and roots take 34 cycles in single and 62 in double precision.
module e_fpu
  import rv_fp_pkg::fflags_t;
(
    input  logic        clk,
    input  logic        rst_n,

    input  logic        mul_start,  // at most one start, and only while nothing runs
    input  logic        fp_start,
    input  logic        mul_div,    // the integer operation is a division
    input  logic        mul_w,
    input  logic [31:0] instr,
    input  logic [2:0]  rm,         // resolved rounding mode
    input  logic [63:0] a,
    input  logic [63:0] b,
    input  logic [63:0] c,

    output logic        mul_done,
    output logic [63:0] mul_result,
    output logic        fp_done,
    output logic [63:0] fp_result,
    output fflags_t     fp_flags
);
  logic [5:1] run;  // stages of the floating-point pipeline
  logic need_prod, more, hold, d, op_div, op_sqrt, skip, odd, quot_q;
  logic [52:0] man_a, man_b;
  logic [127:0] product;
  logic [57:0] quot;

  assign d    = instr[25];
  assign hold = run[1] && more;
  // FDIV and FSQRT: funct5 is 0?011 of OP-FP.
  assign op_div  = instr[4] && !instr[31] && instr[29:27] == 3'b011;
  assign op_sqrt = instr[30];
  always_ff @(posedge clk) if (fp_start) quot_q <= op_div;

  // The second factor is aligned to the left, so that the 24 bits of single
  // precision fit into the short form. That leaves both products 11 places up.
  e_muldiv u_mul (
      .clk, .rst_n, .div(fp_start ? op_div : mul_div), .fp(fp_start), .sqrt(fp_start && op_div && op_sqrt), .skip, .odd,
      .start(mul_start || (fp_start && need_prod)), .op(fp_start ? 2'b11 : instr[13:12]),
      .w(fp_start ? !d : mul_w), .a(fp_start ? {11'b0, man_a} : a),
      .b(!fp_start ? b : d ? {man_b, 11'b0} : {32'b0, man_b[52:21]}),
      .more, .product, .quot, .done(mul_done), .result(mul_result)
  );
  rv_fpu #(
      .SERIAL_MUL(1'b1)
  ) u_fpu (
      .clk, .hold, .prod_in(quot_q ? {48'b0, quot} : product[116:11]), .need_prod, .man_a, .man_b, .skip, .odd,
      .instr, .rm, .a, .b, .c, .result(fp_result), .flags(fp_flags)
  );

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) run <= '0;
    else run <= {run[4:2], run[1] && !hold, fp_start || hold};
  end
  assign fp_done = run[5];

  logic unused;
  assign unused = &{1'b0, product};

  assert property (@(posedge clk) disable iff (!rst_n) !(mul_start && fp_start));
  assert property (@(posedge clk) disable iff (!rst_n) fp_start |-> run[4:1] == '0);
endmodule
