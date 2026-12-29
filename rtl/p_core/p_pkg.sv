// P-core sizes and the types passed between its modules.
//
// Queue ids carry one extra top bit (the wrap bit), so "older than" is a
// modular subtraction from the queue head.
package p_pkg;
  import rv_pkg::*;

  localparam int unsigned DW         = 6;   // instructions decoded, renamed and committed per cycle
  localparam int unsigned FETCH_W    = 16;  // parcels (2 bytes) in a fetched block, 4 to 16
  localparam int unsigned IPORTS     = 6;   // integer issue ports, 4 or 6: each queue has two
  localparam int unsigned IQS        = IPORTS / 2;
  localparam int unsigned BPORTS     = 2;   // of these, for branches: ports 0 and 3
  localparam int unsigned FPORTS     = 1;   // floating-point issue ports
  localparam int unsigned LPORTS     = 2;   // loads per cycle; one more port takes stores
  localparam int unsigned WAKES      = IPORTS + LPORTS + FPORTS;
  localparam int unsigned ROB_DEPTH  = 128;
  localparam int unsigned AREGS      = 64;  // x0 to x31, then f0 to f31
  localparam int unsigned PREGS      = 192;
  localparam int unsigned FREE_DEPTH = PREGS - AREGS;  // power of two
  localparam int unsigned LQ_DEPTH   = 32;
  localparam int unsigned SQ_DEPTH   = 32;
  localparam int unsigned WAIT_DEPTH = 256;  // loads that went too early before, power of two
  localparam int unsigned WAIT_AGE   = 17;   // log2 of the cycles until they are forgotten
  localparam int unsigned CKPTS      = 16;  // unresolved or uncommitted branches
  localparam int unsigned IQ_INT     = 20;  // each of these queues
  localparam int unsigned IQ_MEM     = 32;
  localparam int unsigned IQ_FP      = 16;
  localparam int unsigned BLKQ_DEPTH = 4;   // fetched blocks that are not cut yet
  localparam int unsigned IBUF_DEPTH = 32;
  localparam int unsigned IBUF_BLKS  = 8;   // blocks that these come from, power of two
  localparam int unsigned UOPQ_DEPTH = 16;
  localparam int unsigned RAS_DEPTH  = 16;
  localparam int unsigned BTB_SETS   = 256;
  localparam int unsigned BTB_WAYS   = 4;    // known jumps in a block
  localparam int unsigned BIM_DEPTH  = 256;  // blocks with a counter for each parcel
  localparam int unsigned TAGE_N     = 5;   // each with twice the history of the one before
  localparam int unsigned TAGE_DEPTH = 512;
  localparam int unsigned TAGE_TAG   = 8;
  localparam int unsigned ITLB_DEPTH = 16;
  localparam int unsigned DTLB_DEPTH = 32;
  localparam int unsigned GHR_W      = 64;  // branch history

  typedef logic [$clog2(ROB_DEPTH):0]    rob_id_t;
  typedef logic [$clog2(LQ_DEPTH):0]     lq_id_t;
  typedef logic [$clog2(SQ_DEPTH):0]     sq_id_t;
  typedef logic [$clog2(CKPTS):0]        ck_id_t;
  typedef logic [$clog2(AREGS)-1:0]      areg_t;
  typedef logic [$clog2(PREGS)-1:0]      preg_t;  // p0 is always zero (x0)
  typedef logic [$clog2(RAS_DEPTH)-1:0]  ras_ptr_t;
  typedef logic [GHR_W-1:0]              ghr_t;

  localparam int unsigned BLK = $clog2(FETCH_W) + 1;  // lowest address bit of a block
  typedef logic [BLK-2:0] slot_t;  // parcel in a block
  typedef logic [$clog2(BTB_WAYS)-1:0] way_t;

  typedef enum logic [1:0] {BR_COND, BR_JUMP, BR_CALL, BR_RET} br_kind_e;

  typedef logic [$clog2(TAGE_N)-1:0] tage_t;

  // Direction prediction and where it came from
  typedef struct packed {
    logic       has_tag; // from tagged table `prov`, else from the plain counters
    tage_t      prov;
    logic [2:0] ctr;     // signed if has_tag, else two bits unsigned
    logic       alt;     // what the next best table says
  } dir_t;

  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic dir_taken(input dir_t d);
    return d.has_tag ? !d.ctr[2] : d.ctr[1];
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // Known jump in a block
  typedef struct packed {
    logic       hit;
    br_kind_e   kind;
    slot_t      slot;  // its last parcel
    dir_t       dir;
  } bway_t;

  // State of the predictor before a block, and what it knew about the block
  typedef struct packed {
    ghr_t              ghr;
    ras_ptr_t          ras;
    logic [TAGE_N-1:0] useful;  // of the entries that were read
    way_t              victim;
    bway_t [BTB_WAYS-1:0] way;
  } bpred_t;

  // The same for one instruction
  typedef struct packed {
    ghr_t              ghr;      // before its block
    ras_ptr_t          ras;
    logic [TAGE_N-1:0] useful;
    logic              known;
    way_t              way;      // where it is, or should go, in the BTB
    logic [$clog2(BTB_WAYS):0] earlier;  // known branches before it in the block
    dir_t              dir;
  } binfo_t;

  // History right before an instruction
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic ghr_t ghr_at(input binfo_t b);
    return b.ghr << b.earlier;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  // Where fetch has to go on, and the predictor state there
  typedef struct packed {
    logic [63:0] pc;
    logic        restore;  // the rest is valid
    ghr_t        ghr;
    ras_ptr_t    ras;
    logic        call;     // write `link` to entry `ras`
    logic [63:1] link;
    logic        nopred;   // no prediction for the first block
  } redirect_t;

  // Fetched block. Its parcels (2 bytes each) `first` to `last` are
  // on the predicted path.
  typedef struct packed {
    logic [63:BLK] block;
    logic [FETCH_W-1:0][15:0] data;
    logic        err;
    logic        page_fault;  // kind of the error
    slot_t       first;
    slot_t       last;
    logic        taken;       // a jump that ends with parcel `last` is predicted
    logic [63:1] target;
    bpred_t      bp;
  } block_t;

  // What the instructions of a block have in common
  typedef struct packed {
    logic [63:BLK]     block;
    logic [63:BLK]     before_;     // the block before it
    logic [63:1]       target;
    ghr_t              ghr;
    ras_ptr_t          ras;
    logic [TAGE_N-1:0] useful;
  } finfo_t;

  // The rest of finstr_t: what is different for each instruction. One with
  // `carry` starts in the block before.
  typedef struct packed {
    logic [$clog2(IBUF_BLKS)-1:0] blk;
    logic        carry;
    slot_t       at;          // its first parcel
    logic [31:0] instr;
    logic        rvc;
    logic [15:0] raw;
    logic        refetch;
    logic        err;
    logic        err_second;
    logic        page_fault;
    logic        pred_taken;
    logic        known;
    way_t        way;
    logic [$clog2(BTB_WAYS):0] earlier;
    dir_t        dir;
  } fitem_t;

  // Instruction with the prediction that was made for it.
  typedef struct packed {
    logic [63:0] pc;
    logic [31:0] instr;       // expanded, except if it is illegal
    logic        rvc;         // was compressed
    logic [15:0] raw;         // the compressed instruction
    logic        refetch;     // not an instruction: fetch again from here
    logic        err;
    logic        err_second;  // the error is in the second half
    logic        page_fault;  // kind of the error
    logic        pred_taken;
    logic [63:0] pred_target;
    binfo_t      bp;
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
  } uop_t;

  typedef struct packed {
    uop_t   u;
    binfo_t bp;
  } dop_t;  // decoded, before dispatch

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
    logic    branch;  // only on ports for branches, or a CSR instruction, which runs alone
    logic    late;  // multiply or divide: port 1 only, result not after one cycle; or a plain store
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
    logic        rl;      // of atomics: after all earlier stores
    logic        fp;      // load to a floating-point register
    logic [4:0]  funct5;  // of atomics
    lq_id_t      lq;   // loads: own entry
    sq_id_t      sq;   // stores: own entry; loads: first younger store
    logic        wait_;  // loads: not before the addresses of all older stores are known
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
    logic        load;
    logic        store;
    logic        mret;
    logic        sret;
    logic        fence_i;
    logic        fence_w; // commits when all earlier stores have taken effect
    logic        resync;  // refetch everything after it
  } rob_ent_t;

  typedef struct packed {
    logic        valid;
    rob_id_t     rob;
    logic        replay;  // not a trap: run it again, a load was too early
    logic        intr;
    logic [3:0]  cause;   // of a replay: 1 if only a probe is the reason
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
    br_kind_e    kind;
    logic        taken;
    logic        miss;  // the prediction was wrong
    logic [63:1] pc;    // of the last parcel of the instruction
    logic [63:1] target;
    binfo_t      bp;
  } train_t;

  function automatic logic is_link(input logic [4:0] r);
    return r == 5'd1 || r == 5'd5;
  endfunction

  // Kind of a JAL or JALR
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic br_kind_e jump_kind(input logic [31:0] instr);
    if (is_link(instr[11:7])) return BR_CALL;
    return !instr[3] && is_link(instr[19:15]) ? BR_RET : BR_JUMP;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */

  function automatic logic younger(input rob_id_t a, input rob_id_t b, input rob_id_t head);
    return rob_id_t'(a - head) > rob_id_t'(b - head);
  endfunction

  /* verilator lint_off UNUSEDSIGNAL */  // f.ck is not needed here
  function automatic logic killed(input flush_t f, input rob_id_t id, input rob_id_t head);
    return f.valid && (f.all || younger(id, f.rob, head));
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
endpackage
