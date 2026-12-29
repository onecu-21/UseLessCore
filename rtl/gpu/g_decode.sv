// Decoder for RV32IM. There are no traps: ECALL ends the thread, FENCE does
// nothing because the memory accesses of all threads happen in order, and
// everything else outside RV32IM and the read-only CSRs is illegal.
module g_decode
  import g_pkg::*;
(
    input  logic [31:0] instr,
    output dec_t        dec
);
  logic [2:0] f3;
  logic [6:0] f7;
  logic [31:0] imm_i, imm_s, imm_b, imm_u, imm_j;
  logic rd_we;

  assign f3    = instr[14:12];
  assign f7    = instr[31:25];
  assign imm_i = {{20{instr[31]}}, instr[31:20]};
  assign imm_s = {{20{instr[31]}}, instr[31:25], instr[11:7]};
  assign imm_b = {{20{instr[31]}}, instr[7], instr[30:25], instr[11:8], 1'b0};
  assign imm_u = {instr[31:12], 12'b0};
  assign imm_j = {{12{instr[31]}}, instr[19:12], instr[20], instr[30:21], 1'b0};

  always_comb begin
    dec          = '0;
    dec.rd       = instr[11:7];
    dec.rs1_zero = instr[19:15] == '0;
    dec.rs2_zero = instr[24:20] == '0;
    dec.f3       = f3;
    dec.imm      = imm_i;
    rd_we        = 1'b0;
    case (instr[6:0])
      7'b0110111: begin  // LUI
        rd_we       = 1'b1;
        dec.imm     = imm_u;
        dec.opb_imm = 1'b1;
        dec.alu     = G_B;
      end
      7'b0010111: begin  // AUIPC
        rd_we       = 1'b1;
        dec.imm     = imm_u;
        dec.opa_pc  = 1'b1;
        dec.opb_imm = 1'b1;
      end
      7'b1101111: begin  // JAL
        rd_we   = 1'b1;
        dec.imm = imm_j;
        dec.jal = 1'b1;
      end
      7'b1100111: begin  // JALR
        rd_we       = 1'b1;
        dec.jalr    = 1'b1;
        dec.opb_imm = 1'b1;
        dec.illegal = f3 != 3'd0;
      end
      7'b1100011: begin  // branches
        dec.imm     = imm_b;
        dec.branch  = 1'b1;
        dec.illegal = f3[2:1] == 2'b01;
      end
      7'b0000011: begin  // loads
        rd_we       = 1'b1;
        dec.load    = 1'b1;
        dec.opb_imm = 1'b1;
        dec.illegal = f3 == 3'd3 || f3 > 3'd5;
      end
      7'b0100011: begin  // stores
        dec.imm     = imm_s;
        dec.store   = 1'b1;
        dec.opb_imm = 1'b1;
        dec.illegal = f3 > 3'd2;
      end
      7'b0010011, 7'b0110011: begin  // integer operations
        rd_we       = 1'b1;
        dec.opb_imm = !instr[5];
        case (f3)
          3'd0:    dec.alu = instr[5] && f7[5] ? G_SUB : G_ADD;
          3'd1:    dec.alu = G_SLL;
          3'd2:    dec.alu = G_SLT;
          3'd3:    dec.alu = G_SLTU;
          3'd4:    dec.alu = G_XOR;
          3'd5:    dec.alu = f7[5] ? G_SRA : G_SRL;
          3'd6:    dec.alu = G_OR;
          default: dec.alu = G_AND;
        endcase
        if (instr[5] && f7 == 7'd1) begin
          dec.mul = !f3[2];
          dec.div = f3[2];
        end else if (instr[5] || f3 == 3'd1 || f3 == 3'd5) begin
          dec.illegal = !(f7 == 7'd0 || (f7 == 7'h20 && (f3 == 3'd5 || (f3 == 3'd0 && instr[5]))));
        end
      end
      7'b0001111: dec.illegal = f3 != 3'd0;  // FENCE
      7'b1110011: begin
        if (instr[31:7] == '0) dec.quit = 1'b1;
        else if (f3 == 3'd2 && instr[19:15] == '0) begin  // CSRR
          rd_we   = 1'b1;
          dec.csr = 1'b1;
          case (instr[31:20])
            12'hcc0: dec.csr_sel = CSR_GID;
            12'hcc1: dec.csr_sel = CSR_ARG;
            12'hcc2: dec.csr_sel = CSR_COUNT;
            12'hf14: dec.csr_sel = CSR_HART;
            12'hc00: dec.csr_sel = CSR_CYCLE;
            default: dec.illegal = 1'b1;
          endcase
        end else dec.illegal = 1'b1;
      end
      default: dec.illegal = 1'b1;
    endcase
    dec.rd_we = rd_we && instr[11:7] != '0;
  end
endmodule
