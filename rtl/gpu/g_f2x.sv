// Floating-point operations of one lane with an integer result: conversion,
// comparison, classification and move. Without state.
module g_f2x
  import g_pkg::*;
(
    input  f2x_e        op,
    input  logic [2:0]  f3,           // the comparison or the rounding mode
    input  logic        is_unsigned,
    input  logic [31:0] a,
    input  logic [31:0] b,
    output logic [31:0] result
);
  logic nan_a, nan_b, zero_a, both_zero, eq, lt, sign;
  logic [7:0] exp;
  assign sign      = a[31];
  assign exp       = a[30:23];
  assign nan_a     = exp == '1 && a[22:0] != '0;
  assign nan_b     = b[30:23] == '1 && b[22:0] != '0;
  assign zero_a    = a[30:0] == '0;
  assign both_zero = zero_a && b[30:0] == '0;
  assign eq        = a == b || both_zero;
  assign lt        = !both_zero && (a[31] != b[31] ? a[31] : a != b && ((a[30:0] < b[30:0]) ^ a[31]));

  // Conversion: 32 bits before the point, one after it, and a sticky bit
  logic [31:0] whole, limit;
  logic [32:0] mag;
  logic [55:0] shifted;
  logic half, rest, up, over;
  logic [2:0] rm;
  assign rm = f3 == 3'd7 ? 3'd0 : f3;
  always_comb begin
    // The value is man * 2^(exp - 150); below one half only the sticky bit is left.
    shifted = {32'b0, 1'b1, a[22:0]} << (exp >= 8'd126 ? 6'(exp - 8'd126) : 6'd0);
    whole   = shifted[55:24];
    half    = shifted[23];
    rest    = shifted[22:0] != '0;
    if (exp < 8'd126) begin
      whole = '0;
      half  = 1'b0;
      rest  = !zero_a;
    end
    case (rm)
      3'd1:    up = 1'b0;
      3'd2:    up = sign && (half || rest);
      3'd3:    up = !sign && (half || rest);
      3'd4:    up = half;
      default: up = half && (rest || whole[0]);
    endcase
    mag = {1'b0, whole} + 33'(up);
    if (is_unsigned) begin
      over  = exp > 8'd158 || mag[32] || (sign && mag != '0);
      limit = sign && !nan_a ? '0 : '1;
    end else begin
      over  = exp > 8'd158 || mag > (sign ? 33'h8000_0000 : 33'h7fff_ffff);
      limit = sign && !nan_a ? 32'h8000_0000 : 32'h7fff_ffff;
    end

    case (op)
      F2X_CVT: result = over ? limit : sign ? -mag[31:0] : mag[31:0];
      F2X_CMP: result = {31'b0, !nan_a && !nan_b && ((f3 != 3'd1 && eq) || (f3 != 3'd2 && lt))};
      F2X_CLASS: begin
        result    = '0;
        result[0] = sign && exp == '1 && !nan_a;
        result[1] = sign && exp != '0 && exp != '1;
        result[2] = sign && exp == '0 && !zero_a;
        result[3] = sign && zero_a;
        result[4] = !sign && zero_a;
        result[5] = !sign && exp == '0 && !zero_a;
        result[6] = !sign && exp != '0 && exp != '1;
        result[7] = !sign && exp == '1 && !nan_a;
        result[8] = nan_a && !a[22];
        result[9] = nan_a && a[22];
      end
      default: result = a;
    endcase
  end
endmodule
