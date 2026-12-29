// The arithmetic units of an engine without the engine, for TestFloat. The
// instruction goes through the decoder; signs and immediate operands do not count.
module tb_gfpu
  import g_pkg::*;
(
    input  logic        clk,
    input  logic        rst_n,
    input  logic        start,
    input  logic [63:0] instr,
    input  logic [31:0] a,
    input  logic [31:0] b,
    input  logic [31:0] c,
    output logic        illegal,
    output logic        done,
    output logic [31:0] result
);
  dec_t dec;
  g_decode u_decode (.instr, .dec);
  assign illegal = dec.illegal;

  logic v_valid, v_fp, v_warp, flag, z_meta;
  logic [5:0] v_rd;
  logic [1:0] v_mask, v_special, v_sign;
  logic [1:0][31:0] v_data, z_data;
  logic [1:0][9:0] v_exp;
  logic [31:0] value, sum;
  fop_t raw_op;
  always_comb begin
    raw_op     = '0;
    raw_op.raw = 1'b1;
  end
  g_lane u_lane (.alu(dec.alu), .sub(dec.sub), .is_unsigned(dec.cmp_u), .is_float(dec.cmp_f), .a, .b, .sum, .flag, .result(value));
  g_div #(.WARPS(2), .LANES(2)) u_div (
      .clk, .rst_n, .in_valid(start && dec.div), .in_warp(1'b0), .in_mask(2'b01), .in_rd('0), .in_fp(dec.fdiv),
      .in_op(dec.sub[1:0]), .in_sqrt(dec.sqrt), .in_a({2{a}}), .in_b({2{b}}), .out_valid(v_valid),
      .out_ready(1'b1), .out_fp(v_fp), .out_warp(v_warp), .out_mask(v_mask), .out_rd(v_rd), .out_data(v_data),
      .out_special(v_special), .out_sign(v_sign), .out_exp(v_exp)
  );
  g_pipe #(.LANES(2)) u_pipe (
      .clk, .rst_n, .in_valid((start && dec.pipe) || v_valid), .in_op(v_valid ? raw_op : dec.fop), .in_meta(1'b0),
      .in_value({2{value}}), .in_a(v_valid ? v_data : {2{a}}), .in_b({2{b}}), .in_c({2{c}}),
      .in_special(v_fp ? v_special : '1), .in_sign(v_sign), .in_exp(v_exp), .out_valid(done), .out_meta(z_meta), .out_data(z_data)
  );
  assign result = z_data[0];
  logic unused;
  assign unused = &{1'b0, dec, v_warp, v_mask, v_rd, z_meta, z_data[1], sum, flag};
endmodule
