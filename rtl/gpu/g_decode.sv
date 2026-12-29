// Instruction decoder.
//
//   63            32 31 30 29 27 26 21 20 15 14  9 8   6 5    0
//   immediate        0  I  sub   src1  src0  dst   guard op
//   0 abs neg src2   0  0  sub   src1  src0  dst   guard op
//
// The fields of the second form: src2 in 37:32, neg in 40:38, abs in 42:41.
// With I the immediate is the second operand, and src1 is the third one.
module g_decode
  import g_pkg::*;
(
    input  logic [63:0] instr,
    output dec_t        dec
);
  op_e op;
  logic unused;
  assign unused = &{1'b0, instr[26:15]};
  logic imm_ok, plain;  // may have an immediate operand / may have neg and abs
  assign op = op_e'(instr[5:0]);

  always_comb begin
    dec         = '0;
    dec.guard   = instr[8:6];
    dec.rd      = instr[14:9];
    dec.sub     = instr[29:27];
    dec.use_imm = instr[30];
    dec.imm     = instr[63:32];
    dec.alu     = G_A;
    imm_ok      = 1'b1;
    plain       = 1'b1;
    dec.fop.pass = 1'b1;
    case (op)
      OP_MOV: begin
        dec.pipe = 1'b1;
        if (dec.use_imm) dec.alu = G_B;
      end
      OP_SEL: begin
        dec.pipe = 1'b1;
        dec.sel  = 1'b1;
      end
      OP_IADD, OP_ISUB, OP_AND, OP_OR, OP_XOR, OP_SHL, OP_SHR, OP_ASR, OP_IMIN, OP_IMAX, OP_UMIN, OP_UMAX: begin
        dec.pipe = 1'b1;
        case (op)
          OP_IADD: dec.alu = G_ADD;
          OP_ISUB: dec.alu = G_SUB;
          OP_AND:  dec.alu = G_AND;
          OP_OR:   dec.alu = G_OR;
          OP_XOR:  dec.alu = G_XOR;
          OP_SHL:  dec.alu = G_SHL;
          OP_SHR:  dec.alu = G_SHR;
          OP_ASR:  dec.alu = G_ASR;
          OP_IMIN: dec.alu = G_IMIN;
          OP_IMAX: dec.alu = G_IMAX;
          OP_UMIN: dec.alu = G_UMIN;
          default: dec.alu = G_UMAX;
        endcase
      end
      OP_IMUL, OP_IMULH, OP_UMULH, OP_IMAD: begin
        dec.pipe            = 1'b1;
        dec.fop             = '0;
        dec.fop.imul        = op == OP_IMUL || op == OP_IMAD;
        dec.fop.imad        = op == OP_IMAD;
        dec.fop.imulh       = op == OP_IMULH || op == OP_UMULH;
        dec.fop.is_unsigned = op == OP_UMULH;
      end
      OP_ICMP, OP_UCMP, OP_FCMP, OP_ISET, OP_USET, OP_FSET: begin
        dec.alu     = G_SET;
        dec.cmp_u   = op == OP_UCMP || op == OP_USET;
        dec.cmp_f   = op == OP_FCMP || op == OP_FSET;
        dec.pipe    = op == OP_ISET || op == OP_USET || op == OP_FSET;
        dec.pred_we = !dec.pipe;
        dec.illegal = dec.sub > 3'd5 || (dec.pred_we && (dec.rd[5:2] != '0 || dec.rd[1:0] == '0));
      end
      OP_FADD, OP_FMUL, OP_FMA, OP_FMIN, OP_FMAX: begin
        dec.pipe     = 1'b1;
        dec.fop      = '0;
        dec.fop.add  = op == OP_FADD;
        dec.fop.mul  = op == OP_FMUL;
        dec.fop.fmin = op == OP_FMIN;
        dec.fop.fmax = op == OP_FMAX;
      end
      OP_F2I, OP_F2U: begin
        dec.pipe    = 1'b1;
        dec.alu     = G_CVT;
        dec.cmp_u   = op == OP_F2U;
        imm_ok      = 1'b0;
        dec.illegal = dec.sub > 3'd3;
      end
      OP_I2F, OP_U2F: begin
        dec.pipe            = 1'b1;
        dec.fop             = '0;
        dec.fop.cvt         = 1'b1;
        dec.fop.is_unsigned = op == OP_U2F;
        imm_ok              = 1'b0;
      end
      OP_FDIV, OP_FSQRT, OP_IDIV, OP_UDIV, OP_IREM, OP_UREM: begin
        dec.div  = 1'b1;
        dec.fdiv = op == OP_FDIV || op == OP_FSQRT;
        dec.sqrt = op == OP_FSQRT;
        dec.sub  = {1'b0, op == OP_IREM || op == OP_UREM, op == OP_UDIV || op == OP_UREM};
        imm_ok   = op != OP_FSQRT;
      end
      OP_LD, OP_ST: begin
        dec.load    = op == OP_LD;
        dec.store   = op == OP_ST;
        dec.alu     = G_ADD;
        dec.use_imm = 1'b1;  // the offset; what a store writes is in src1
        dec.illegal = instr[30] || dec.sub == 3'd3 || dec.sub > (op == OP_LD ? 3'd5 : 3'd2);
        plain       = 1'b0;
      end
      OP_BR: begin
        dec.br      = 1'b1;
        dec.illegal = instr[30];
        plain       = 1'b0;
      end
      OP_EXIT: dec.quit = 1'b1;
      OP_MOVS: begin
        dec.pipe    = 1'b1;
        dec.movs    = 1'b1;
        dec.illegal = dec.sub > 3'd4;
      end
      OP_NOP: ;
      default: dec.illegal = 1'b1;
    endcase
    if (instr[31] || (instr[30] && !imm_ok) || (plain && !instr[30] && instr[63:43] != '0)) dec.illegal = 1'b1;
    if (plain && !instr[30]) begin
      dec.neg = instr[40:38];
      dec.abs = instr[42:41];
    end
    if (dec.illegal) begin
      dec.pipe    = 1'b0;
      dec.pred_we = 1'b0;
    end
  end
endmodule
