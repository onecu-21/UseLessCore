// One integer ALU of the P-core between registers.
module sky_alu
  import rv_pkg::*;
(
    input  logic        clk,
    input  alu_op_e     op,
    input  logic        w,
    input  logic [63:0] a,
    input  logic [63:0] b,
    output logic [63:0] result
);
  alu_op_e op_q;
  logic w_q;
  logic [63:0] a_q, b_q, r;
  rv_alu u_alu (.op(op_q), .w(w_q), .a(a_q), .b(b_q), .result(r));
  always_ff @(posedge clk) begin
    op_q   <= op;
    w_q    <= w;
    a_q    <= a;
    b_q    <= b;
    result <= r;
  end
endmodule
