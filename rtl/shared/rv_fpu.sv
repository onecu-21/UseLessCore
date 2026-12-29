// Pipelined floating-point unit for F and D: everything except division and
// square root. One operation per cycle, result after LATENCY cycles.
//
//   1  unpack the operands
//   2  multiply; compare, classify, move
//   3  align and add; convert to integer
//   4  normalize
//   5  round
//
// All operations that round share the last two stages. The others put their
// result in `sp` and pass through.
//
// With SERIAL_MUL the product comes from a multiplier outside, which may take
// several cycles. It starts together with an operation that raises need_prod,
// `hold` keeps that operation in stage 1, and prod_in has to be there in the
// cycle after `hold` falls. Division and square root work the same way then: the
// quotient or root takes the place of a product. It has 56 digits after the
// point, or 28 in single precision, and one more bit that stands for a remainder.
module rv_fpu
  import rv_fp_pkg::*;
#(
    parameter bit SERIAL_MUL = 1'b0
) (
    input  logic        clk,
    input  logic         hold,
    input  logic [105:0] prod_in,
    output logic         need_prod,
    output logic [52:0]  man_a,     // factors, in the cycle of the operands
    output logic [52:0]  man_b,
    output logic         skip,      // the quotient of the operation in stage 1 is not needed
    output logic         odd,       // its operand has an odd exponent
    input  logic [31:0] instr,  // selects the operation
    input  logic [2:0]  rm,     // resolved rounding mode
    input  logic [63:0] a,      // rs1, an integer for moves and conversions from one
    input  logic [63:0] b,
    input  logic [63:0] c,
    output logic [63:0] result,
    output fflags_t     flags
);
  // ------------------------------------------------------------------ stage 1
  typedef struct packed {
    logic fma;       // also addition and multiplication
    logic add;
    logic div;       // only with SERIAL_MUL
    logic sqrt;
    logic neg_p;     // negate the product
    logic neg_c;
    logic sgnj;
    logic minmax;
    logic cmp;
    logic class_x;
    logic mv_x;      // to an integer register
    logic mv_f;
    logic cvt_ff;    // between the precisions
    logic cvt_xf;    // to integer
    logic cvt_fx;    // from integer
    logic d;         // the result, or the operand if the result is an integer
    logic is_unsigned;
    logic is_long;
    logic [2:0] rm;
    logic [2:0] f3;
  } op_t;

  op_t op, op1, op2, op3, op4;
  logic [4:0] funct5;
  logic is_op, add, mul, div, sqrt, src_d;
  assign funct5 = instr[31:27];
  assign is_op  = instr[4];  // OP-FP, otherwise one of the four FMA opcodes
  assign add    = is_op && funct5[4:1] == 4'b0000;
  assign mul    = is_op && funct5 == 5'b00010;
  assign div    = SERIAL_MUL && is_op && funct5 == 5'b00011;
  assign sqrt   = SERIAL_MUL && is_op && funct5 == 5'b01011;
  always_comb begin
    op             = '0;
    op.fma         = !is_op || add || mul || div || sqrt;
    op.add         = add;
    op.div         = div;
    op.sqrt        = sqrt;
    op.neg_p       = !is_op && instr[3];
    op.neg_c       = is_op ? add && funct5[0] : instr[2];
    op.sgnj        = is_op && funct5 == 5'b00100;
    op.minmax      = is_op && funct5 == 5'b00101;
    op.cmp         = is_op && funct5 == 5'b10100;
    op.class_x     = is_op && funct5 == 5'b11100 && instr[12];
    op.mv_x        = is_op && funct5 == 5'b11100 && !instr[12];
    op.mv_f        = is_op && funct5 == 5'b11110;
    op.cvt_ff      = is_op && funct5 == 5'b01000;
    op.cvt_xf      = is_op && funct5 == 5'b11000;
    op.cvt_fx      = is_op && funct5 == 5'b11010;
    op.d           = instr[25];
    op.is_unsigned = instr[20];
    op.is_long     = instr[21];
    op.rm          = rm;
    op.f3          = instr[14:12];
  end
  assign src_d = op.d ^ op.cvt_ff;

  fp_t ua, ub, a1, b1, c1, one;
  assign ua = unpack(a, src_d);
  assign ub = unpack(b, src_d);
  logic [63:0] a1_raw, b1_raw;
  assign one = '{sign: 1'b0, exp: '0, man: {1'b1, 52'b0}, default: '0};
  assign need_prod = op.fma && !add;
  assign man_a     = ua.man;
  assign man_b     = ub.man;
  always_ff @(posedge clk) if (!hold) begin
    op1    <= op;
    a1     <= ua;
    a1_raw <= a;
    b1_raw <= b;
    b1     <= add ? one : ub;
    c1     <= unpack(add ? b : c, src_d);
    // x * y is x * y + 0, with the zero that keeps the sign of the product.
    if (mul || div) c1 <= '{sign: ua.sign ^ ub.sign, zero: 1'b1, default: '0};
    // Dividing by zero is like multiplying by infinity, and the reverse.
    if (div) begin
      b1.inf  <= ub.zero;
      b1.zero <= ub.inf;
    end
    if (sqrt) begin
      b1 <= one;
      c1 <= '{sign: ua.sign, zero: 1'b1, default: '0};
    end
  end

  // ------------------------------------------------------------------ stage 2
  // Comparisons work on the bits: sign and magnitude, single precision on top.
  logic [63:0] ca, cb, sgn, mm;
  logic lt, eq, any_nan, any_snan, pick_a;
  assign ca = op1.d ? a1_raw : {unbox(a1_raw), 32'b0};
  assign cb = op1.d ? b1_raw : {unbox(b1_raw), 32'b0};
  always_comb begin
    any_nan  = a1.nan || b1.nan;
    any_snan = a1.snan || b1.snan;
    eq       = ca == cb || (a1.zero && b1.zero);
    if (ca[63] != cb[63]) lt = ca[63];
    else lt = ca[63] ? ca[62:0] > cb[62:0] : ca[62:0] < cb[62:0];
    pick_a   = b1.nan || (!a1.nan && (lt ^ op1.f3[0]));
    mm       = a1.nan && b1.nan ? canonical_nan(1'b1) : pick_a ? ca : cb;
    case (op1.f3[1:0])
      2'd0:    sgn = {cb[63], ca[62:0]};
      2'd1:    sgn = {!cb[63], ca[62:0]};
      default: sgn = {ca[63] ^ cb[63], ca[62:0]};
    endcase
  end

  logic sp2, sp3, sp4;  // the result is already known
  logic [63:0] sp2_bits, sp3_bits, sp4_bits;
  fflags_t sp2_flags, sp3_flags, sp4_flags;
  fp_t a2, c2;
  logic sign_p2, zero_p2;
  // The product takes bits 105:0 of the sum. The addend starts 55 places
  // further up and is shifted down to its weight; what falls off at the bottom
  // is only sticky. If it is even larger than that, the product cannot do more
  // than break a tie.
  localparam int unsigned SumW = 161;
  logic signed [13:0] exp_p, diff, sum_exp2;
  logic [7:0] align, align2;
  logic [5:0] c_tz;  // trailing zeros of the addend
  logic c_top, c_lost2;
  always_comb begin
    logic signed [13:0] ea, eb, bias;
    ea   = 14'(a1.exp);
    eb   = 14'(b1.exp);
    bias = 14'sd56;
    if (op1.div || op1.sqrt) bias = op1.d ? 14'sd103 : 14'sd131;
    if (op1.sqrt) ea = ea >>> 1;
    exp_p = op1.div ? ea - eb + bias : ea + eb + bias;
  end
  assign skip = a1.zero || a1.inf || a1.nan || b1.zero || b1.inf || b1.nan;
  assign odd  = a1.exp[0];
  assign diff  = exp_p - 14'(c1.exp);
  assign c_top = !c1.zero && (a1.zero || b1.zero || diff < 0);
  assign align = c_top || c1.zero ? 8'd0 : diff > 14'sd162 ? 8'd162 : diff[7:0];
  always_comb begin
    c_tz = '0;
    for (int i = 52; i >= 0; i--) if (c1.man[i]) c_tz = 6'(i);
  end

  logic [105:0] prod2, prod_q;
  logic [63:0] x2;  // magnitude of an integer
  logic x2_neg;

  logic x_neg, p_inf, p_bad, bad, c_sign;
  logic [63:0] x_ext;
  always_comb begin
    x_ext = op1.is_long ? a1_raw : {{32{a1_raw[31] && !op1.is_unsigned}}, a1_raw[31:0]};
    x_neg = x_ext[63] && !op1.is_unsigned;
  end
  assign p_inf  = a1.inf || b1.inf;
  assign p_bad  = (a1.inf && b1.zero) || (a1.zero && b1.inf);
  assign c_sign = c1.sign ^ op1.neg_c;
  assign bad    = p_bad || (op1.sqrt && a1.sign && !a1.zero && !a1.nan) || a1.snan || b1.snan || c1.snan
               || (p_inf && c1.inf && !a1.nan && !b1.nan
                   && (a1.sign ^ b1.sign ^ op1.neg_p) != c_sign);

  always_ff @(posedge clk) begin
    op2       <= op1;
    a2        <= a1;
    c2        <= c1;
    c2.sign   <= c_sign;
    sign_p2   <= a1.sign ^ b1.sign ^ op1.neg_p;
    zero_p2   <= a1.zero || b1.zero;
    align2    <= align;
    c_lost2   <= !c1.zero && align > 8'(SumW - 53) + 8'(c_tz);
    sum_exp2  <= c_top ? 14'(c1.exp) : exp_p;
    if (!SERIAL_MUL) prod_q <= a1.man * b1.man;
    x2        <= x_neg ? -x_ext : x_ext;
    x2_neg    <= x_neg;

    sp2       <= 1'b1;
    sp2_flags <= '0;
    sp2_bits  <= '0;
    if (op1.sgnj || op1.minmax) begin
      sp2_bits <= op1.sgnj ? sgn : mm;
      if (!op1.d) sp2_bits <= box(op1.sgnj ? sgn[63:32] : a1.nan && b1.nan ? 32'h7fc0_0000 : mm[63:32]);
      sp2_flags.nv <= op1.minmax && any_snan;
    end else if (op1.cmp) begin
      sp2_bits[0]  <= !any_nan && (op1.f3[1] ? eq : op1.f3[0] ? lt && !eq : lt || eq);
      sp2_flags.nv <= op1.f3[1] ? any_snan : any_nan;
    end else if (op1.class_x) begin
      sp2_bits[9:0] <= {a1.nan && !a1.snan, a1.snan, !a1.sign && a1.inf,
                        !a1.sign && !(a1.inf || a1.nan || a1.sub || a1.zero),
                        !a1.sign && a1.sub, !a1.sign && a1.zero, a1.sign && a1.zero,
                        a1.sign && a1.sub, a1.sign && !(a1.inf || a1.nan || a1.sub || a1.zero),
                        a1.sign && a1.inf};
      if (a1.nan) sp2_bits[7:0] <= '0;
    end else if (op1.mv_x) begin
      sp2_bits <= op1.d ? a1_raw : {{32{a1_raw[31]}}, a1_raw[31:0]};
    end else if (op1.mv_f) begin
      sp2_bits <= op1.d ? a1_raw : box(a1_raw[31:0]);
    end else if (op1.fma) begin
      sp2          <= bad || a1.nan || b1.nan || c1.nan || p_inf || c1.inf;
      sp2_flags.nv <= bad;
      sp2_flags.dz <= op1.div && b1.inf && !a1.zero && !a1.inf && !a1.nan;
      sp2_bits     <= canonical_nan(op1.d);
      if (!bad && !a1.nan && !b1.nan && !c1.nan) begin
        if (op1.d) sp2_bits <= {p_inf ? a1.sign ^ b1.sign ^ op1.neg_p : c_sign, 63'h7ff0_0000_0000_0000};
        else sp2_bits <= box({p_inf ? a1.sign ^ b1.sign ^ op1.neg_p : c_sign, 31'h7f80_0000});
      end
    end else if (op1.cvt_ff) begin
      sp2          <= a1.nan || a1.inf || a1.zero;
      sp2_flags.nv <= a1.snan;
      if (a1.nan) sp2_bits <= canonical_nan(op1.d);
      else if (op1.d) sp2_bits <= {a1.sign, a1.inf ? 63'h7ff0_0000_0000_0000 : 63'b0};
      else sp2_bits <= box({a1.sign, a1.inf ? 31'h7f80_0000 : 31'b0});
    end else begin  // conversions with integers; zero is the only special integer
      sp2 <= op1.cvt_fx && x_ext == '0;
      if (!op1.d) sp2_bits <= box('0);
    end
  end

  // A sum is x * 1 + y, which needs no multiplier.
  assign prod2 = !SERIAL_MUL ? prod_q : op2.add ? {1'b0, a2.man, 52'b0} : prod_in;

  // ------------------------------------------------------------------ stage 3
  // Both differences are calculated, and the one that is not negative is used.
  logic [SumW-1:0] p_wide, c_shift;
  logic subtract;
  logic [SumW:0] sum, sum_neg;
  assign subtract = sign_p2 != c2.sign;
  assign p_wide   = zero_p2 ? '0 : SumW'(prod2);
  assign c_shift  = c2.zero ? '0 : {c2.man, 108'b0} >> align2;
  // With digits lost, the true difference lies just above the one less.
  assign sum      = {1'b0, p_wide} + ({1'b0, c_shift} ^ {(SumW + 1){subtract}})
                  + (SumW + 1)'(subtract && !c_lost2);
  assign sum_neg  = {1'b0, c_shift} - {1'b0, p_wide};

  // Conversion to integer
  logic [6:0] xi_sh;
  logic [127:0] xi;
  logic xi_inc, xi_big, xi_bad;
  logic [64:0] xi_int;
  logic [63:0] xi_max, xi_res;
  always_comb begin
    if (a2.exp >= 13'sd63) xi_sh = 7'd0;
    else xi_sh = a2.exp < -13'sd2 ? 7'd66 : 7'(13'sd63 - a2.exp);
    xi     = a2.zero ? '0 : {a2.man, 75'b0} >> xi_sh;
    xi_inc = round_up(op2.rm, a2.sign, xi[64], xi[63], xi[62:0] != '0);
    xi_int = {1'b0, xi[127:64]} + 65'(xi_inc);
    // Magnitude too large for the type
    if (op2.is_unsigned) begin
      xi_big = a2.sign ? xi_int != '0 : op2.is_long ? xi_int[64] : xi_int[64:32] != '0;
    end else if (op2.is_long) begin
      xi_big = xi_int > {2'b01, 63'b0} - 65'(!a2.sign);
    end else xi_big = xi_int > 65'h8000_0000 - 65'(!a2.sign);
    xi_bad = a2.nan || a2.inf || a2.exp > 13'sd63 || xi_big;
    if (a2.zero) xi_bad = 1'b0;

    xi_max = op2.is_long ? 64'h7fff_ffff_ffff_ffff : 64'h0000_0000_7fff_ffff;
    if (op2.is_unsigned) xi_max = '1;
    if (a2.sign && !a2.nan) xi_max = op2.is_unsigned ? '0 : ~xi_max;
    if (xi_bad) xi_res = xi_max;
    else xi_res = a2.sign ? -xi_int[63:0] : xi_int[63:0];
    if (!op2.is_long) xi_res = {{32{xi_res[31]}}, xi_res[31:0]};
  end

  logic sign3, sticky3, zero_sign3;
  logic signed [13:0] exp3;
  logic [SumW-1:0] mag3;
  always_ff @(posedge clk) begin
    op3        <= op2;
    sp3        <= sp2 || op2.cvt_xf;
    sp3_bits   <= op2.cvt_xf ? xi_res : sp2_bits;
    sp3_flags  <= sp2_flags;
    if (op2.cvt_xf) begin
      sp3_flags    <= '0;
      sp3_flags.nv <= xi_bad;
      sp3_flags.nx <= !xi_bad && xi[63:0] != '0;
    end

    sticky3    <= c_lost2;
    zero_sign3 <= subtract ? op2.rm == RDN : sign_p2;
    exp3       <= sum_exp2;
    // Bits are only lost while the product is the larger one.
    if (subtract && sum[SumW]) begin
      sign3 <= c2.sign;
      mag3  <= sum_neg[SumW-1:0];
    end else begin
      sign3 <= sign_p2;
      mag3  <= sum[SumW-1:0];
    end
    if (op2.cvt_fx || op2.cvt_ff) begin
      sticky3 <= 1'b0;
      sign3   <= op2.cvt_fx ? x2_neg : a2.sign;
      exp3    <= op2.cvt_fx ? 14'sd63 : 14'(a2.exp);
      mag3    <= {op2.cvt_fx ? x2 : {a2.man, 11'b0}, 97'b0};
    end
  end

  // ------------------------------------------------------------------ stage 4
  logic [7:0] lz;
  logic [2:0][6:0] lz_part;
  logic [SumW-1:0] norm;
  assign lz_part[2] = lzc64(mag3[SumW-1-:64]);
  assign lz_part[1] = lzc64(mag3[SumW-65-:64]);
  assign lz_part[0] = lzc64({mag3[SumW-129:0], {(192 - SumW) {1'b0}}});
  assign lz = !lz_part[2][6] ? {2'd0, lz_part[2][5:0]}
            : !lz_part[1][6] ? {2'd1, lz_part[1][5:0]} : {2'd2, lz_part[0][5:0]};
  assign norm = mag3 << lz;

  logic sign4, sticky4;
  logic signed [13:0] exp4;
  logic [63:0] man4;
  always_ff @(posedge clk) begin
    op4       <= op3;
    sp4       <= sp3;
    sp4_bits  <= sp3_bits;
    sp4_flags <= sp3_flags;
    sign4     <= sign3;
    exp4      <= exp3 - 14'(lz);
    man4      <= norm[SumW-1-:64];
    sticky4   <= sticky3 || norm[SumW-65:0] != '0;
    if (!sp3 && mag3 == '0 && !sticky3) begin  // exact zero
      sp4       <= 1'b1;
      sp4_bits  <= op3.d ? {zero_sign3, 63'b0} : box({zero_sign3, 31'b0});
      sp4_flags <= '0;
    end
  end

  // ------------------------------------------------------------------ stage 5
  fp_res_t rounded;
  assign rounded = round(sign4, exp4, man4, sticky4, op4.d, op4.rm);
  always_ff @(posedge clk) begin
    result <= sp4 ? sp4_bits : rounded.bits;
    flags  <= sp4 ? sp4_flags : rounded.flags;
  end

  logic unused;
  assign unused = &{1'b0, instr, prod_in, prod_q, op1, op2, op3, op4, b1, a2, c2, sum_neg[SumW]};
endmodule
