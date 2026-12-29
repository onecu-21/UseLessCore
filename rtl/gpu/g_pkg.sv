// Shared types of the GPU.
package g_pkg;
  typedef enum logic [3:0] {
    G_ADD, G_SUB, G_SLL, G_SLT, G_SLTU, G_XOR, G_SRL, G_SRA, G_OR, G_AND, G_B
  } alu_e;

  typedef enum logic [2:0] {CSR_GID, CSR_ARG, CSR_COUNT, CSR_HART, CSR_CYCLE} csr_e;

  typedef struct packed {
    logic        illegal;
    logic        rd_we;    // never for x0
    logic [4:0]  rd;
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
    logic        div;
    logic        csr;
    csr_e        csr_sel;
    logic        quit;     // ECALL: the thread ends
  } dec_t;

  typedef enum logic [2:0] {
    FAULT_NONE, FAULT_FETCH, FAULT_ILLEGAL, FAULT_TARGET, FAULT_LOAD, FAULT_STORE
  } fault_e;
endpackage
