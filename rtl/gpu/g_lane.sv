// The arithmetic of one lane, without state.
module g_lane
  import g_pkg::*;
(
    input  alu_e        alu,
    input  logic [2:0]  f3,
    input  logic [31:0] rs1,     // for comparisons and products
    input  logic [31:0] rs2,
    input  logic [31:0] a,       // operands of the ALU
    input  logic [31:0] b,
    output logic [31:0] result,
    output logic        cond,    // of a branch
    output logic [31:0] product
);
  logic lt, ltu;
  assign lt  = $signed(rs1) < $signed(rs2);
  assign ltu = rs1 < rs2;

  always_comb begin
    case (alu)
      G_ADD:   result = a + b;
      G_SUB:   result = a - b;
      G_SLL:   result = a << b[4:0];
      G_SLT:   result = {31'b0, $signed(a) < $signed(b)};
      G_SLTU:  result = {31'b0, a < b};
      G_XOR:   result = a ^ b;
      G_SRL:   result = a >> b[4:0];
      G_SRA:   result = $unsigned($signed(a) >>> b[4:0]);
      G_OR:    result = a | b;
      G_AND:   result = a & b;
      default: result = b;
    endcase
    case (f3[2:1])
      2'b00:   cond = (rs1 == rs2) ^ f3[0];
      2'b10:   cond = lt ^ f3[0];
      default: cond = ltu ^ f3[0];
    endcase
  end

  // MUL, MULH, MULHSU, MULHU
  logic signed [32:0] ma, mb;
  logic signed [65:0] p;
  assign ma      = $signed({f3[1:0] != 2'd3 && rs1[31], rs1});
  assign mb      = $signed({!f3[1] && rs2[31], rs2});
  assign p       = ma * mb;
  assign product = f3[1:0] == 2'd0 ? p[31:0] : p[63:32];

  logic unused;
  assign unused = &{1'b0, p[65:64]};
endmodule
