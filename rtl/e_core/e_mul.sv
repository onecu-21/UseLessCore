// E-core multiplier: shift and add, BITS multiplier bits per cycle.
//
// Takes 64/BITS cycles, half of that for MULW, and one more for a negative
// second operand of MULH. `done` is high for one cycle. BITS must divide 32.
//
// `product` is complete one cycle after `more` falls, and stays until the next
// start. After a short operation (w) it is 32 places too far up.
module e_mul #(
    parameter int unsigned BITS = 16
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        start,   // only while no operation runs
    input  logic [ 1:0] op,      // funct3[1:0]: MUL, MULH, MULHSU, MULHU
    input  logic        w,
    input  logic [63:0] a,
    input  logic [63:0] b,
    output logic        more,    // this is not the last step
    output logic [127:0] product,
    output logic        done,
    output logic [63:0] result
);
  localparam int unsigned CntW = $clog2(64 / BITS + 1);

  // {acc, lo}: partial product, shifted right as multiplier bits are used up
  logic signed [64:0] mcand, acc;
  logic [63:0] lo;
  logic [CntW-1:0] steps;
  logic run, fix, high, w_q;

  logic signed [BITS:0] digit;
  logic signed [64+BITS:0] sum;
  // The top bit of a negative multiplier weighs -2^64, not +2^64.
  assign digit = steps == '0 ? '1 : {1'b0, lo[BITS-1:0]};
  assign sum   = (65 + BITS)'(acc) + (65 + BITS)'(mcand) * (65 + BITS)'(digit);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      run  <= 1'b0;
      done <= 1'b0;
    end else begin
      done <= 1'b0;
      if (start) run <= 1'b1;
      else if (run && (steps == '0 || (steps == CntW'(1) && !fix))) begin
        run  <= 1'b0;
        done <= 1'b1;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (start) begin
      mcand <= {a[63] && op != 2'b11, a};
      acc   <= '0;
      lo    <= b;
      steps <= w ? CntW'(32 / BITS) : CntW'(64 / BITS);
      fix   <= op == 2'b01 && b[63];
      high  <= op != 2'b00;
      w_q   <= w;
    end else if (run) begin
      if (steps == '0) acc <= sum[64:0];
      else begin
        {acc, lo} <= {sum, lo[63:BITS]};
        steps     <= steps - 1'b1;
      end
    end
  end

  assign more    = run && steps != CntW'(1);
  assign product = {acc[63:0], lo};
  always_comb begin
    result = lo;
    if (high) result = acc[63:0];
    if (w_q) result = {{32{lo[63]}}, lo[63:32]};
  end

  assert property (@(posedge clk) disable iff (!rst_n) start |-> !run);
endmodule
