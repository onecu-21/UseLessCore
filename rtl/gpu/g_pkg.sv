// Instruction set and shared types of the GPU. docs/gpu_isa.md explains the ISA.
package g_pkg;
  typedef enum logic [5:0] {
    OP_BAD   = 6'd0,
    OP_MOV   = 6'd1,   OP_SEL   = 6'd2,   OP_IADD  = 6'd3,   OP_ISUB  = 6'd4,
    OP_IMUL  = 6'd5,   OP_IMULH = 6'd6,   OP_UMULH = 6'd7,   OP_IMAD  = 6'd8,
    OP_AND   = 6'd9,   OP_OR    = 6'd10,  OP_XOR   = 6'd11,  OP_SHL   = 6'd12,
    OP_SHR   = 6'd13,  OP_ASR   = 6'd14,  OP_IMIN  = 6'd15,  OP_IMAX  = 6'd16,
    OP_UMIN  = 6'd17,  OP_UMAX  = 6'd18,  OP_ICMP  = 6'd19,  OP_UCMP  = 6'd20,
    OP_ISET  = 6'd21,  OP_USET  = 6'd22,  OP_FCMP  = 6'd23,  OP_FSET  = 6'd24,
    OP_FADD  = 6'd25,  OP_FMUL  = 6'd26,  OP_FMA   = 6'd27,  OP_FMIN  = 6'd28,
    OP_FMAX  = 6'd29,  OP_F2I   = 6'd30,  OP_F2U   = 6'd31,  OP_I2F   = 6'd32,
    OP_U2F   = 6'd33,  OP_FDIV  = 6'd34,  OP_FSQRT = 6'd35,  OP_IDIV  = 6'd36,
    OP_UDIV  = 6'd37,  OP_IREM  = 6'd38,  OP_UREM  = 6'd39,  OP_LD    = 6'd40,
    OP_ST    = 6'd41,  OP_BR    = 6'd42,  OP_EXIT  = 6'd43,  OP_MOVS  = 6'd44,
    OP_NOP   = 6'd45
  } op_e;

  // Conditions of comparisons
  typedef enum logic [2:0] {C_EQ, C_NE, C_LT, C_LE, C_GT, C_GE} cond_e;

  // Special registers for MOVS
  typedef enum logic [2:0] {SR_THREAD, SR_ARG, SR_COUNT, SR_HART, SR_CYCLE} sreg_e;

  // What the lane calculates in one cycle
  typedef enum logic [3:0] {
    G_A, G_B, G_ADD, G_SUB, G_AND, G_OR, G_XOR, G_SHL, G_SHR, G_ASR, G_IMIN, G_IMAX, G_UMIN, G_UMAX, G_SET, G_CVT
  } alu_e;

  // Operations of the arithmetic pipeline. Without any flag it is a * b + c.
  typedef struct packed {
    logic pass;         // the result of the lane, unchanged
    logic add;          // a + b
    logic mul;          // a * b
    logic fmin;
    logic fmax;
    logic cvt;          // integer to floating point
    logic is_unsigned;
    logic raw;          // round what the divider calculated
    logic imul;         // the low half of an integer product, plus c with imad
    logic imulh;
    logic imad;
  } fop_t;

  typedef struct packed {
    logic        illegal;
    logic [2:0]  guard;     // {inverted, predicate}; 0: always
    logic [5:0]  rd;
    logic        use_imm;   // the second operand; the third one is then in rs1
    logic [31:0] imm;
    logic [2:0]  neg;
    logic [1:0]  abs;
    logic        pipe;      // writes a register through the arithmetic pipeline
    fop_t        fop;
    alu_e        alu;
    logic [2:0]  sub;       // condition, rounding mode or size
    logic        cmp_u;     // compare unsigned
    logic        cmp_f;     // compare floating point
    logic        pred_we;
    logic        sel;
    logic        movs;
    logic        load;
    logic        store;
    logic        div;
    logic        fdiv;      // with div: FDIV or FSQRT
    logic        sqrt;
    logic        br;
    logic        quit;
  } dec_t;

  typedef enum logic [2:0] {
    FAULT_NONE, FAULT_FETCH, FAULT_ILLEGAL, FAULT_TARGET, FAULT_LOAD, FAULT_STORE
  } fault_e;
endpackage
