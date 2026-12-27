// New memory value of an atomic memory operation. Operands of the W forms
// come sign-extended, and only the low half of their result counts.
module rv_amo_alu (
    input  logic [ 4:0] funct5,
    input  logic [63:0] mem,
    input  logic [63:0] rs2,
    output logic [63:0] result
);
  logic less, pick_mem;
  // Bit 3 selects the unsigned forms, bit 2 the maximum.
  assign less     = funct5[3] ? mem < rs2 : $signed(mem) < $signed(rs2);
  assign pick_mem = less ^ funct5[2];

  always_comb begin
    case (funct5)
      5'b00001: result = rs2;
      5'b00000: result = mem + rs2;
      5'b00100: result = mem ^ rs2;
      5'b01100: result = mem & rs2;
      5'b01000: result = mem | rs2;
      default:  result = pick_mem ? mem : rs2;  // MIN, MAX, MINU, MAXU
    endcase
  end
endmodule
