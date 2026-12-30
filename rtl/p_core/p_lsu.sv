// Load and store queues.
//
// Loads run out of order. They do not wait for the addresses of older stores,
// except for those that went too early before (`wait_`). A store that gets its
// address looks for younger loads that already have a result from the same bytes.
// The oldest of them is reported (`early`) and runs again, with all that follows it.
// A load takes its data from the youngest older store that overlaps it if that
// store covers it fully, and otherwise waits until that store has gone to the cache. Addresses and
// data of stores arrive separately: the store queue watches for the data
// register itself and reads it as soon as it is ready. Stores leave
// the queue in order after they commit.
//
// LP loads can go at the same time, and a store besides them. A load takes two cycles. In the first it is sent to the cache; a load whose
// address was just computed goes at once, before anybody knows whether that
// address is allowed or even translated. In the second cycle the cache answers
// while the store queue is searched. If there is no result after all, because
// of a miss, a store that is not ready, or a bad address, the dependents are
// told so, and the load steps aside until it can be sent again. Loads that wait
// in the queue are picked one cycle ahead. The oldest of them gets the last port,
// so that a single one leaves the first port to a load that just got its address.
//
// A load that crosses an 8-byte boundary runs as two reads, and only as the
// oldest instruction with no older store pending, on the last port. A crossing
// store is written in two parts.
//
// Atomics and loads from devices run like crossing loads: as the oldest
// instruction, with all older stores gone. The memory system does the atomics;
// they never use the data cache. SC and AMOs also own a store queue entry, for the
// operand. When the answer is there, the entry becomes known to younger loads, without
// strobes, so that it writes nothing. The reservation of an LR is kept here. A
// probe for its line or an SC ends it, and an SC without one fails at once.
//
// To the other cores, loads seem to run in program order. A load that ran early
// has the right value as long as its line does not change before it commits. A probe
// says that the line is about to change. Then the load runs again, with all that
// follows it, like one that was too early for a store. The oldest instruction is
// safe: everything before it is done, so its load can count as done right now.
module p_lsu
  import p_pkg::*;
