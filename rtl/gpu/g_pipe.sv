// Arithmetic pipeline of a vector engine: everything that writes a register,
// except loads. One operation per cycle for all lanes, always ready.
//
//   0  unpack; select                       3  add
//   1  multiply                             4  normalize
//   2  align the addend; integer product    5  round
//
// Results that were ready in stage 0 only pass through, so all results come in
// order and need one write port. The register is written in the cycle after
// stage 5, six cycles after the operands came. A warp reads registers again seven
// cycles after it did so, at the earliest, so nobody ever waits for this unit.
//
// Floating point is single precision with subnormal numbers, rounded to nearest
// even. A NaN result is always 7fc00000. Quotients and roots come from g_div
// (`in_op.raw`) and are only rounded here.
//
// The sum has 80 bits. Its top bit is for the carry, the addend starts at the next
// one, the product takes bits 50 to 3, and bit 0 stands for all that was shifted out.
// A product of a subnormal number may have no more than 24 bits: 2 and 1 are for
// rounding it.
module g_pipe
  import g_pkg::*;
#(
    parameter int unsigned LANES = 8,
    parameter int unsigned META_W = 1
) (
    input  logic                   clk,
    input  logic                   rst_n,
    input  logic                   in_valid,
    input  fop_t                   in_op,
    input  logic [META_W-1:0]      in_meta,
    input  logic [LANES-1:0][31:0] in_value,  // with in_op.pass
    input  logic [LANES-1:0][31:0] in_a,
    input  logic [LANES-1:0][31:0] in_b,
    input  logic [LANES-1:0][31:0] in_c,
    // With in_op.raw: a special value in in_a, or a sign, an exponent and 28 bits
    // of a quotient, the first of which is the one before the point, and a sticky bit
    input  logic [LANES-1:0]       in_special,
    input  logic [LANES-1:0]       in_sign,
    input  logic [LANES-1:0][9:0]  in_exp,
    output logic                   out_valid,
    output logic [META_W-1:0]      out_meta,
    output logic [LANES-1:0][31:0] out_data
);
  localparam int unsigned STAGES = 6;
  logic [STAGES:1] valid;
  logic [STAGES:1][META_W-1:0] meta;
  fop_t op1, op2;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) valid <= '0;
    else valid <= {valid[STAGES-1:1], in_valid};
  end
  always_ff @(posedge clk) begin
    meta    <= {meta[STAGES-1:1], in_meta};
    op1     <= in_op;
    op2     <= op1;
  end
  assign out_valid = valid[STAGES];
  assign out_meta  = meta[STAGES];

  for (genvar l = 0; l < LANES; l++) begin : g_lane
    // ---------------------------------------------------------------- 0: unpack
    logic [31:0] a, b, c;
    logic sp, sc, nan_a, nan_b, nan_c, inf_a, inf_b, inf_c, zero_a, zero_b, less, neg, special;
    logic [31:0] value;
    always_comb begin
      a = in_a[l];
      b = in_op.add ? 32'h3f80_0000 : in_b[l];
      c = in_op.add ? in_b[l] : in_c[l];
      sp = a[31] ^ b[31];
      if (in_op.mul) c = {sp, 31'b0};
      sc     = c[31];
      nan_a  = a[30:23] == '1 && a[22:0] != '0;
      nan_b  = b[30:23] == '1 && b[22:0] != '0;
      nan_c  = c[30:23] == '1 && c[22:0] != '0;
      inf_a  = a[30:0] == 31'h7f80_0000;
      inf_b  = b[30:0] == 31'h7f80_0000;
      inf_c  = c[30:0] == 31'h7f80_0000;
      zero_a = a[30:0] == '0;
      zero_b = b[30:0] == '0;
      // For the minimum -0 is less than 0.
      less   = a[31] != b[31] ? a[31] : (a[30:0] < b[30:0]) ^ a[31];
      neg    = !in_op.is_unsigned && a[31];

      special = 1'b1;
      value   = 32'h7fc0_0000;
      if (in_op.pass) value = in_value[l];
      else if (in_op.fmin || in_op.fmax) begin
        if (nan_a && !nan_b) value = b;
        else if (nan_b && !nan_a) value = a;
        else if (!nan_a) value = less ^ in_op.fmax ? a : b;
      end else if (in_op.raw) begin
        special = in_special[l];
        value   = a;
      end else if (in_op.cvt) special = 1'b0;
      else if (nan_a || nan_b || nan_c || (inf_a && zero_b) || (inf_b && zero_a)
               || ((inf_a || inf_b) && inf_c && sp != sc)) begin
      end else if (inf_a || inf_b) value = {sp, 31'h7f80_0000};
      else if (inf_c) value = {sc, 31'h7f80_0000};
      else special = 1'b0;
    end

    logic unused_lane;
    assign unused_lane = &{1'b0, full[65:64]};
    logic special1, special2, special3, special4, special5;
    logic [31:0] value1, value2, value3, value4, value5;
    logic sp1, sc1, sp2, sc2, sp3, sc3, sign4, sign5;
    logic signed [32:0] ma1, mb1;
    logic [23:0] mc1, mc2;
    logic signed [10:0] ep1, ec1, ec2, sh2, etop3, etop4;
    logic [31:0] int1, c1, c2;
    always_ff @(posedge clk) begin
      special1 <= special;
      value1   <= value;
      sp1      <= in_op.raw ? in_sign[l] : in_op.cvt ? neg : sp;
      sc1      <= in_op.raw ? in_sign[l] : in_op.cvt ? neg : sc;
      if (in_op.imul || in_op.imulh) begin
        ma1 <= $signed({neg, a});
        mb1 <= $signed({!in_op.is_unsigned && b[31], b});
      end else begin
        ma1 <= $signed({9'b0, a[30:23] != '0, a[22:0]});
        mb1 <= $signed({9'b0, b[30:23] != '0, b[22:0]});
      end
      c1       <= in_c[l];
      mc1      <= {c[30:23] != '0, c[22:0]};
      // The exponents of the bit before the point, with the bias
      // A product of zero must not push the addend away.
      ep1      <= zero_a || zero_b ? -11'sd127 : 11'(a[30:23]) + 11'(a[30:23] == '0) + 11'(b[30:23]) + 11'(b[30:23] == '0) - 11'd127;
      ec1      <= in_op.raw ? 11'($signed(in_exp[l])) : in_op.cvt ? 11'd157 : 11'(c[30:23]) + 11'(c[30:23] == '0);
      int1     <= neg && !in_op.raw ? -a : a;
    end

    // -------------------------------------------------------------- 1: multiply
    // An integer or a quotient takes the place of the product. It starts at the top
    // of the sum, not at the bottom.
    logic signed [65:0] full;
    logic [47:0] prod2;
    logic [63:0] iprod2;
    logic direct2;
    assign full = ma1 * mb1;
    always_ff @(posedge clk) begin
      special2 <= special1;
      value2   <= value1;
      sp2      <= sp1;
      sc2      <= sc1;
      direct2  <= op1.raw || op1.cvt;
      c2       <= op1.imad ? c1 : '0;
      iprod2   <= full[63:0];
      mc2      <= mc1;
      ec2      <= ec1;
      sh2      <= ep1 + 11'sd29 - ec1;
      prod2    <= op1.cvt ? {int1, 16'b0} : !op1.raw ? full[47:0] : {1'b0, int1[28:0], 18'b0};
    end

    // ----------------------------------------------------------------- 2: align
    logic [77:0] aligned;
    logic lost;
    logic [6:0] shift;
    logic [79:0] pv3, cv3;
    // An addend far above the product keeps its place; the product then only counts
    // as a small amount below it.
    assign shift           = sh2 < 0 ? 7'd0 : sh2 > 11'sd78 ? 7'd78 : sh2[6:0];
    assign {aligned, lost} = shift_right({mc2, 54'b0}, shift);
    always_ff @(posedge clk) begin
      special3 <= special2 || op2.imul || op2.imulh;
      value3   <= op2.imul ? iprod2[31:0] + c2 : op2.imulh ? iprod2[63:32] : value2;
      sp3      <= sp2;
      sc3      <= sc2;
      etop3    <= direct2 || sh2 < 0 ? ec2 : ec2 + sh2;
      pv3      <= direct2 ? {prod2, 32'b0} : {29'b0, prod2, 3'b0};
      cv3      <= direct2 ? '0 : {1'b0, aligned, lost};
    end

    // ------------------------------------------------------------------- 3: add
    logic [80:0] diff;
    logic [79:0] sum4;
    assign diff = {1'b0, pv3} - {1'b0, cv3};
    always_ff @(posedge clk) begin
      special4 <= special3;
      value4   <= value3;
      etop4    <= etop3;
      if (sp3 == sc3) begin
        sum4  <= pv3 + cv3;
        sign4 <= sp3;
      end else begin
        sum4  <= diff[80] ? cv3 - pv3 : diff[79:0];
        sign4 <= diff[80] ? sc3 : diff[79:0] == '0 ? 1'b0 : sp3;
      end
    end

    // ------------------------------------------------------------- 4: normalize
    // The first one goes to the top, but the exponent must not fall below 1.
    logic [6:0] zeros, left;
    logic [79:0] norm;
    logic signed [10:0] exp5;
    logic [23:0] man5;
    logic half5, rest5;
    always_comb begin
      zeros = 7'd80;
      for (int i = 0; i < 80; i++) if (sum4[i]) zeros = 7'(79 - i);
      left = etop4 < 11'(zeros) ? etop4[6:0] : zeros;
      norm = sum4 << left;
    end
    always_ff @(posedge clk) begin
      special5 <= special4;
      value5   <= value4;
      sign5    <= sign4;
      exp5     <= etop4 + 11'sd1 - 11'(left);
      man5     <= norm[79:56];
      half5    <= norm[55];
      rest5    <= norm[54:0] != '0;
    end

    // ----------------------------------------------------------------- 5: round
    logic [33:0] rounded;
    assign rounded = {man5[23] ? exp5 : 11'd0, man5[22:0]} + 34'(half5 && (rest5 || man5[0]));
    always_ff @(posedge clk) begin
      if (special5) out_data[l] <= value5;
      else if (rounded[33:23] >= 11'd255) out_data[l] <= {sign5, 31'h7f80_0000};
      else out_data[l] <= {sign5, rounded[30:0]};
    end
  end

  logic unused;
  assign unused = &{1'b0, op2};

  // The low bit tells if a one was shifted out.
  function automatic logic [78:0] shift_right(input logic [77:0] x, input logic [6:0] n);
    logic [77:0] v;
    logic s;
    v = x;
    s = 1'b0;
    for (int i = 6; i >= 0; i--) begin
      if (n[i]) begin
        s = s || (v & ~({78{1'b1}} << (1 << i))) != '0;
        v = v >> (1 << i);
      end
    end
    return {v, s};
  endfunction
endmodule
