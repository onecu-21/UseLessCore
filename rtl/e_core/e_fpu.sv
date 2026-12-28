// Multiplier and floating-point unit of the E-core.
//
// The core runs one instruction at a time here, so the integer multiplier also
// multiplies the mantissas, 16 bits per cycle. Additions, conversions and
// comparisons take five cycles, single-precision products one more, and
// double-precision ones three more.
module e_fpu
  import rv_fp_pkg::fflags_t;
(
    input  logic        clk,
    input  logic        rst_n,

    input  logic        mul_start,  // at most one start, and only while nothing runs
    input  logic        fp_start,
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
  logic need_prod, more, hold, d;
  logic [52:0] man_a, man_b;
  logic [127:0] product;

  assign d    = instr[25];
  assign hold = run[1] && more;

  // The second factor is aligned to the left, so that the 24 bits of single
  // precision fit into the short form. That leaves both products 11 places up.
  e_mul u_mul (
      .clk, .rst_n,
      .start(mul_start || (fp_start && need_prod)), .op(fp_start ? 2'b11 : instr[13:12]),
      .w(fp_start ? !d : mul_w), .a(fp_start ? {11'b0, man_a} : a),
      .b(!fp_start ? b : d ? {man_b, 11'b0} : {32'b0, man_b[52:21]}),
      .more, .product, .done(mul_done), .result(mul_result)
  );
  rv_fpu #(
      .SERIAL_MUL(1'b1)
  ) u_fpu (
      .clk, .hold, .prod_in(product[116:11]), .need_prod, .man_a, .man_b,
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