#(
    parameter int unsigned FILLS = 5,  // what a missing load can wait for
    localparam int unsigned FillW = $clog2(FILLS),
    localparam int unsigned LP    = LPORTS
) (
    input  logic         clk,
    input  logic         rst_n,
    input  flush_t       flush,
    input  lq_id_t       flush_lq,
    input  sq_id_t       flush_sq,
    input  rob_id_t      rob_head,

    // Dispatch reserves entries in program order
    output logic         room,  // space for DW loads and DW stores
    output lq_id_t       lq_tail,
    output sq_id_t       sq_tail,
    input  logic [DW-1:0] disp_load,
    input  logic [DW-1:0] disp_store,
    output logic         early,       // this load has to run again
    output rob_id_t      early_rob,
    output logic         early_probe, // only because of a probe
    input  logic         prb_take,    // the cache drops this line; next cycle's reads miss
    input  logic [63:6]  prb_line,
    output logic         no_commit,   // loads that a probe has hit are just being reported
    input  preg_t [DW-1:0] disp_ps2,   // store data
    input  logic [DW-1:0] disp_rdy2,
    input  rob_id_t [DW-1:0] disp_rob,

    input  logic [WAKES-1:0] wake_valid,
    input  preg_t [WAKES-1:0] wake_preg,

    // Store data: read from the register file in the cycle after the pick
    output preg_t        sd_preg,
    input  logic [63:0]  sd_data,
    output logic         sd_done,    // completes a store that has its address
    output rob_id_t      sd_done_rob,

    // Computed address of a load or atomic. `agu_try` says early that a load may be there, and only
    // the lowest 12 bits of the address are early too.
    input  logic [LP-1:0]    agu_try,
    input  logic [LP-1:0]    agu_valid,
    input  mem_op_t [LP-1:0] agu_op,
    input  logic [LP-1:0]    agu_fault,  // the instruction will trap
    input  logic [LP-1:0]    agu_io,     // device register: uncached, never speculative
    input  logic [LP-1:0][63:0] agu_addr,   // physical
    input  logic [LP-1:0][63:3] agu_word2,  // the word after it, maybe in another page
    input  rob_id_t [LP-1:0] agu_rob,
    input  preg_t [LP-1:0]   agu_pdst,
    input  logic [LP-1:0]    agu_rd_we,
    // Address of a plain store
    input  logic         sta_try,
    input  logic         sta_valid,
    input  mem_op_t      sta_op,
    input  logic [63:0]  sta_addr,
    input  logic [63:3]  sta_word2,
    output logic         sta_has_data,  // the store has its data already

    input  logic [$clog2(DW+1)-1:0] cmt_loads,   // number committing this cycle
    input  logic [$clog2(DW+1)-1:0] cmt_stores,
    output logic         sq_empty,
    output logic         st_none,     // no committed store is left in the queue

    // Wakes up the dependents of a load, two cycles before its result if it is
    // sent to the cache now. `cancel` follows if it misses.
    output logic [LP-1:0]  wake,
    output preg_t [LP-1:0] wake_pdst,
    output logic [LP-1:0]  cancel,
    output preg_t [LP-1:0] cancel_pdst,
    // Load results
    output logic [LP-1:0]    wb_valid,
    output logic [LP-1:0]    wb_we,
    output preg_t [LP-1:0]   wb_pdst,
    output rob_id_t [LP-1:0] wb_rob,
    output logic [LP-1:0][63:0] wb_data,

    output logic [LP-1:0]       rd_valid,
    input  logic [LP-1:0]       rd_ready,
    output logic                rd_unc,      // uncached, on the last port
    output logic                rd_atomic,   // the same, for atomics
    output logic                rd_rl,
    output logic [4:0]          rd_funct5,
    output logic [7:0]          rd_strb,
    output logic                rd_oldest,
    output logic [LP-1:0][63:3] rd_addr,
    output logic [LP-1:0]       rsp_kill,    // the read must not fetch a line
    input  logic [LP-1:0]       rsp_hit,     // one cycle after the read
    input  logic [LP-1:0][63:0] rsp_rdata,
    input  logic [LP-1:0]       rsp_wait,    // a miss: wait for this fill
    input  logic [LP-1:0][FillW-1:0] rsp_id,
    input  logic [FILLS-1:0]    fill,
    output logic         wr_valid,
    input  logic         wr_ready,
    output logic [63:3]  wr_addr,
    output logic [63:0]  wr_data,
    output logic [ 7:0]  wr_strb
);
  localparam int unsigned LqW = $clog2(LQ_DEPTH);
  localparam int unsigned SqW = $clog2(SQ_DEPTH);

  typedef struct packed {
    logic [63:0] addr;
    logic [7:0]  mask;   // bytes in the first 8-byte word
    logic        split;
    logic [63:3] word2;  // where the second half of a split load is
    logic [2:0]  funct3;
    logic        atomic;
    logic        rl;
    logic        fp;
    logic [4:0]  funct5;
    logic        io;
    sq_id_t      sq;
    rob_id_t     rob;
    preg_t       pdst;
    logic        rd_we;
    logic        wait_;
  } lq_ent_t;

  typedef struct packed {
    logic [63:3] word;
    logic [63:3] word2;
    logic [2:0]  offset;
    logic [15:0] strb;  // lower half for `word`, upper half for `word2`
  } sq_ent_t;

  typedef struct packed {
    logic       ok;      // the address is good
    logic       part;    // first half of a crossing load
    logic       second;
    logic       sc;
    logic       sc_bad;  // there is no reservation: fails without a request
    logic       amo;
    logic       lr;
    logic       fp;
    logic [2:0] funct3;
    logic [63:0] addr;
    logic [7:0] mask;
    logic [SQ_DEPTH-1:0] older;  // store queue entries to search
    logic [SQ_DEPTH-1:0] upper;  // of these, the part that is younger if it wraps
    logic [$clog2(LQ_DEPTH)-1:0] lq;
    rob_id_t    rob;
    preg_t      pdst;
    logic       rd_we;
  } rsp_ent_t;

  lq_ent_t lq[LQ_DEPTH];
  sq_ent_t sq[SQ_DEPTH];
  logic [LQ_DEPTH-1:0] lq_known, lq_done;
  logic [SQ_DEPTH-1:0] sq_known;
  logic [63:0] sq_data[SQ_DEPTH];  // as in the register
  lq_id_t lq_head, lq_count;
  sq_id_t sq_head, sq_cmt, sq_count, cmt_n;

  assign lq_count = lq_tail - lq_head;
  assign sq_count = sq_tail - sq_head;
  assign room     = lq_count <= lq_id_t'(LQ_DEPTH - DW) && sq_count <= sq_id_t'(SQ_DEPTH - DW);
  assign sq_empty = sq_count == '0;
  assign st_none  = sq_head == sq_cmt;
  assign cmt_n    = sq_cmt + sq_id_t'(cmt_stores);

  // ----------------------------------------------------------- address arrival
  logic [LP-1:0][15:0] agu_strb;
  logic [15:0] sta_strb;
  lq_ent_t [LP-1:0] agu_ent;
  function automatic logic [15:0] strobes(input logic [1:0] size, input logic [2:0] offset);
    case (size)
      2'd0: strobes = 16'h01;
      2'd1: strobes = 16'h03;
      2'd2: strobes = 16'h0f;
      default: strobes = 16'hff;
    endcase
    strobes = strobes << offset;
  endfunction
  assign sta_strb = strobes(sta_op.funct3[1:0], sta_addr[2:0]);

  always_ff @(posedge clk) begin
    for (int p = 0; p < LP; p++) begin
      if (agu_valid[p] && agu_op[p].store)
        sq[agu_op[p].sq[SqW-1:0]] <= {agu_addr[p][63:3], agu_word2[p], agu_addr[p][2:0], agu_strb[p]};
      if (agu_valid[p] && agu_op[p].load) lq[agu_op[p].lq[LqW-1:0]] <= agu_ent[p];
    end
    if (sta_valid) sq[sta_op.sq[SqW-1:0]] <= {sta_addr[63:3], sta_word2, sta_addr[2:0], sta_strb};
    if (sd_valid) sq_data[sd_id] <= sd_data;
    // The atomic's own entry is at the head of the queue by now.
    if (at_done) sq[sq_head[SqW-1:0]].strb <= '0;
  end
  always_comb begin
    for (int p = 0; p < LP; p++) begin
      agu_strb[p] = strobes(agu_op[p].funct3[1:0], agu_addr[p][2:0]);
      agu_ent[p]  = {agu_addr[p], agu_strb[p][7:0], agu_strb[p][15:8] != '0, agu_word2[p], agu_op[p].funct3,
                     agu_op[p].atomic, agu_op[p].rl, agu_op[p].fp, agu_op[p].funct5, agu_io[p], agu_op[p].sq, agu_rob[p],
                     agu_pdst[p], agu_rd_we[p], agu_op[p].wait_};
    end
  end

  // ---------------------------------------------------------------- store data
  function automatic logic lost(input preg_t r, input logic [LP-1:0] v, input preg_t [LP-1:0] w);
    lost = 1'b0;
    for (int p = 0; p < LP; p++) if (v[p] && w[p] == r) lost = 1'b1;
  endfunction

  preg_t sq_ps2[SQ_DEPTH];
  rob_id_t sq_rob[SQ_DEPTH];
  logic [SQ_DEPTH-1:0] sq_ready, sq_sent, sq_filled;  // register / picked / data
  logic sd_pick, sd_valid;
  logic [SqW-1:0] sd_sel, sd_id, di;
  lq_id_t [DW-1:0] lq_new;  // queue tails before each slot
  sq_id_t [DW-1:0] sq_new;
  lq_id_t lq_tail_n;
  sq_id_t sq_tail_n;
  rob_id_t sd_rob;

  always_comb begin
    sd_pick = 1'b0;
    sd_sel  = '0;
    for (int o = SQ_DEPTH - 1; o >= 0; o--) begin
      di = sq_head[SqW-1:0] + SqW'(o);
      if (sq_id_t'(o) < sq_count && sq_ready[di] && !sq_sent[di]) begin
        sd_pick = 1'b1;
        sd_sel  = di;
      end
    end
    if (flush.valid || lost(sq_ps2[sd_sel], cancel, cancel_pdst)) sd_pick = 1'b0;
  end
  always_comb begin
    lq_tail_n = lq_tail;
    sq_tail_n = sq_tail;
    for (int i = 0; i < DW; i++) begin
      lq_new[i] = lq_tail_n;
      sq_new[i] = sq_tail_n;
      lq_tail_n = lq_tail_n + lq_id_t'(disp_load[i]);
      sq_tail_n = sq_tail_n + sq_id_t'(disp_store[i]);
    end
  end
  assign sd_done      = sd_valid && sq_known[sd_id] && !killed(flush, sd_rob, rob_head);
  assign sd_done_rob  = sd_rob;
  assign sta_has_data = sq_filled[sta_op.sq[SqW-1:0]] || (sd_valid && sd_id == sta_op.sq[SqW-1:0]);

  always_ff @(posedge clk) begin
    sd_id   <= sd_sel;
    sd_preg <= sq_ps2[sd_sel];
    sd_rob  <= sq_rob[sd_sel];
    for (int i = 0; i < DW; i++) begin
      if (disp_store[i]) begin
        sq_ps2[sq_new[i][SqW-1:0]] <= disp_ps2[i];
        sq_rob[sq_new[i][SqW-1:0]] <= disp_rob[i];
      end
    end
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      sq_ready  <= '0;
      sq_sent   <= '0;
      sq_filled <= '0;
      sd_valid  <= 1'b0;
    end else begin
      sd_valid <= sd_pick;
      if (sd_pick) sq_sent[sd_sel] <= 1'b1;
      if (sd_valid) sq_filled[sd_id] <= 1'b1;
      for (int i = 0; i < SQ_DEPTH; i++) begin
        for (int w = 0; w < WAKES; w++) if (wake_valid[w] && wake_preg[w] == sq_ps2[i]) sq_ready[i] <= 1'b1;
        if (lost(sq_ps2[i], cancel, cancel_pdst)) sq_ready[i] <= 1'b0;
      end
      for (int k = 0; k < DW; k++) begin
        if (disp_store[k]) begin
          sq_ready[sq_new[k][SqW-1:0]]  <= disp_rdy2[k];
          sq_sent[sq_new[k][SqW-1:0]]   <= 1'b0;
          sq_filled[sq_new[k][SqW-1:0]] <= 1'b0;
        end
      end
    end
  end

  // ------------------------------------------------------------ load selection
  // A load that cannot go on because of a store steps aside until that store
  // has its data (or is written, if it does not cover the load). After a miss
  // it waits for a fill.
  logic [LQ_DEPTH-1:0] lq_blocked, lq_for_data, lq_for_fill;
  logic [LQ_DEPTH-1:0][SqW-1:0] lq_blocker;
  logic [LQ_DEPTH-1:0][FillW-1:0] lq_fill;
  logic [LP-1:0] sel_valid, pick_valid, direct, ld_valid;
  logic [LP-1:0][LqW-1:0] sel, pick_id, ld_id;
  logic [LqW-1:0] li;
  sq_id_t known_n, known_n_next;  // leading stores with an address
  sq_id_t [LP-1:0] older_n;       // older stores
  lq_ent_t [LP-1:0] pick, ld;

  // known_end: up to here all stores have an address. It is found one cycle
  // ahead. That is safe: a store keeps its address, and after a flush the
  // value is right again before a new store can be in the queue. The address
  // that arrives now comes late, so both cases are worked out.
  sq_id_t known_end;
  sq_id_t [1:0] known_cnt;
  logic [1:0][SQ_DEPTH-1:0] known_now;
  logic [SqW-1:0] si;
  always_comb begin
    known_now = {sq_known, sq_known};
    known_now[1][sta_op.sq[SqW-1:0]] = 1'b1;
    for (int k = 0; k < 2; k++) begin
      known_cnt[k] = sq_count;
      for (int o = SQ_DEPTH - 1; o >= 0; o--) begin
        si = sq_head[SqW-1:0] + SqW'(o);
        if (sq_id_t'(o) < sq_count && !known_now[k][si]) known_cnt[k] = sq_id_t'(o);
      end
    end
  end
  assign known_n      = known_end - sq_head;
  // The choice below does not wait for the arriving address: it would come too late.
  assign known_n_next = known_cnt[0];

  // What blocks a load may end right now.
  logic [LQ_DEPTH-1:0] unblock;
  always_comb begin
    for (int i = 0; i < LQ_DEPTH; i++)
      unblock[i] = lq_for_fill[i] ? fill[lq_fill[i]]
                 : lq_for_data[i] ? sd_valid && sd_id == lq_blocker[i]
                 : st_last && sq_head[SqW-1:0] == lq_blocker[i];
  end

  // The two oldest members of a set of loads, by a tree. The queue is a ring, so
  // the entries from the head on are older than those before it.
  typedef struct packed {
    logic [1:0] v;
    logic [1:0][LqW-1:0] id;
  } two_t;
  function automatic two_t join2(input two_t a, input two_t b);  // a is older
    join2.v[0]  = a.v[0] || b.v[0];
    join2.id[0] = a.v[0] ? a.id[0] : b.id[0];
    join2.v[1]  = a.v[1] || (a.v[0] && b.v[0]) || b.v[1];
    join2.id[1] = a.v[1] ? a.id[1] : a.v[0] ? b.id[0] : b.id[1];
  endfunction
  function automatic two_t oldest2(input logic [LQ_DEPTH-1:0] set);
    two_t [LQ_DEPTH-1:0] n;
    for (int i = 0; i < LQ_DEPTH; i++) n[i] = {1'b0, set[i], LqW'(0), LqW'(i)};
    for (int l = LQ_DEPTH / 2; l > 0; l = l / 2) for (int i = 0; i < l; i++) n[i] = join2(n[2*i], n[2*i+1]);
    return n[0];
  endfunction

  // No load goes early while there is an atomic: its store is final only late.
  logic [SQ_DEPTH-1:0] sq_amo;
  logic amo_pend;
  logic [SqW-1:0] ai;
  always_comb begin
    amo_pend = 1'b0;
    for (int o = 0; o < SQ_DEPTH; o++) begin
      ai = sq_head[SqW-1:0] + SqW'(o);
      if (sq_id_t'(o) < sq_count && sq_amo[ai]) amo_pend = 1'b1;
    end
  end

  // Pick loads for the next cycle: the oldest that can go on, but not those
  // that are being sent now.
  logic sent_now;
  logic [LQ_DEPTH-1:0] can_go, from_head;
  two_t two;
  always_comb begin
    for (int i = 0; i < LQ_DEPTH; i++) begin
      li       = LqW'(i) - lq_head[LqW-1:0];
      sent_now = 1'b0;
      for (int p = 0; p < LP; p++) if (pick_valid[p] && pick_id[p] == LqW'(i)) sent_now = 1'b1;
      from_head[i] = LqW'(i) >= lq_head[LqW-1:0];
      can_go[i] = {1'b0, li} < lq_count && lq_known[i] && !lq_done[i] && (!lq_blocked[i] || unblock[i]) && !sent_now
               && !(lq[i].atomic && lq[i].funct5 != 5'b00010 && !sq_filled[sq_head[SqW-1:0]])
               && (lq[i].split || lq[i].atomic || lq[i].io ? lq[i].rob == rob_head && lq[i].sq == sq_head
                                : sq_id_t'(lq[i].sq - sq_head) <= known_n_next || (!lq[i].wait_ && !amo_pend));
    end
    two       = join2(oldest2(can_go & from_head), oldest2(can_go & ~from_head));
    sel_valid = {two.v[0], two.v[1]};
    sel       = {two.id[0], two.id[1]};
  end
  always_ff @(posedge clk) begin
    pick_id <= sel;
    for (int p = 0; p < LP; p++) pick[p] <= lq[sel[p]];
  end

  // The address of the last older store may arrive in the same cycle. The load
  // is sent before it is certain that it does, and has no result if not.
  logic [LP-1:0] known_all, known_with, stores_ok, go_early;
  always_comb begin
    for (int p = 0; p < LP; p++) begin
      known_all[p]  = sq_id_t'(agu_op[p].sq - sq_head) <= known_n;
      known_with[p] = sta_try && sta_op.sq == known_end && agu_op[p].sq == known_end + 1'b1;
      go_early[p]   = !agu_op[p].wait_ && !amo_pend;
      stores_ok[p]  = known_all[p] || sta_valid || go_early[p];
      direct[p]     = agu_try[p] && !pick_valid[p] && !agu_op[p].atomic && !agu_ent[p].split
                   && (known_all[p] || known_with[p] || go_early[p]);
      ld_valid[p]   = pick_valid[p] || direct[p];
      ld_id[p]      = pick_valid[p] ? pick_id[p] : agu_op[p].lq[LqW-1:0];
      ld[p]         = pick_valid[p] ? pick[p] : agu_ent[p];
      older_n[p]    = ld[p].sq - sq_head;
    end
  end

  // -------------------------------------------------------------- cache access
  localparam int unsigned SP = LP - 1;  // the port for loads that go alone
  rsp_ent_t [LP-1:0] re;  // the loads whose results are due now
  logic [LP-1:0] re_valid, re_sent, ld_fire;
  logic is_sc, is_lr, sc_bad, ld_half;
  logic st_pend, st_req, st_fire, st_half, st_split, st_last, st_gone;
  logic [SqW-1:0] st_gone_id;  // the entry that was written in the last cycle
  sq_ent_t st;
  logic [63:0] st_data;
  logic [LP-1:0][SQ_DEPTH-1:0] ld_older, ld_upper;
  logic [SqW-1:0] oi;

  // A read that the cache does not accept counts as a miss: this is known too
  // late to stop the wake-up.
  assign is_sc   = ld[SP].atomic && ld[SP].funct5 == 5'b00011;
  assign is_lr   = ld[SP].atomic && ld[SP].funct5 == 5'b00010;
  assign sc_bad  = is_sc && !at_sent && !resv_hit;
  assign ld_fire = ld_valid & {LP{!flush.valid}};
  always_comb begin
    for (int p = 0; p < LP; p++) begin
      rd_valid[p] = ld_fire[p] && !(p == SP && sc_bad);
      rd_addr[p]  = p == SP && ld[p].split && ld_half ? ld[p].word2 : ld[p].addr[63:3];
      for (int i = 0; i < SQ_DEPTH; i++) begin
        oi             = SqW'(i) - sq_head[SqW-1:0];
        ld_older[p][i] = {1'b0, oi} < older_n[p];
        ld_upper[p][i] = SqW'(i) < ld[p].sq[SqW-1:0];
      end
    end
  end
  assign rd_unc    = pick_valid[SP] && (pick[SP].io || pick[SP].atomic);
  assign rd_atomic = pick[SP].atomic;
  assign rd_rl     = pick[SP].rl;
  assign rd_funct5 = pick[SP].funct5;
  assign rd_strb   = pick[SP].mask;
  assign rd_oldest = pick_valid[SP] && pick[SP].rob == rob_head && pick[SP].sq == sq_head;

  assign st       = sq[sq_head[SqW-1:0]];
  assign st_data  = sq_data[sq_head[SqW-1:0]];
  assign st_pend  = sq_head != sq_cmt;
  assign st_req   = st_pend && st.strb != '0;
  assign st_fire  = st_req && wr_ready;
  assign st_split = st.strb[15:8] != '0;
  assign st_last  = (st_fire && (!st_split || st_half)) || (st_pend && st.strb == '0);

  assign wr_valid = st_req;
  always_comb begin
    for (int b = 0; b < 8; b++) wr_data[8*b+:8] = st_data[8*(3'(b)-st.offset)+:8];
  end
  assign wr_strb = st_half ? st.strb[15:8] : st.strb[7:0];
  assign wr_addr = st_half ? st.word2 : st.word;

  // ------------------------------------------------------- loads that were early
  // The addresses are compared one cycle after the store got its address, just
  // before the store can commit.
  logic [LQ_DEPTH-1:0] lq_ran, chk;  // sent, and not without a result / to compare
  logic [63:3] chk_word, chk_word2;
  logic [15:0] chk_strb;
  logic [LQ_DEPTH-1:0] hit;  // of these, loads of the same bytes
  two_t hits;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) chk <= '0;
    else begin
      for (int i = 0; i < LQ_DEPTH; i++)
        chk[i] <= sta_valid && lq_known[i] && lq_ran[i] && !killed(flush, lq[i].rob, rob_head)
               && lq_id_t'({1'b0, LqW'(i) - lq_head[LqW-1:0]}) < lq_count
               && sq_id_t'(lq[i].sq - sq_head) > sq_id_t'(sta_op.sq - sq_head);
    end
  end
  always_ff @(posedge clk) {chk_word, chk_word2, chk_strb} <= {sta_addr[63:3], sta_word2, sta_strb};
  always_comb begin
    for (int i = 0; i < LQ_DEPTH; i++)
      hit[i] = chk[i] && ((chk_word == lq[i].addr[63:3] && (chk_strb[7:0] & lq[i].mask) != '0)
                          || (chk_word2 == lq[i].addr[63:3] && (chk_strb[15:8] & lq[i].mask) != '0));
    hits      = join2(oldest2((hit | prb_hit) & from_head), oldest2((hit | prb_hit) & ~from_head));
    early_rob = lq[hits.id[0]].rob;
    early     = hits.v[0] && !killed(flush, early_rob, rob_head);
    early_probe = !hit[hits.id[0]];
  end

  // ----------------------------------------------- loads that a probe comes for
  // Cycle 0, prb_take: the last one in which a load can get a value from the line.
  // Cycle 1: compare the addresses. What commits now had its value, and those of all
  //          loads before it, already before the line went.
  // Cycle 2: report the oldest. Nothing commits, so it is still there in the next cycle.
  logic [LQ_DEPTH-1:0] prb_chk, prb_same, prb_old, prb_hit, in_use;
  logic [63:6] prb_line_q;
  always_ff @(posedge clk) prb_line_q <= prb_line;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      prb_chk   <= '0;
      prb_old   <= '0;
      no_commit <= 1'b0;
    end else begin
      for (int i = 0; i < LQ_DEPTH; i++) begin
        prb_chk[i] <= prb_take && lq_known[i] && lq_ran[i] && in_use[i] && !killed(flush, lq[i].rob, rob_head);
        prb_old[i] <= prb_same[i] && !killed(flush, lq[i].rob, rob_head);
      end
      no_commit <= prb_same != '0;
    end
  end
  always_comb begin
    for (int i = 0; i < LQ_DEPTH; i++) begin
      in_use[i]   = lq_id_t'({1'b0, LqW'(i) - lq_head[LqW-1:0]}) < lq_count;
      prb_same[i] = prb_chk[i] && lq[i].addr[63:6] == prb_line_q;
      prb_hit[i]  = prb_old[i] && in_use[i] && lq[i].rob != rob_head;
    end
  end

  // ------------------------------------------------------------- store search
  // A store that goes to the cache together with a load is still found here.
  typedef struct packed {
    logic any;
    logic covers;
    logic filled;
    logic [SqW-1:0] id;
  } young_t;
  // The last member of a set of stores, by a tree
  function automatic young_t youngest(input logic [SQ_DEPTH-1:0] set, input logic [SQ_DEPTH-1:0] covers,
                                      input logic [SQ_DEPTH-1:0] filled);
    young_t [SQ_DEPTH-1:0] n;
    for (int i = 0; i < SQ_DEPTH; i++) n[i] = {set[i], covers[i], filled[i], SqW'(i)};
    for (int l = SQ_DEPTH / 2; l > 0; l = l / 2)
      for (int i = 0; i < l; i++) n[i] = n[2*i+1].any ? n[2*i+1] : n[2*i];
    return {n[0]};
  endfunction

  logic [LP-1:0] conflict, covered, fwd_ok, block;
  logic [LP-1:0][SqW-1:0] fwd_id;
  logic [LP-1:0][63:0] fwd_data;
  for (genvar p = 0; p < LP; p++) begin : g_search
    logic [SQ_DEPTH-1:0] overlap, good;
    young_t yo;
    logic [7:0] ov_lo, ov_hi;
    always_comb begin
      ov_lo = '0;
      ov_hi = '0;
      for (int i = 0; i < SQ_DEPTH; i++) begin
        ov_lo      = sq[i].word == re[p].addr[63:3] ? sq[i].strb[7:0] & re[p].mask : '0;
        ov_hi      = sq[i].word2 == re[p].addr[63:3] ? sq[i].strb[15:8] & re[p].mask : '0;
        overlap[i] = re[p].older[i] && sq_known[i] && (ov_lo | ov_hi) != '0;
        good[i]    = ov_lo == re[p].mask || ov_hi == re[p].mask;
      end
      // The youngest one wins. Seen from the load, the entries below its own
      // position are younger than the ones above it.
      yo = youngest(overlap & re[p].upper, good, sq_filled);
      if (!yo.any) yo = youngest(overlap & ~re[p].upper, good, sq_filled);
    end
    assign fwd_id[p]   = yo.id;
    assign conflict[p] = overlap != '0;
    assign covered[p]  = yo.covers;
    assign fwd_data[p] = sq_data[fwd_id[p]];
    assign fwd_ok[p]   = yo.covers && yo.filled;
    // Not if the event it would wait for happens right now, or just did
    assign block[p]    = re_valid[p] && re[p].ok && conflict[p] && !fwd_ok[p]
                      && (covered[p] ? !(sd_valid && sd_id == fwd_id[p])
                                     : !(st_last && sq_head[SqW-1:0] == fwd_id[p])
                                       && !(st_gone && st_gone_id == fwd_id[p]));
    assign rsp_kill[p] = !re[p].ok || conflict[p];
  end

  // ------------------------------------------------------------------- atomics
  // An atomic is sent once and then comes again for its answer. The reservation is
  // the exact address of the last LR. It starts when the LR is sent, so that no
  // probe is missed, and is of no more use after the SC is sent: from then on the
  // directory of the L2 decides.
  logic resv_valid, resv_hit, at_sent, at_send, at_done;
  logic [63:0] resv_addr;

  assign resv_hit = resv_valid && resv_addr == ld[SP].addr;
  assign at_send  = re_valid[SP] && (re[SP].sc || re[SP].amo || re[SP].lr) && !have[SP] && re_sent[SP] && rsp_wait[SP];
  assign at_done  = re_valid[SP] && (re[SP].sc || re[SP].amo) && have[SP];
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      resv_valid <= 1'b0;
      at_sent    <= 1'b0;
    end else begin
      if (at_send) at_sent <= 1'b1;
      else if (re_valid[SP] && have[SP]) at_sent <= 1'b0;
      if (at_send && re[SP].lr) resv_valid <= 1'b1;
      else if ((at_done && re[SP].sc) || (prb_take && prb_line == resv_addr[63:6])) resv_valid <= 1'b0;
    end
  end
  always_ff @(posedge clk) if (at_send && re[SP].lr) resv_addr <= re[SP].addr;

  // ------------------------------------------------------------------- results
  logic [LP-1:0] have, rsp_live;
  logic [63:0] first;  // first half of a crossing load
  logic [LP-1:0][63:0] raw, res;

  always_comb begin
    for (int p = 0; p < LP; p++) begin
      have[p]     = re[p].ok && (re[p].sc_bad || (conflict[p] ? fwd_ok[p] : rsp_hit[p]));
      rsp_live[p] = re_valid[p] && have[p] && !re[p].part && !killed(flush, re[p].rob, rob_head);
      if (re[p].sc) raw[p] = {63'b0, re[p].sc_bad || rsp_rdata[p][0]};
      else if (conflict[p]) raw[p] = 64'({2{fwd_data[p]}} >> {re[p].addr[2:0] - sq[fwd_id[p]].offset, 3'b000});
      else raw[p] = 64'({rsp_rdata[p], re[p].second ? first : rsp_rdata[p]} >> {re[p].addr[2:0], 3'b000});
      case (re[p].funct3)
        3'd0: res[p] = {{56{raw[p][7]}}, raw[p][7:0]};
        3'd1: res[p] = {{48{raw[p][15]}}, raw[p][15:0]};
        // Single precision fills the upper half with ones.
        3'd2: res[p] = {{32{raw[p][31] || re[p].fp}}, raw[p][31:0]};
        3'd4: res[p] = {56'b0, raw[p][7:0]};
        3'd5: res[p] = {48'b0, raw[p][15:0]};
        3'd6: res[p] = {32'b0, raw[p][31:0]};
        default: res[p] = raw[p];
      endcase
    end
  end

  // Dependents wake up when the last part of a load is sent.
  logic [LP-1:0] spec_q;
  always_comb begin
    for (int p = 0; p < LP; p++) begin
      wake[p]        = ld_fire[p] && ld[p].rd_we && !(ld[p].split && !ld_half);
      wake_pdst[p]   = ld[p].pdst;
      cancel[p]      = spec_q[p] && !have[p];
      cancel_pdst[p] = re[p].pdst;
    end
  end

  always_ff @(posedge clk) begin
    if (re_valid[SP] && have[SP] && re[SP].part) first <= rsp_rdata[SP];
    for (int p = 0; p < LP; p++) begin
      wb_we[p]   <= re[p].rd_we;
      wb_pdst[p] <= re[p].pdst;
      wb_rob[p]  <= re[p].rob;
      wb_data[p] <= res[p];
      re[p] <= {pick_valid[p] || (agu_valid[p] && !agu_fault[p] && !agu_io[p] && stores_ok[p]),
                ld[p].split && !ld_half, ld[p].split && ld_half, p == SP && is_sc, p == SP && sc_bad,
                p == SP && ld[p].atomic && !is_lr && !is_sc, p == SP && is_lr, ld[p].fp, ld[p].funct3,
                ld[p].addr, ld[p].mask, ld_older[p], ld_upper[p], ld_id[p], ld[p].rob, ld[p].pdst, ld[p].rd_we};
    end
    re_sent    <= rd_ready;
    st_gone_id <= sq_head[SqW-1:0];
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      lq_head  <= '0;
      lq_tail  <= '0;
      sq_head  <= '0;
      sq_tail  <= '0;
      sq_cmt   <= '0;
      known_end <= '0;
      lq_known <= '0;
      lq_done  <= '0;
      lq_ran   <= '0;
      sq_amo   <= '0;
      sq_known <= '0;
      lq_blocked  <= '0;
      lq_for_data <= '0;
      lq_for_fill <= '0;
      lq_blocker  <= '0;
      lq_fill     <= '0;
      ld_half  <= 1'b0;
      st_half  <= 1'b0;
      st_gone  <= 1'b0;
      re_valid <= '0;
      wb_valid <= '0;
      spec_q   <= '0;
      pick_valid <= '0;
    end else begin
      spec_q     <= wake;
      pick_valid <= sel_valid & {LP{!flush.valid && (!sta_try || sta_valid)}};
      known_end  <= sq_head + known_cnt[sta_valid];
      wb_valid <= rsp_live;
      st_gone  <= st_last;

      if (sta_valid) sq_known[sta_op.sq[SqW-1:0]] <= 1'b1;
      if (at_done) sq_known[sq_head[SqW-1:0]] <= 1'b1;
      for (int i = 0; i < LQ_DEPTH; i++) if (unblock[i]) lq_blocked[i] <= 1'b0;
      // Send it again if there was no result, or go on with the second half. If
      // the load was killed its entry may be free, but it cannot be in use again
      // yet.
      for (int p = 0; p < LP; p++) begin
        if (re_valid[p] && re[p].ok && (!have[p] || re[p].part)) begin
          lq_done[re[p].lq] <= 1'b0;
          lq_ran[re[p].lq]  <= 1'b0;
        end
        if (block[p]) begin
          lq_blocked[re[p].lq]  <= 1'b1;
          lq_for_fill[re[p].lq] <= 1'b0;
          lq_for_data[re[p].lq] <= covered[p];
          lq_blocker[re[p].lq]  <= fwd_id[p];
        end else if (re_valid[p] && re[p].ok && re_sent[p] && !have[p] && !conflict[p] && rsp_wait[p]
                     && !fill[rsp_id[p]]) begin
          lq_blocked[re[p].lq]  <= 1'b1;
          lq_for_fill[re[p].lq] <= 1'b1;
          lq_fill[re[p].lq]     <= rsp_id[p];
        end
      end
      if (re_valid[SP] && have[SP] && (re[SP].part || re[SP].second)) ld_half <= re[SP].part;
      for (int p = 0; p < LP; p++) begin
        if (pick_valid[p] && ld_fire[p]) begin
          lq_done[pick_id[p]] <= 1'b1;
          lq_ran[pick_id[p]]  <= 1'b1;
        end
      end
      for (int p = 0; p < LP; p++) begin
        if (agu_valid[p] && agu_op[p].load) begin
          lq_known[agu_op[p].lq[LqW-1:0]]   <= 1'b1;
          lq_done[agu_op[p].lq[LqW-1:0]]    <= agu_fault[p] || (direct[p] && ld_fire[p] && !agu_io[p] && stores_ok[p]);
          lq_ran[agu_op[p].lq[LqW-1:0]]     <= !agu_fault[p] && direct[p] && ld_fire[p] && !agu_io[p] && stores_ok[p];
          lq_blocked[agu_op[p].lq[LqW-1:0]] <= 1'b0;
        end
      end
      if (st_fire) st_half <= st_split && !st_half;

      // New entries
      for (int k = 0; k < DW; k++) begin
        if (disp_load[k]) lq_known[lq_new[k][LqW-1:0]] <= 1'b0;
        if (disp_store[k]) sq_known[sq_new[k][SqW-1:0]] <= 1'b0;
        if (disp_store[k]) sq_amo[sq_new[k][SqW-1:0]] <= disp_load[k];
      end

      lq_head <= lq_head + lq_id_t'(cmt_loads);
      sq_head <= sq_head + sq_id_t'(st_last);
      sq_cmt  <= cmt_n;
      if (flush.valid && flush.all) begin
        lq_tail <= lq_head + lq_id_t'(cmt_loads);
        sq_tail <= cmt_n;
      end else if (flush.valid) begin
        lq_tail <= flush_lq;
        sq_tail <= flush_sq;
      end else begin
        lq_tail <= lq_tail_n;
        sq_tail <= sq_tail_n;
      end

      re_valid <= ld_fire;
    end
  end

  logic unused;
  assign unused = &{1'b0, agu_op, sta_op, ld};

  assert property (@(posedge clk) disable iff (!rst_n) lq_count <= lq_id_t'(LQ_DEPTH));
  assert property (@(posedge clk) disable iff (!rst_n) sq_count <= sq_id_t'(SQ_DEPTH));
  assert property (@(posedge clk) disable iff (!rst_n) known_n <= sq_id_t'(SQ_DEPTH));
  // An atomic changes its store before that store can be written.
  assert property (@(posedge clk) disable iff (!rst_n)
                   at_done |-> sq_count != '0 && !st_pend);
  for (genvar p = 0; p < LP; p++) begin : g_check
    assert property (@(posedge clk) disable iff (!rst_n) rsp_hit[p] |-> re_valid[p]);
    // Loads that go alone take the last port.
    assert property (@(posedge clk) disable iff (!rst_n) ld_fire[p] && p != SP
                     |-> !ld[p].split && !ld[p].atomic && !(pick_valid[p] && ld[p].io));
  end
  // A committed store has everything.
  assert property (@(posedge clk) disable iff (!rst_n)
                   st_pend |-> sq_known[sq_head[SqW-1:0]] && sq_filled[sq_head[SqW-1:0]]);
  assert property (@(posedge clk) disable iff (!rst_n)
                   sq_id_t'(sq_cmt - sq_head) <= sq_count);
  // A device register may change when it is read, and memory with an atomic.
  assert property (@(posedge clk) disable iff (!rst_n)
                   rd_unc && rd_valid[SP] |-> ld[SP].rob == rob_head && ld[SP].sq == sq_head);
endmodule
