// ISA-level types and constants shared by both cores.
package rv_pkg;

  // Not every core uses every constant.
  /* verilator lint_off UNUSEDPARAM */

  typedef enum logic [3:0] {
    ALU_ADD, ALU_SUB, ALU_SLL, ALU_SLT, ALU_SLTU,
    ALU_XOR, ALU_SRL, ALU_SRA, ALU_OR,  ALU_AND
  } alu_op_e;

  typedef enum logic [1:0] {OPA_RS1, OPA_PC, OPA_ZERO} opa_sel_e;

  // Decoded control signals. Register numbers, funct3 and the CSR address are
  // taken directly from the instruction word.
  typedef struct packed {
    logic        illegal;
    logic        rd_we;    // never set for x0, but for f0
    logic        use_rs1;
    logic        use_rs2;
    logic [63:0] imm;
    alu_op_e     alu_op;
    logic        alu_w;    // 32-bit operation, sign-extended result
    opa_sel_e    opa_sel;
    logic        opb_imm;
    logic        branch;
    logic        jal;
    logic        jalr;
    logic        mul;
    logic        div;      // and remainder
    logic        load;
    logic        store;
    logic        atomic;   // LR is also a load, SC and AMOs are load and store
    logic        csr;
    logic        fence_w;  // FENCE that waits for the earlier writes
    logic        fence_i;
    logic        ecall;
    logic        ebreak;
    logic        mret;
    logic        sret;
    logic        wfi;
    logic        sfence;   // SFENCE.VMA
    logic        fp_any;   // needs the floating-point state (mstatus.FS)
    logic        fp;       // executed by the floating-point unit
    logic        fp_div;   // by its iterative part: division, square root
    logic        fp_dyn;   // rounding mode from frm
    logic        rs1_f;    // floating-point registers
    logic        rs2_f;
    logic        use_rs3;  // always floating-point
    logic        rd_f;
  } dec_t;

  typedef enum logic [1:0] {PRV_U = 2'd0, PRV_S = 2'd1, PRV_M = 2'd3} priv_e;

  // One physical memory protection entry; addr counts 4-byte words.
  localparam int unsigned PMP_ENTRIES = 16;
  localparam logic [1:0] PMP_OFF   = 2'd0;
  localparam logic [1:0] PMP_TOR   = 2'd1;
  localparam logic [1:0] PMP_NAPOT = 2'd3;
  typedef struct packed {
    logic        l;
    logic [1:0]  a;
    logic        x;
    logic        w;
    logic        r;
    logic [53:0] addr;
  } pmp_t;

  // One Sv39 translation, as kept in a TLB
  typedef struct packed {
    logic [38:12] vpn;
    logic [1:0]   level;  // 0: 4 KiB, 1: 2 MiB, 2: 1 GiB
    logic [55:12] ppn;
    logic         d;
    logic         u;
    logic         x;
    logic         w;
    logic         r;
  } tlb_ent_t;

  // Synchronous exception causes (mcause)
  localparam logic [3:0] CAUSE_FETCH_MISALIGNED = 4'd0;
  localparam logic [3:0] CAUSE_FETCH_ACCESS     = 4'd1;
  localparam logic [3:0] CAUSE_ILLEGAL          = 4'd2;
  localparam logic [3:0] CAUSE_BREAKPOINT       = 4'd3;
  localparam logic [3:0] CAUSE_LOAD_ACCESS      = 4'd5;
  localparam logic [3:0] CAUSE_STORE_ACCESS     = 4'd7;
  localparam logic [3:0] CAUSE_FETCH_PAGE       = 4'd12;
  localparam logic [3:0] CAUSE_LOAD_PAGE        = 4'd13;
  localparam logic [3:0] CAUSE_STORE_PAGE       = 4'd15;
  localparam logic [3:0] CAUSE_ECALL_U          = 4'd8;  // plus the mode: 9 S, 11 M
  localparam logic [3:0] CAUSE_ECALL_M          = 4'd11;

  // Whether an address is in a region. Sizes must be powers of two, and the
  // base a multiple of the size.
  function automatic logic in_region(input logic [63:0] addr, input logic [63:0] base,
                                     input logic [63:0] size);
    return ((addr ^ base) & ~(size - 64'd1)) == '0;
  endfunction

  // Device registers may be in several regions. Unused entries repeat another one.
  localparam int unsigned IO_REGIONS = 4;
  typedef logic [IO_REGIONS-1:0][63:0] regions_t;
  function automatic logic in_regions(input logic [63:0] addr, input regions_t base, input regions_t size);
    in_regions = 1'b0;
    for (int i = 0; i < IO_REGIONS; i++) if (in_region(addr, base[i], size[i])) in_regions = 1'b1;
  endfunction

  // CSR addresses
  localparam logic [11:0] CSR_CYCLE         = 12'hC00;
  localparam logic [11:0] CSR_TIME          = 12'hC01;
  localparam logic [11:0] CSR_INSTRET       = 12'hC02;
  localparam logic [11:0] CSR_SSTATUS       = 12'h100;
  localparam logic [11:0] CSR_SIE           = 12'h104;
  localparam logic [11:0] CSR_STVEC         = 12'h105;
  localparam logic [11:0] CSR_SCOUNTEREN    = 12'h106;
  localparam logic [11:0] CSR_SENVCFG       = 12'h10A;
  localparam logic [11:0] CSR_SSCRATCH      = 12'h140;
  localparam logic [11:0] CSR_SEPC          = 12'h141;
  localparam logic [11:0] CSR_SCAUSE        = 12'h142;
  localparam logic [11:0] CSR_STVAL         = 12'h143;
  localparam logic [11:0] CSR_SIP           = 12'h144;
  localparam logic [11:0] CSR_SATP          = 12'h180;
  localparam logic [11:0] CSR_FFLAGS        = 12'h001;
  localparam logic [11:0] CSR_FRM           = 12'h002;
  localparam logic [11:0] CSR_FCSR          = 12'h003;
  localparam logic [11:0] CSR_MSTATUS       = 12'h300;
  localparam logic [11:0] CSR_MISA          = 12'h301;
  localparam logic [11:0] CSR_MEDELEG       = 12'h302;
  localparam logic [11:0] CSR_MIDELEG       = 12'h303;
  localparam logic [11:0] CSR_MIE           = 12'h304;
  localparam logic [11:0] CSR_MTVEC         = 12'h305;
  localparam logic [11:0] CSR_MCOUNTEREN    = 12'h306;
  localparam logic [11:0] CSR_MENVCFG       = 12'h30A;
  localparam logic [11:0] CSR_MCOUNTINHIBIT = 12'h320;
  localparam logic [11:0] CSR_MSCRATCH      = 12'h340;
  localparam logic [11:0] CSR_MEPC          = 12'h341;
  localparam logic [11:0] CSR_MCAUSE        = 12'h342;
  localparam logic [11:0] CSR_MTVAL         = 12'h343;
  localparam logic [11:0] CSR_MIP           = 12'h344;
  localparam logic [11:0] CSR_TSELECT       = 12'h7A0;
  localparam logic [11:0] CSR_TDATA1        = 12'h7A1;
  localparam logic [11:0] CSR_TDATA2        = 12'h7A2;
  localparam logic [11:0] CSR_TDATA3        = 12'h7A3;
  localparam logic [11:0] CSR_TINFO         = 12'h7A4;
  localparam logic [11:0] CSR_MCYCLE        = 12'hB00;
  localparam logic [11:0] CSR_MINSTRET      = 12'hB02;
  localparam logic [11:0] CSR_MVENDORID     = 12'hF11;
  localparam logic [11:0] CSR_MARCHID       = 12'hF12;
  localparam logic [11:0] CSR_MIMPID        = 12'hF13;
  localparam logic [11:0] CSR_MHARTID       = 12'hF14;
  localparam logic [11:0] CSR_MCONFIGPTR    = 12'hF15;

  /* verilator lint_on UNUSEDPARAM */
endpackage
