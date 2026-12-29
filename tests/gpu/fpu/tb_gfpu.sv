// The floating-point units of one GPU lane, for TestFloat.
module tb_gfpu
  import g_pkg::*;
(
    input  logic        clk,
    input  logic        rst_n,
    input  logic        start,
    input  logic        div_start,
    input  logic        div_sqrt,
    input  fop_t        op,
    input  logic [1:0]  f2x_op,
    input  logic [31:0] a,
    input  logic [31:0] b,
    input  logic [31:0] c,
    output logic        done,
    output logic [31:0] result,
    output logic [31:0] int_result
);
  logic v_valid, v_fp, v_warp;
  logic [2:0] v_rm;
  logic [4:0] v_rd;
  logic [1:0] v_mask, v_special, v_sign;
  logic [1:0][31:0] v_data, z_data;
  logic [1:0][9:0] v_exp;
  logic z_meta;
  fop_t raw_op;
  always_comb begin
    raw_op     = '0;
    raw_op.raw = 1'b1;
    raw_op.rm  = v_rm;
  end
  g_div #(.WARPS(2), .LANES(2)) u_div (
      .clk, .rst_n, .in_valid(div_start), .in_warp(1'b0), .in_mask(2'b01), .in_rd('0), .in_fp(1'b1), .in_op(op.rm),
      .in_sqrt(div_sqrt), .in_a({2{a}}), .in_b({2{b}}), .out_valid(v_valid), .out_ready(!start), .out_fp(v_fp),
      .out_rm(v_rm), .out_warp(v_warp), .out_mask(v_mask), .out_rd(v_rd), .out_data(v_data),
      .out_special(v_special), .out_sign(v_sign), .out_exp(v_exp)
  );
  g_fpu #(.LANES(2)) u_fpu (
      .clk, .rst_n, .in_valid(start || v_valid), .in_op(start ? op : raw_op), .in_meta(1'b0),
      .in_a(start ? {2{a}} : v_data), .in_b({2{b}}), .in_c({2{c}}), .in_special(v_special), .in_sign(v_sign),
      .in_exp(v_exp), .out_valid(done), .out_meta(z_meta), .out_data(z_data)
  );
  assign result = z_data[0];
  g_f2x u_f2x (.op(f2x_e'(f2x_op)), .f3(op.f3), .is_unsigned(op.is_unsigned), .a, .b, .result(int_result));
  logic unused;
  assign unused = &{1'b0, v_fp, v_warp, v_rd, v_mask, z_meta, z_data[1]};
endmodule
