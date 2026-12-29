// Multiplier, divider and square root of the E-core, for integers and for the
// mantissas of floating-point numbers. All use the same three registers and the
// same adder: acc + mcand * digit.
//
// Multiplication: shift and add, BITS multiplier bits per cycle. It takes 64/BITS
// cycles, half of that for the short form (w), and one more for a negative second
// operand of MULH. `product` is complete one cycle after `more` falls, and stays
// until the next start. After a short operation it is 32 places too far up.
//
// Division: one digit per cycle, restoring. The digit for the adder is -1, or +1
// for a negative divisor. Leading zeros of an integer dividend are skipped, 16 or
// 4 at a time. A negative result takes two cycles more.
//   integers    lo gives up the dividend at the top and takes the quotient in at
//               the bottom, acc is the remainder, mcand the divisor
//   mantissas   the same, with a / 2 as the first remainder: a / b, with 56 digits
//               after the point, or 28 in the short form
//   square root lo gives up two digits per cycle. mcand is {root, 01}, which is
//               what has to be subtracted.
// `quot` is the quotient or root of mantissas with a last bit for a remainder. It
// is there when `product` would be.
//
// `done` is high for one cycle. BITS must be 16.
module e_muldiv #(
    parameter int unsigned BITS = 16
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        start,   // only while no operation runs
    input  logic [ 1:0] op,      // funct3[1:0]; 3 for mantissas
    input  logic        w,
    input  logic        div,     // DIV, DIVU, REM, REMU, or mantissas with fp
    input  logic        fp,
    input  logic        sqrt,    // with div and fp
    input  logic [63:0] a,
    input  logic [63:0] b,
    input  logic        skip,    // in the cycle after start: no quotient is needed
    input  logic        odd,     // in the cycle after start: root of 2a, not of a
    output logic        more,    // this is not the last step
    output logic [127:0] product,
    output logic [57:0] quot,
    output logic        done,
    output logic [63:0] result
);
  // {acc, lo}: partial product, shifted right as multiplier bits are used up
  logic signed [64:0] mcand, acc;
  logic [63:0] lo;
  logic [6:0] steps;
  logic run, fix, high, w_q;
  logic div_q, fp_q, sqrt_q, sgn;
  logic prep;       // first cycle of a division
  logic lead;       // only leading zeros so far
  logic neg;        // the result has to be negated
  logic [1:0] nfix; // its two cycles

  logic signed [BITS:0] digit;
  logic signed [65:0] base;
  logic signed [65+BITS:0] sum;
  logic ge, last;
  always_comb begin
    // The top bit of a negative multiplier weighs -2^64, not +2^64.
    digit = steps == '0 ? '1 : {1'b0, lo[BITS-1:0]};
    base  = 66'(acc);
    if (div_q) begin
      digit = mcand[64] ? (BITS + 1)'(1) : '1;
      base  = sqrt_q ? {1'b0, acc[62:0], lo[63:62]} : {1'b0, acc[63:0], lo[63]};
      if (prep || nfix[1]) base = '0;
    end
  end
  assign sum = (66 + BITS)'(base) + (66 + BITS)'(mcand) * (66 + BITS)'(digit);
  assign ge  = !sum[65];

  logic a_neg, b_neg, b_zero;
  logic [63:0] mag;
  assign a_neg  = sgn && (w_q ? mcand[31] : mcand[63]);
  assign b_neg  = sgn && (w_q ? lo[31] : lo[63]);
  assign b_zero = lo[31:0] == '0 && (w_q || lo[63:32] == '0);
  assign mag    = a_neg ? sum[63:0] : mcand[63:0];

  always_comb begin
    last = steps == '0 || (steps == 7'd1 && !fix);
    if (div_q) last = prep ? fp_q && skip : nfix != '0 ? nfix[1] : steps == 7'd1 && !neg;
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      run  <= 1'b0;
      done <= 1'b0;
    end else begin
      done <= 1'b0;
      if (start) run <= 1'b1;
      else if (run && last) begin
        run  <= 1'b0;
        done <= 1'b1;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (start) begin
      mcand  <= {a[63] && op != 2'b11 && !div, a};
      acc    <= '0;
      lo     <= b;
      steps  <= !div ? (w ? 7'(32 / BITS) : 7'(64 / BITS)) : fp ? (w ? 7'd29 : 7'd57) : w ? 7'd32 : 7'd64;
      fix    <= op == 2'b01 && b[63];
      high   <= div ? op[1] : op != 2'b00;
      w_q    <= w;
      div_q  <= div;
      fp_q   <= fp;
      sqrt_q <= sqrt;
      sgn    <= !op[0];
      prep   <= div;
      nfix   <= '0;
    end else if (run && !div_q) begin
      if (steps == '0) acc <= sum[64:0];
      else begin
        {acc, lo} <= {sum[64+BITS:0], lo[63:BITS]};
        steps     <= steps - 1'b1;
      end
    end else if (run && prep) begin
      prep <= 1'b0;
      neg  <= !fp_q && (high ? a_neg : (a_neg ^ b_neg) && !b_zero);
      lead <= !fp_q && !b_zero;  // a division by zero gives ones from the start
      if (sqrt_q) begin
        mcand <= 65'd1;
        lo    <= odd ? {mcand[52:0], 11'b0} : {1'b0, mcand[52:0], 10'b0};
      end else if (fp_q) begin
        mcand <= w_q ? {1'b0, lo[42:0], 21'b0} : {12'b0, lo[63:11]};
        acc   <= {1'b0, mcand[64:1]};
        lo    <= {mcand[0], 63'b0};
      end else begin
        mcand <= w_q ? {{33{b_neg}}, lo[31:0]} : {b_neg, lo};
        lo    <= w_q ? {mag[31:0], 32'b0} : mag;
      end
    end else if (run && nfix[0]) begin
      nfix  <= 2'b10;
      mcand <= {1'b0, high ? acc[63:0] : lo};
    end else if (run && nfix[1]) begin
      lo   <= sum[63:0];
      high <= 1'b0;
    end else if (run && lead && lo[63:48] == '0 && steps[6:4] > 3'd1) begin
      lo    <= lo << 16;
      steps <= steps - 7'd16;
    end else if (run && lead && lo[63:60] == '0 && steps[6:2] > 5'd1) begin
      lo    <= lo << 4;
      steps <= steps - 7'd4;
    end else if (run) begin
      lead <= 1'b0;
      acc  <= {1'b0, ge ? sum[63:0] : base[63:0]};
      if (sqrt_q) begin
        lo    <= lo << 2;
        mcand <= {mcand[63:2], ge, 2'b01};
      end else lo <= {lo[62:0], ge};
      steps <= steps - 7'd1;
      if (steps == 7'd1) nfix[0] <= neg;
    end
  end

  assign more    = run && (div_q ? !last : steps != 7'd1);
  assign product = {acc[63:0], lo};
  assign quot    = {sqrt_q ? mcand[58:2] : lo[56:0], acc != '0};
  always_comb begin
    result = lo;
    if (high) result = acc[63:0];
    if (w_q) result = div_q ? {{32{result[31]}}, result[31:0]} : {{32{lo[63]}}, lo[63:32]};
  end

  logic unused;
  assign unused = &{1'b0, sum};

  assert property (@(posedge clk) disable iff (!rst_n) start |-> !run);
endmodule
