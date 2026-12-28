// RV64IM + Zicsr + Zifencei decoder. Every encoding that is not implemented
// raises `illegal`, and then no other control signal is set. EXT_A adds the A
// extension, EXT_F both F and D, EXT_S the instructions of S mode. The decoder does not know the
// current mode.
module rv_decoder
  import rv_pkg::*;
#(
    parameter bit EXT_A = 1'b0,
    parameter bit EXT_F = 1'b0,
    parameter bit EXT_S = 1'b0
) (
    input  logic [31:0] instr,
    output dec_t        dec
);
  logic [6:0] opcode, funct7;
  logic [2:0] funct3;
  logic [63:0] imm_i, imm_s, imm_b, imm_u, imm_j;

  assign opcode = instr[6:0];
  assign funct3 = instr[14:12];
  assign funct7 = instr[31:25];
  assign imm_i  = {{52{instr[31]}}, instr[31:20]};
  assign imm_s  = {{52{instr[31]}}, instr[31:25], instr[11:7]};
  assign imm_b  = {{52{instr[31]}}, instr[7], instr[30:25], instr[11:8], 1'b0};
  assign imm_u  = {{32{instr[31]}}, instr[31:12], 12'b0};
  assign imm_j  = {{44{instr[31]}}, instr[19:12], instr[20], instr[30:21], 1'b0};

  dec_t d;
  logic rounds;  // the instruction has a rounding mode

  always_comb begin
    d      = '0;
    rounds = 1'b0;
    case (opcode)
      7'b0110111: begin  // LUI
        d.rd_we   = 1'b1;
        d.imm     = imm_u;
        d.opa_sel = OPA_ZERO;
        d.opb_imm = 1'b1;
      end
      7'b0010111: begin  // AUIPC
        d.rd_we   = 1'b1;
        d.imm     = imm_u;
        d.opa_sel = OPA_PC;
        d.opb_imm = 1'b1;
      end
      7'b1101111: begin  // JAL
        d.rd_we = 1'b1;
        d.imm   = imm_j;
        d.jal   = 1'b1;
      end
      7'b1100111: begin  // JALR
        d.rd_we   = 1'b1;
        d.use_rs1 = 1'b1;
        d.imm     = imm_i;
        d.jalr    = 1'b1;
        d.illegal = funct3 != 3'b000;
      end
      7'b1100011: begin  // branches
        d.use_rs1 = 1'b1;
        d.use_rs2 = 1'b1;
        d.imm     = imm_b;
        d.branch  = 1'b1;
        d.illegal = funct3[2:1] == 2'b01;
      end
      7'b0000011: begin  // loads
        d.rd_we   = 1'b1;
        d.use_rs1 = 1'b1;
        d.imm     = imm_i;
        d.opb_imm = 1'b1;
        d.load    = 1'b1;
        d.illegal = funct3 == 3'b111;
      end
      7'b0100011: begin  // stores
        d.use_rs1 = 1'b1;
        d.use_rs2 = 1'b1;
        d.imm     = imm_s;
        d.opb_imm = 1'b1;
        d.store   = 1'b1;
        d.illegal = funct3[2];
      end
      7'b0010011, 7'b0011011: begin  // OP-IMM, OP-IMM-32
        d.rd_we   = 1'b1;
        d.use_rs1 = 1'b1;
        d.imm     = imm_i;
        d.opb_imm = 1'b1;
        d.alu_w   = opcode[3];
        case (funct3)
          3'b000: d.alu_op = ALU_ADD;
          3'b001: begin
            d.alu_op  = ALU_SLL;
            d.illegal = opcode[3] ? funct7 != 7'b0000000 : funct7[6:1] != 6'b000000;
          end
          3'b010: d.alu_op = ALU_SLT;
          3'b011: d.alu_op = ALU_SLTU;
          3'b100: d.alu_op = ALU_XOR;
          3'b101: begin
            d.alu_op  = funct7[5] ? ALU_SRA : ALU_SRL;
            d.illegal = {funct7[6], funct7[4:1]} != 5'b0 || (opcode[3] && funct7[0]);
          end
          3'b110: d.alu_op = ALU_OR;
          default: d.alu_op = ALU_AND;
        endcase
        // Only ADDIW, SLLIW, SRLIW and SRAIW exist in OP-IMM-32.
        if (opcode[3] && funct3 != 3'b000 && funct3[1:0] != 2'b01) d.illegal = 1'b1;
      end
      7'b0110011, 7'b0111011: begin  // OP, OP-32
        d.rd_we   = 1'b1;
        d.use_rs1 = 1'b1;
        d.use_rs2 = 1'b1;
        d.alu_w   = opcode[3];
        case (funct3)
          3'b000: d.alu_op = funct7[5] ? ALU_SUB : ALU_ADD;
          3'b001: d.alu_op = ALU_SLL;
          3'b010: d.alu_op = ALU_SLT;
          3'b011: d.alu_op = ALU_SLTU;
          3'b100: d.alu_op = ALU_XOR;
          3'b101: d.alu_op = funct7[5] ? ALU_SRA : ALU_SRL;
          3'b110: d.alu_op = ALU_OR;
          default: d.alu_op = ALU_AND;
        endcase
        d.illegal = {funct7[6], funct7[4:0]} != 6'b0
                 || (funct7[5] && funct3 != 3'b000 && funct3 != 3'b101)
                 || (opcode[3] && funct3 != 3'b000 && funct3[1:0] != 2'b01);
        if (funct7 == 7'b0000001) begin  // M; OP-32 has no MULHW
          d.mul     = !funct3[2];
          d.div     = funct3[2];
          d.illegal = opcode[3] && !funct3[2] && funct3 != 3'b000;
        end
      end
      7'b0101111: begin  // AMO
        d.rd_we   = 1'b1;
        d.use_rs1 = 1'b1;
        d.use_rs2 = 1'b1;
        d.load    = 1'b1;
        d.store   = 1'b1;
        d.atomic  = 1'b1;
        d.illegal = funct3[2:1] != 2'b01;
        case (instr[31:27])
          5'b00010: begin  // LR
            d.use_rs2 = 1'b0;
            d.store   = 1'b0;
            if (instr[24:20] != 5'd0) d.illegal = 1'b1;
          end
          5'b00011, 5'b00001, 5'b00000, 5'b00100, 5'b01100, 5'b01000,
          5'b10000, 5'b10100, 5'b11000, 5'b11100: ;  // SC and AMOs
          default: d.illegal = 1'b1;
        endcase
        if (!EXT_A) d.illegal = 1'b1;
      end
      7'b0000111: begin  // LOAD-FP
        d.rd_we   = 1'b1;
        d.rd_f    = 1'b1;
        d.use_rs1 = 1'b1;
        d.imm     = imm_i;
        d.opb_imm = 1'b1;
        d.load    = 1'b1;
        d.fp_any  = 1'b1;
        d.illegal = !EXT_F || funct3[2:1] != 2'b01;
      end
      7'b0100111: begin  // STORE-FP
        d.use_rs1 = 1'b1;
        d.use_rs2 = 1'b1;
        d.rs2_f   = 1'b1;
        d.imm     = imm_s;
        d.opb_imm = 1'b1;
        d.store   = 1'b1;
        d.fp_any  = 1'b1;
        d.illegal = !EXT_F || funct3[2:1] != 2'b01;
      end
      7'b1000011, 7'b1000111, 7'b1001011, 7'b1001111: begin  // fused multiply-add
        d.rd_we   = 1'b1;
        d.rd_f    = 1'b1;
        d.use_rs1 = 1'b1;
        d.use_rs2 = 1'b1;
        d.use_rs3 = 1'b1;
        d.rs1_f   = 1'b1;
        d.rs2_f   = 1'b1;
        d.fp_any  = 1'b1;
        d.fp      = 1'b1;
        rounds    = 1'b1;
        d.illegal = !EXT_F || instr[26];
      end
      7'b1010011: begin  // OP-FP
        d.rd_we   = 1'b1;
        d.rd_f    = 1'b1;
        d.use_rs1 = 1'b1;
        d.use_rs2 = 1'b1;
        d.rs1_f   = 1'b1;
        d.rs2_f   = 1'b1;
        d.fp_any  = 1'b1;
        d.fp      = 1'b1;
        case (funct7[6:2])
          5'b00000, 5'b00001, 5'b00010: rounds = 1'b1;  // FADD, FSUB, FMUL
          5'b00011: begin  // FDIV
            rounds   = 1'b1;
            d.fp_div = 1'b1;
          end
          5'b01011: begin  // FSQRT
            rounds    = 1'b1;
            d.fp_div  = 1'b1;
            d.use_rs2 = 1'b0;
            d.illegal = instr[24:20] != 5'd0;
          end
          5'b00100: d.illegal = funct3[2] || funct3[1:0] == 2'b11;  // FSGNJ, FSGNJN, FSGNJX
          5'b00101: d.illegal = funct3[2:1] != 2'b00;  // FMIN, FMAX
          5'b01000: begin  // FCVT.S.D, FCVT.D.S
            rounds    = 1'b1;
            d.use_rs2 = 1'b0;
            d.illegal = instr[24:20] != {4'b0, !instr[25]};
          end
          5'b10100: begin  // FLE, FLT, FEQ
            d.rd_f    = 1'b0;
            d.illegal = funct3[2] || funct3[1:0] == 2'b11;
          end
          5'b11000: begin  // FCVT to an integer
            rounds    = 1'b1;
            d.rd_f    = 1'b0;
            d.use_rs2 = 1'b0;
            d.illegal = instr[24:22] != 3'd0;
          end
          5'b11010: begin  // FCVT from an integer
            rounds    = 1'b1;
            d.rs1_f   = 1'b0;
            d.use_rs2 = 1'b0;
            d.illegal = instr[24:22] != 3'd0;
          end
          5'b11100: begin  // FMV to an integer register, FCLASS
            d.rd_f    = 1'b0;
            d.use_rs2 = 1'b0;
            d.illegal = instr[24:20] != 5'd0 || funct3[2:1] != 2'b00;
          end
          5'b11110: begin  // FMV from an integer register
            d.rs1_f   = 1'b0;
            d.use_rs2 = 1'b0;
            d.illegal = instr[24:20] != 5'd0 || funct3 != 3'b000;
          end
          default: d.illegal = 1'b1;
        endcase
        if (!EXT_F || instr[26]) d.illegal = 1'b1;
      end
      7'b0001111: begin  // MISC-MEM: FENCE is a no-op, no other agent sees the memory
        d.fence_i = funct3 == 3'b001;
        d.illegal = funct3[2:1] != 2'b00;
      end
      7'b1110011: begin  // SYSTEM
        if (funct3 == 3'b000) begin
          case (instr)
            32'h0000_0073: d.ecall = 1'b1;
            32'h0010_0073: d.ebreak = 1'b1;
            32'h3020_0073: d.mret = 1'b1;
            32'h1050_0073: d.wfi = 1'b1;
            32'h1020_0073: begin
              d.sret    = 1'b1;
              d.illegal = !EXT_S;
            end
            default: begin
              d.sfence  = 1'b1;
              d.illegal = !EXT_S || funct7 != 7'b0001001 || instr[11:7] != 5'd0;
            end
          endcase
        end else begin
          d.csr     = 1'b1;
          d.rd_we   = 1'b1;
          d.use_rs1 = !funct3[2];
          d.illegal = funct3 == 3'b100;
        end
      end
      default: d.illegal = 1'b1;
    endcase
    d.fp_dyn = rounds && funct3 == 3'b111;
    if (rounds && (funct3 == 3'b101 || funct3 == 3'b110)) d.illegal = 1'b1;
    if (instr[11:7] == 5'd0 && !d.rd_f) d.rd_we = 1'b0;
    if (d.illegal) begin
      d         = '0;
      d.illegal = 1'b1;
    end
  end

  assign dec = d;
endmodule
