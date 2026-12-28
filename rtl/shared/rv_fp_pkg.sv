// Types and functions shared by the floating-point units. Numbers are worked on
// in one internal form that holds single and double precision, normal and
// subnormal values; `d` selects double precision everywhere.
package rv_fp_pkg;

  // Accrued exception flags, in the order of fflags
  typedef struct packed {
    logic nv;  // invalid
    logic dz;  // division by zero
    logic of;
    logic uf;
    logic nx;
  } fflags_t;

  // value = (-1)^sign * man * 2^(exp-52), with man[52] set unless it is zero
  typedef struct packed {
    logic               sign;
    logic signed [12:0] exp;
    logic [52:0]        man;
    logic               zero;
    logic               sub;  // was subnormal
    logic               inf;
    logic               nan;
    logic               snan;
  } fp_t;

  typedef struct packed {
    logic [63:0] bits;
    fflags_t     flags;
  } fp_res_t;

  localparam logic [2:0] RNE = 3'd0;
  localparam logic [2:0] RDN = 3'd2;
  localparam logic [2:0] RUP = 3'd3;
  localparam logic [2:0] RMM = 3'd4;

  // Single-precision values fill the upper half of a register with ones.
  function automatic logic [63:0] box(input logic [31:0] x);
    return {32'hffff_ffff, x};
  endfunction

  function automatic logic [63:0] canonical_nan(input logic d);
    return d ? 64'h7ff8_0000_0000_0000 : box(32'h7fc0_0000);
  endfunction

  // A single-precision operand that is not boxed counts as a quiet NaN.
  function automatic logic [31:0] unbox(input logic [63:0] x);
    return x[63:32] == '1 ? x[31:0] : 32'h7fc0_0000;
  endfunction

  // Number of leading zeros, as a tree. The top bit tells that all are zero; then
  // the others are ones.
  function automatic logic [6:0] lzc64(input logic [63:0] x);
    logic [63:0] z;
    logic [63:0][5:0] n;
    z = ~x;
    n = '0;
    for (int l = 0; l < 6; l++) begin
      for (int i = 0; i < 32 >> l; i++) begin
        n[i] = z[2*i+1] ? n[2*i] | 6'(1 << l) : n[2*i+1];
        z[i] = z[2*i+1] && z[2*i];
      end
    end
    return {z[0], n[0]};
  endfunction

  function automatic fp_t unpack(input logic [63:0] x, input logic d);
    logic [31:0] s;
    logic [10:0] e;
    logic [51:0] f;
    logic [5:0] lz;
    logic e_max;
    s     = unbox(x);
    e     = d ? x[62:52] : {3'b0, s[30:23]};
    f     = d ? x[51:0] : {s[22:0], 29'b0};
    e_max = d ? e == '1 : e[7:0] == '1;
    lz    = 6'(lzc64({1'b0, f, 11'h7ff}));
    unpack.sign = d ? x[63] : s[31];
    unpack.zero = e == '0 && f == '0;
    unpack.sub  = e == '0 && f != '0;
    unpack.inf  = e_max && f == '0;
    unpack.nan  = e_max && f != '0;
    unpack.snan = e_max && f != '0 && !f[51];
    if (e != '0) begin
      unpack.man = {1'b1, f};
      unpack.exp = 13'(e) - (d ? 13'sd1023 : 13'sd127);
    end else begin
      unpack.man = {1'b0, f} << lz;
      unpack.exp = (d ? -13'sd1022 : -13'sd126) - 13'(lz);
    end
  endfunction

  function automatic logic round_up(input logic [2:0] rm, input logic sign, input logic lsb,
                                    input logic guard, input logic rest);
    case (rm)
      RNE:     return guard && (rest || lsb);
      RDN:     return sign && (guard || rest);
      RUP:     return !sign && (guard || rest);
      RMM:     return guard;
      default: return 1'b0;
    endcase
  endfunction

  // Round (-1)^sign * m * 2^(exp-63), where m[63] is set and `sticky` stands for
  // nonzero digits below m.
  function automatic fp_res_t round(input logic sign, input logic signed [13:0] exp,
                                    input logic [63:0] m, input logic sticky, input logic d,
                                    input logic [2:0] rm);
    logic signed [13:0] emin, emax, sh_full;
    logic [6:0] sh;
    logic [62:0] ms;
    logic lost, guard, rest, inc, inc0, tiny, overflow, to_inf, sub;
    logic [10:0] be;
    logic [62:0] sum_d, sum_d1;
    logic [30:0] sum_s, sum_s1;

    emin    = d ? -14'sd1022 : -14'sd126;
    emax    = d ? 14'sd1023 : 14'sd127;
    sub     = exp < emin;
    sh_full = emin - exp;
    sh      = !sub ? 7'd0 : sh_full > 14'sd64 ? 7'd64 : sh_full[6:0];
    ms      = 63'(m >> sh);
    lost    = (m & ~(64'hffff_ffff_ffff_ffff << sh)) != '0;
    guard   = d ? ms[10] : ms[39];
    rest    = (d ? ms[9:0] != '0 : ms[38:0] != '0) || lost || sticky;
    inc     = round_up(rm, sign, d ? ms[11] : ms[40], guard, rest);

    // The carry of the increment moves into the exponent as it should. Both sums
    // are ready before it is known whether to round up.
    be      = sub ? '0 : 11'(exp + (d ? 14'sd1023 : 14'sd127));
    sum_d   = {be, ms[62:11]};
    sum_s   = {be[7:0], ms[62:40]};
    sum_d1  = sum_d + 63'd1;
    sum_s1  = sum_s + 31'd1;
    if (inc) begin
      sum_d = sum_d1;
      sum_s = sum_s1;
    end

    // Tiny is decided after rounding, as if the exponent had no limit.
    inc0    = round_up(rm, sign, d ? m[11] : m[40], d ? m[10] : m[39],
                       (d ? m[9:0] != '0 : m[38:0] != '0) || sticky);
    tiny    = sub && !(sh_full == 14'sd1 && inc0 && (d ? m[63:11] == '1 : m[63:40] == '1));

    overflow = exp > emax || (!sub && (d ? sum_d[62:52] == '1 : sum_s[30:23] == '1));
    to_inf   = rm == RNE || rm == RMM || (rm == RDN && sign) || (rm == RUP && !sign);

    round.flags = '0;
    if (overflow) begin
      round.flags.of = 1'b1;
      round.flags.nx = 1'b1;
      round.bits = d ? {sign, to_inf ? 63'h7ff0_0000_0000_0000 : 63'h7fef_ffff_ffff_ffff}
                     : box({sign, to_inf ? 31'h7f80_0000 : 31'h7f7f_ffff});
    end else begin
      round.flags.nx = guard || rest;
      round.flags.uf = tiny && (guard || rest);
      round.bits = d ? {sign, sum_d} : box({sign, sum_s});
    end
  endfunction
endpackage
