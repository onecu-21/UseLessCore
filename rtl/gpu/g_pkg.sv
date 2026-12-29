// Shared types of the GPU.
package g_pkg;
  typedef enum logic [3:0] {
    G_ADD, G_SUB, G_SLL, G_SLT, G_SLTU, G_XOR, G_SRL, G_SRA, G_OR, G_AND, G_B
  } alu_e;

  // Operations of the floating-point pipeline. Without any of the flags from add
  // to raw it is a * b + c.
  typedef struct packed {
    logic       add;          // a + b
    logic       mul;          // a * b
    logic       neg_p;
    logic       neg_c;
    logic       sgnj;
    logic       minmax;
    logic       mv;           // the bits of an integer
    logic       cvt;          // the value of an integer
    logic       is_unsigned;
    logic       raw;          // round what the divider calculated
    logic [2:0] rm;
    logic [2:0] f3;
  } fop_t;

  // Those with an integer result
  typedef enum logic [1:0] {F2X_CVT, F2X_CMP, F2X_CLASS, F2X_MV} f2x_e;

  typedef enum logic [2:0] {CSR_GID, CSR_ARG, CSR_COUNT, CSR_HART, CSR_CYCLE} csr_e;

  typedef struct packed {
    logic        illegal;
    logic        rd_we;    // never for x0
    logic [4:0]  rd;
    logic        rd_f;     // registers of the floating-point file
    logic        rs1_f;
    logic        rs2_f;
    logic        rs1_zero;
    logic        rs2_zero;
    logic        opa_pc;
    logic        opb_imm;
    logic [31:0] imm;
    alu_e        alu;
    logic [2:0]  f3;
    logic        branch;
    logic        jal;
    logic        jalr;
    logic        load;
    logic        store;
    logic        mul;
    logic        div;      // also FDIV and FSQRT, then with rd_f
    logic        sqrt;
    logic        fpu;      // goes through the floating-point pipeline
    fop_t        fop;
    logic        f2x;
    f2x_e        f2x_op;
    logic        csr;
    csr_e        csr_sel;
    logic        quit;     // ECALL: the thread ends
  } dec_t;

  typedef enum logic [2:0] {
    FAULT_NONE, FAULT_FETCH, FAULT_ILLEGAL, FAULT_TARGET, FAULT_LOAD, FAULT_STORE
  } fault_e;
endpackage
