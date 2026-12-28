// Division and square root for F and D, one at a time, STEPS result digits per
// cycle. Both follow the same recurrence on the remainder:
//   division     r = 2r - divisor
//   square root  r = 2r - (2 * root + digit)
// A digit is 1 if the difference is not negative.
module rv_fdiv
  import rv_fp_pkg::*;
#(
    parameter int unsigned STEPS = 2
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        start,   // only when not busy
    input  logic        kill,    // forget the operation
    input  logic        is_sqrt,
    input  logic        d,
    input  logic [2:0]  rm,      // resolved rounding mode
    input  logic [63:0] a,
    input  logic [63:0] b,
    output logic        busy,
    output logic        done,    // the result is valid until `take`
    input  logic        take,
    output logic [63:0] result,
    output fflags_t     flags
);
  localparam int unsigned FracW = 56;  // digits after the first
  typedef enum logic [2:0] {IDLE, UNPACK, PREP, ITER, NORM, ROUND, DONE} state_e;
  state_e state;

  logic sq, dbl;
  logic [2:0] mode;
  logic [63:0] ra, rb;
  fp_t ua, ub;

  // Results that need no calculation
  logic special, sign;
  fp_res_t sp;
  assign sign = sq ? ua.sign : ua.sign ^ ub.sign;
  always_comb begin
    special = 1'b1;
    sp      = '0;
    sp.bits = canonical_nan(dbl);
    if (sq) begin
      if (ua.nan) sp.flags.nv = ua.snan;
      else if (ua.zero || (ua.inf && !ua.sign)) sp.bits = ra;
      else if (ua.sign) sp.flags.nv = 1'b1;
      else special = 1'b0;
    end else begin
      if (ua.nan || ub.nan) sp.flags.nv = ua.snan || ub.snan;
      else if ((ua.inf && ub.inf) || (ua.zero && ub.zero)) sp.flags.nv = 1'b1;
      else if (ua.inf || ub.zero) begin
        sp.bits     = dbl ? {sign, 63'h7ff0_0000_0000_0000} : box({sign, 31'h7f80_0000});
        sp.flags.dz = !ua.inf;
      end else if (ua.zero || ub.inf) sp.bits = dbl ? {sign, 63'b0} : box({sign, 31'b0});
      else special = 1'b0;
    end
  end

  // Fixed point with FracW digits after the point
  typedef logic [FracW+2:0] num_t;
  num_t rem, rem_n, quo, quo_n, digit, digit_n, sub, x;
  logic ge, first;
  logic signed [13:0] exp;
  logic signed [12:0] exp_a;
  logic [5:0] count;

  assign exp_a = ua.exp;
  // An odd exponent leaves a factor of two in the radicand.
  assign x     = sq && exp_a[0] ? {1'b0, ua.man, 5'b0} : {2'b0, ua.man, 4'b0};
  assign first = sq || ua.man >= ub.man;

  always_comb begin
    rem_n   = rem;
    quo_n   = quo;
    digit_n = digit;
    sub     = '0;
    ge      = 1'b0;
    for (int i = 0; i < STEPS; i++) begin
      sub = sq ? {quo_n[FracW+1:0], 1'b0} | digit_n : {2'b0, ub.man, 4'b0};
      ge  = {rem_n, 1'b0} >= {1'b0, sub};
      if (ge) begin
        rem_n = {rem_n[FracW+1:0], 1'b0} - sub;
        quo_n = quo_n | digit_n;
      end else rem_n = {rem_n[FracW+1:0], 1'b0};
      digit_n = digit_n >> 1;
    end
  end

  fp_res_t rounded;
  logic msb, sticky;
  logic [63:0] man;
  assign msb     = quo[FracW];
  assign rounded = round(sign, exp, man, sticky, dbl, mode);

  assign busy = state != IDLE;
  assign done = state == DONE;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) state <= IDLE;
    else begin
      case (state)
        IDLE:    if (start) state <= UNPACK;
        UNPACK:  state <= PREP;
        PREP:    state <= special ? DONE : ITER;
        ITER:    if (count == 6'd1) state <= NORM;
        NORM:    state <= ROUND;
        ROUND:   state <= DONE;
        default: if (take) state <= IDLE;
      endcase
      if (kill && busy) state <= IDLE;
    end
  end
  always_ff @(posedge clk) begin
    case (state)
      IDLE: begin
        ra   <= a;
        rb   <= b;
        sq   <= is_sqrt;
        dbl  <= d;
        mode <= rm;
      end
      UNPACK: begin
        ua <= unpack(ra, dbl);
        ub <= unpack(rb, dbl);
      end
      PREP: begin
        exp    <= sq ? 14'(exp_a >>> 1) : 14'(ua.exp) - 14'(ub.exp);
        rem    <= sq ? x - (num_t'(1) << FracW) : first ? x - {2'b0, ub.man, 4'b0} : x;
        quo    <= num_t'(first) << FracW;
        digit  <= num_t'(1) << (FracW - 1);
        // Enough digits for the precision, one for the first being 0, and guard
        count  <= 6'((dbl ? 56 : 28) / STEPS);
        result <= sp.bits;
        flags  <= sp.flags;
      end
      ITER: begin
        rem   <= rem_n;
        quo   <= quo_n;
        digit <= digit_n;
        count <= count - 6'd1;
      end
      NORM: begin
        exp    <= msb ? exp : exp - 14'sd1;
        man    <= msb ? {quo[FracW:0], 7'b0} : {quo[FracW-1:0], 8'b0};
        sticky <= rem != '0;
      end
      ROUND: begin
        result <= rounded.bits;
        flags  <= rounded.flags;
      end
      default: ;
    endcase
  end

  logic unused;
  assign unused = &{1'b0, ua, ub, quo};
endmodule
