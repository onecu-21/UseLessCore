// Integer ALU for RV64I, including the 32-bit "W" operations.
module rv_alu
  import rv_pkg::*;
(
    input  alu_op_e     op,
    input  logic        w,
    input  logic [63:0] a,
    input  logic [63:0] b,
    output logic [63:0] result
);
  logic [5:0] shamt;
  logic [63:0] shr_in, full;

  assign shamt = {b[5] && !w, b[4:0]};

  // Right shifts of W operations first extend the low word to 64 bits.
  always_comb begin
    shr_in = a;
    if (w) shr_in = {{32{op == ALU_SRA && a[31]}}, a[31:0]};
  end

  always_comb begin
    case (op)
      ALU_ADD:  full = a + b;
      ALU_SUB:  full = a - b;
      ALU_SLL:  full = a << shamt;
      ALU_SLT:  full = {63'b0, $signed(a) < $signed(b)};
      ALU_SLTU: full = {63'b0, a < b};
      ALU_XOR:  full = a ^ b;
      ALU_SRL:  full = shr_in >> shamt;
      ALU_SRA:  full = $unsigned($signed(shr_in) >>> shamt);
      ALU_OR:   full = a | b;
      ALU_AND:  full = a & b;
      default:  full = '0;
    endcase
  end

  assign result = w ? {{32{full[31]}}, full[31:0]} : full;
endmodule
