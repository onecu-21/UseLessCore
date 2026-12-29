// What one lane calculates in one cycle: integer operations, comparisons, and
// the conversion from floating point to integer. Without state.
module g_lane
  import g_pkg::*;
(
    input  alu_e        alu,
    input  logic [2:0]  sub,      // condition, or rounding mode of the conversion
    input  logic        is_unsigned,
    input  logic        is_float,
    input  logic [31:0] a,
    input  logic [31:0] b,
    output logic [31:0] sum,      // a + b
    output logic        flag,     // of a comparison
    output logic [31:0] result
);
  // ------------------------------------------------------------- comparisons
  logic lti, ltu, ltf, eq, nan, both_zero, less, equal;
  assign ltu       = a < b;
  assign lti       = a[31] != b[31] ? a[31] : ltu;
  assign eq        = a == b;
  assign nan       = a[30:0] > 31'h7f80_0000 || b[30:0] > 31'h7f80_0000;
  assign both_zero = a[30:0] == '0 && b[30:0] == '0;
  assign ltf       = !both_zero && (a[31] != b[31] ? a[31] : a[31] ? !ltu && !eq : ltu);
  assign less      = is_float ? ltf : is_unsigned ? ltu : lti;
  assign equal     = eq || (is_float && both_zero);
  always_comb begin
    case (cond_e'(sub))
      C_EQ:    flag = equal;
      C_NE:    flag = !equal;
      C_LT:    flag = less;
      C_LE:    flag = less || equal;
      C_GT:    flag = !less && !equal;
      default: flag = !less;
    endcase
    if (is_float && nan) flag = sub == C_NE;  // nothing else is true for a NaN
  end

  // -------------------------------------------------------------- conversion
  // 32 bits before the point, one after it, and a sticky bit
  logic sign, half, rest, up, over;
  logic [7:0] exp;
  logic [31:0] whole, limit, converted;
  logic [32:0] mag;
  logic [55:0] shifted;
  assign sign = a[31];
  assign exp  = a[30:23];
  always_comb begin
    shifted = {32'b0, 1'b1, a[22:0]} << (exp >= 8'd126 ? 6'(exp - 8'd126) : 6'd0);
    whole   = shifted[55:24];
    half    = shifted[23];
    rest    = shifted[22:0] != '0;
    if (exp < 8'd126) begin  // below one half
      whole = '0;
      half  = 1'b0;
      rest  = a[30:0] != '0;
    end
    case (sub[1:0])  // nearest even, toward zero, down, up
      2'd0:    up = half && (rest || whole[0]);
      2'd1:    up = 1'b0;
      2'd2:    up = sign && (half || rest);
      default: up = !sign && (half || rest);
    endcase
    mag = {1'b0, whole} + 33'(up);
    // A NaN counts as the largest number.
    if (is_unsigned) begin
      over  = exp > 8'd158 || mag[32] || (sign && mag != '0);
      limit = sign && a[30:0] <= 31'h7f80_0000 ? '0 : '1;
    end else begin
      over  = exp > 8'd158 || mag > (sign ? 33'h8000_0000 : 33'h7fff_ffff);
      limit = sign && a[30:0] <= 31'h7f80_0000 ? 32'h8000_0000 : 32'h7fff_ffff;
    end
    converted = over ? limit : sign ? -mag[31:0] : mag[31:0];
  end

  assign sum = a + b;
  always_comb begin
    case (alu)
      G_A:     result = a;
      G_B:     result = b;
      G_ADD:   result = sum;
      G_SUB:   result = a - b;
      G_AND:   result = a & b;
      G_OR:    result = a | b;
      G_XOR:   result = a ^ b;
      G_SHL:   result = a << b[4:0];
      G_SHR:   result = a >> b[4:0];
      G_ASR:   result = $unsigned($signed(a) >>> b[4:0]);
      G_IMIN:  result = lti ? a : b;
      G_IMAX:  result = lti ? b : a;
      G_UMIN:  result = ltu ? a : b;
      G_UMAX:  result = ltu ? b : a;
      G_SET:   result = {31'b0, flag};
      default: result = converted;
    endcase
  end
endmodule
