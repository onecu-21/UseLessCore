// P-core sizes and the types passed between its modules.
//
// Queue ids carry one extra top bit (the wrap bit), so "older than" is a
// modular subtraction from the queue head.
package p_pkg;
  import rv_pkg::*;

  localparam int unsigned ROB_DEPTH  = 64;
  localparam int unsigned AREGS      = 64;  // x0 to x31, then f0 to f31
  localparam int unsigned PREGS      = 128;
  localparam int unsigned FREE_DEPTH = PREGS - AREGS;  // power of two
  localparam int unsigned LQ_DEPTH   = 16;
  localparam int unsigned SQ_DEPTH   = 16;
  localparam int unsigned CKPTS      = 16;  // unresolved or uncommitted branches
  localparam int unsigned IQ_INT     = 24;
  localparam int unsigned IQ_MEM     = 16;
  localparam int unsigned IQ_FP      = 16;
  localparam int unsigned BLKQ_DEPTH = 8;   // fetched blocks that are not cut yet
  localparam int unsigned IBUF_DEPTH = 8;
  localparam int unsigned UOPQ_DEPTH = 8;
  localparam int unsigned RAS_DEPTH  = 16;
  localparam int unsigned BTB_DEPTH  = 512;
  localparam int unsigned ITLB_DEPTH = 16;
  localparam int unsigned DTLB_DEPTH = 32;
  localparam int unsigned GHR_W      = 12;  // the PHT has 2**GHR_W counters

  typedef logic [$clog2(ROB_DEPTH):0]    rob_id_t;
  typedef logic [$clog2(LQ_DEPTH):0]     lq_id_t;
  typedef logic [$clog2(SQ_DEPTH):0]     sq_id_t;
  typedef logic [$clog2(CKPTS):0]        ck_id_t;
  typedef logic [$clog2(AREGS)-1:0]      areg_t;
  typedef logic [$clog2(PREGS)-1:0]      preg_t;  // p0 is always zero (x0)
  typedef logic [$clog2(RAS_DEPTH)-1:0]  ras_ptr_t;
  typedef logic [GHR_W-1:0]              ghr_t;

  // Fetched block of 8 bytes. Its parcels (2 bytes each) `first` to `last` are
  // on the predicted path.
  typedef struct packed {
    logic [63:3] block;
    logic [63:0] data;
    logic        err;
    logic        page_fault;  // kind of the error
    logic [1:0]  first;
    logic [1:0]  last;
    logic        taken;       // a jump that ends with parcel `last` is predicted
    logic [63:1] target;
    ghr_t        ghr;         // history before this block
    logic [1:0]  ctr;         // direction counter read for this block
  } block_t;

  // Instruction with the prediction that was made for it.
  typedef struct packed {
    logic [63:0] pc;
    logic [31:0] instr;       // as fetched; the upper half is 0 if compressed
    logic        rvc;
    logic        refetch;     // not an instruction: fetch again from here
    logic        err;
    logic        err_second;  // the error is in the second half
    logic        page_fault;  // kind of the error
    logic        pred_taken;
    logic [63:0] pred_target;
    ghr_t        ghr;         // of the block with the last parcel
    logic [1:0]  ctr;
  } finstr_t;

  typedef struct packed {
    logic [63:0] pc;
    logic [31:0] instr;  // expanded, except if it is illegal
    logic        rvc;    // was compressed
    logic [15:0] raw;    // the compressed instruction
    logic        fetch_err;
    logic        err_second;
    logic        page_fault;
    dec_t        dec;
    logic [63:0] pred_next;
    ghr_t        ghr;
    logic [1:0]  ctr;
    ras_ptr_t    ras_ptr;  // stack pointer after this instruction
  } uop_t;

  // What the issue queue needs to schedule an instruction.
  typedef struct packed {
    rob_id_t rob;
    preg_t   ps1;
    preg_t   ps2;
    preg_t   ps3;
    logic    rdy1;
    logic    rdy2;
    logic    rdy3;
    preg_t   pdst;
    logic    rd_we;
    logic    port0_only;
    logic    late;  // multiply or divide: port 1 only, result not after one cycle
    logic    div;   // needs the divider of its unit
  } iq_tag_t;

  typedef struct packed {
    ck_id_t ck;
    uop_t   u;
  } int_op_t;

  typedef struct packed {
    logic [31:0] instr;
    logic [2:0]  rm;  // resolved rounding mode
  } fp_op_t;

  typedef struct packed {
    logic [11:0] imm;
    logic [2:0]  funct3;
    logic        load;    // both are set for SC and AMOs
    logic        store;
    logic        atomic;
    logic        fp;      // load to a floating-point register
    logic [4:0]  funct5;  // of atomics
    lq_id_t      lq;   // loads: own entry
    sq_id_t      sq;   // stores: own entry; loads: first younger store
  } mem_op_t;

  typedef struct packed {
    logic [63:0] pc;
    logic [31:0] instr;
    logic        rvc;
    logic        rd_we;
    logic        rd_f;
    logic        fp;      // has exception flags
    preg_t       pdst;
    preg_t       pold;
    logic        ck;
    logic        load;
    logic        store;
    logic        mret;
    logic        sret;
    logic        fence_i;
    logic        resync;  // refetch everything after it
  } rob_ent_t;

  typedef struct packed {
    logic        valid;
    rob_id_t     rob;
    logic        intr;
    logic [3:0]  cause;
    logic [63:0] tval;
  } exc_t;

  // Squash everything (all), or everything younger than instruction `rob`.
  typedef struct packed {
    logic    valid;
    logic    all;
    rob_id_t rob;
    ck_id_t  ck;
  } flush_t;

  // Predictor update
  typedef struct packed {
    logic        valid;
    logic        cond;
    logic        taken;
    logic [63:1] pc;  // of the last parcel of the instruction
    logic [63:1] target;
    ghr_t        ghr;
    logic [1:0]  ctr;
  } train_t;

  function automatic logic younger(input rob_id_t a, input rob_id_t b, input rob_id_t head);
    return rob_id_t'(a - head) > rob_id_t'(b - head);
  endfunction

  /* verilator lint_off UNUSEDSIGNAL */  // f.ck is not needed here
  function automatic logic killed(input flush_t f, input rob_id_t id, input rob_id_t head);
    return f.valid && (f.all || younger(id, f.rob, head));
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
endpackage
