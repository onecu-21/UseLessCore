// Load and store queues.
//
// Loads run out of order, but only once the addresses of all older stores are
// known, so no memory order violation can happen. A load takes its data from
// the youngest older store that overlaps it if that store covers it fully,
// and otherwise waits until that store has gone to the cache. Addresses and
// data of stores arrive separately: the store queue watches for the data
// register itself and reads it as soon as it is ready. Stores leave
// the queue in order after they commit.
//
// A load takes two cycles. In the first it is sent to the cache; a load whose
// address was just computed goes at once, before anybody knows whether that
// address is allowed or even translated. In the second cycle the cache answers
// while the store queue is searched. If there is no result after all, because
// of a miss, a store that is not ready, or a bad address, the dependents are
// told so, and the load steps aside until it can be sent again. Loads that wait
// in the queue are picked one cycle ahead.
//
// A load that crosses an 8-byte boundary runs as two reads, and only as the
// oldest instruction with no older store pending. A crossing store is written
// in two parts.
//
// Atomics and loads from devices run like crossing loads: as the oldest
// instruction, with all older stores gone. SC and AMOs also own a store queue
// entry. It becomes known to younger loads once its data is final, and is
// written after commit like any store. A failed SC leaves an entry without
// strobes, which writes nothing.
module p_lsu
  import p_pkg::*;
#(
    parameter int unsigned FILLS = 5,  // what a missing load can wait for
    localparam int unsigned FillW = $clog2(FILLS)
) (
    input  logic         clk,
    input  logic         rst_n,
    input  flush_t       flush,
    input  lq_id_t       flush_lq,
    input  sq_id_t       flush_sq,
    input  rob_id_t      rob_head,

    // Dispatch reserves entries in program order
    output logic         room,  // space for two loads and two stores
    output lq_id_t       lq_tail,
    output sq_id_t       sq_tail,
    input  logic [DW-1:0] disp_load,    // together at most two
    input  logic [DW-1:0] disp_store,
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
    input  logic         agu_try,
    input  logic         agu_valid,
    input  mem_op_t      agu_op,
    input  logic         agu_fault,  // the instruction will trap
    input  logic         agu_io,     // device register: uncached, never speculative
    input  logic [63:0]  agu_addr,   // physical
    input  logic [63:3]  agu_word2,  // the word after it, maybe in another page
    input  rob_id_t      agu_rob,
    input  preg_t        agu_pdst,
    input  logic         agu_rd_we,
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

    // Wakes up the dependents of a load, two cycles before its result if it is
    // sent to the cache now. `cancel` follows if it misses.
    output logic         wake,
    output preg_t        wake_pdst,
    output logic         cancel,
    output preg_t        cancel_pdst,
    // Load results
    output logic         wb_valid,
    output logic         wb_we,
    output preg_t        wb_pdst,
    output rob_id_t      wb_rob,
    output logic [63:0]  wb_data,

    output logic         req_valid,
    input  logic         req_ready,
    output logic         req_we,
    output logic         req_unc,
    output logic         rsp_kill,    // the read must not fetch a line
    output logic [63:0]  req_addr,
    output logic [63:0]  req_wdata,
    output logic [ 7:0]  req_wstrb,
    input  logic         rsp_hit,     // one cycle after the read
    input  logic [63:0]  rsp_rdata,
    input  logic         rsp_wait,    // a miss: wait for this fill
    input  logic [FillW-1:0] rsp_id,
    input  logic [FILLS-1:0] fill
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
    logic        fp;
    logic [4:0]  funct5;
    logic        io;
    sq_id_t      sq;
    rob_id_t     rob;
    preg_t       pdst;
    logic        rd_we;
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
    logic       amo;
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
  assign room     = lq_count <= lq_id_t'(LQ_DEPTH - 2) && sq_count <= sq_id_t'(SQ_DEPTH - 2);
  assign sq_empty = sq_count == '0;
  assign cmt_n    = sq_cmt + sq_id_t'(cmt_stores);

  // ----------------------------------------------------------- address arrival
  logic [15:0] agu_strb, sta_strb;
  lq_ent_t agu_ent;
  function automatic logic [15:0] strobes(input logic [1:0] size, input logic [2:0] offset);
    case (size)
      2'd0: strobes = 16'h01;
      2'd1: strobes = 16'h03;
      2'd2: strobes = 16'h0f;
      default: strobes = 16'hff;
    endcase
    strobes = strobes << offset;
  endfunction
  assign agu_strb = strobes(agu_op.funct3[1:0], agu_addr[2:0]);
  assign sta_strb = strobes(sta_op.funct3[1:0], sta_addr[2:0]);

  always_ff @(posedge clk) begin
    if (agu_valid && agu_op.store) sq[agu_op.sq[SqW-1:0]] <= {agu_addr[63:3], agu_word2, agu_addr[2:0], agu_strb};
    if (sta_valid) sq[sta_op.sq[SqW-1:0]] <= {sta_addr[63:3], sta_word2, sta_addr[2:0], sta_strb};
    if (sd_valid) sq_data[sd_id] <= sd_data;
    // The atomic's own store is at the head of the queue by now.
    if (amo_calc) sq_data[sq_head[SqW-1:0]] <= amo_result;
    if (sc_now && !resv_hit) sq[sq_head[SqW-1:0]].strb <= '0;
    if (agu_valid && agu_op.load)
      lq[agu_op.lq[LqW-1:0]] <= agu_ent;
  end
  assign agu_ent = {agu_addr, agu_strb[7:0], agu_strb[15:8] != '0, agu_word2, agu_op.funct3,
                    agu_op.atomic, agu_op.fp, agu_op.funct5, agu_io, agu_op.sq, agu_rob, agu_pdst,
                    agu_rd_we};

  // ---------------------------------------------------------------- store data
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
    if (flush.valid || (cancel && sq_ps2[sd_sel] == cancel_pdst)) sd_pick = 1'b0;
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
        if (cancel && cancel_pdst == sq_ps2[i]) sq_ready[i] <= 1'b0;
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
  logic sel_valid, pick_valid, direct, ld_valid;
  logic [LqW-1:0] sel, pick_id, ld_id, li;
  sq_id_t known_n, known_n_next, older_n;  // leading stores with an address / older stores
  lq_ent_t pick, ld;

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
  // For the choice below, the arriving address counts before it is checked.
  assign known_n_next = known_cnt[sta_try];

  // What blocks a load may end right now.
  logic [LQ_DEPTH-1:0] unblock;
  always_comb begin
    for (int i = 0; i < LQ_DEPTH; i++)
      unblock[i] = lq_for_fill[i] ? fill[lq_fill[i]]
                 : lq_for_data[i] ? sd_valid && sd_id == lq_blocker[i]
                 : st_last && sq_head[SqW-1:0] == lq_blocker[i];
  end

  // Pick a load for the next cycle: the oldest that can go on, but not the one
  // that is being sent now.
  always_comb begin
    sel_valid = 1'b0;
    sel       = '0;
    for (int o = LQ_DEPTH - 1; o >= 0; o--) begin
      li = lq_head[LqW-1:0] + LqW'(o);
      if (lq_id_t'(o) < lq_count && lq_known[li] && !lq_done[li] && (!lq_blocked[li] || unblock[li])
          && !(pick_valid && pick_id == li)
          && !(lq[li].atomic && lq[li].funct5 != 5'b00010 && !sq_filled[sq_head[SqW-1:0]])
          && (lq[li].split || lq[li].atomic || lq[li].io ? lq[li].rob == rob_head && lq[li].sq == sq_head
                           : sq_id_t'(lq[li].sq - sq_head) <= known_n_next)) begin
        sel_valid = 1'b1;
        sel       = li;
      end
    end
  end
  always_ff @(posedge clk) begin
    pick_id <= sel;
    pick    <= lq[sel];
  end

  // The address of the last older store may arrive in the same cycle. The load
  // is sent before it is certain that it does, and has no result if not.
  logic known_all, known_with, stores_ok;
  assign known_all  = sq_id_t'(agu_op.sq - sq_head) <= known_n;
  assign known_with = sta_try && sta_op.sq == known_end && agu_op.sq == known_end + 1'b1;
  assign stores_ok  = known_all || sta_valid;
  assign direct     = agu_try && !pick_valid && !agu_op.atomic && !agu_ent.split
                   && (known_all || known_with);
  assign ld_valid = pick_valid || direct;
  assign ld_id    = pick_valid ? pick_id : agu_op.lq[LqW-1:0];
  assign ld       = pick_valid ? pick : agu_ent;
  assign older_n  = ld.sq - sq_head;

  // -------------------------------------------------------------- cache access
  rsp_ent_t re;     // the load whose result is due now
  logic re_valid, re_sent;
  logic is_sc, ld_req, ld_fire, ld_half;
  logic st_pend, st_req, st_fire, st_half, st_split, st_last;
  sq_ent_t st;
  logic [63:0] st_data;
  logic [SQ_DEPTH-1:0] ld_older, ld_upper;
  logic [SqW-1:0] oi;

  // A read that the cache does not accept counts as a miss: this is known too
  // late to stop the wake-up.
  assign is_sc   = ld.atomic && ld.funct5 == 5'b00011;
  assign ld_fire = ld_valid && !flush.valid;
  assign ld_req  = ld_fire && !is_sc;
  always_comb begin
    for (int i = 0; i < SQ_DEPTH; i++) begin
      oi          = SqW'(i) - sq_head[SqW-1:0];
      ld_older[i] = {1'b0, oi} < older_n;
      ld_upper[i] = SqW'(i) < ld.sq[SqW-1:0];
    end
  end

  assign st       = sq[sq_head[SqW-1:0]];
  assign st_data  = sq_data[sq_head[SqW-1:0]];
  assign st_pend  = sq_head != sq_cmt;
  assign st_req   = !ld_req && st_pend && st.strb != '0;
  assign st_fire  = st_req && req_ready;
  assign st_split = st.strb[15:8] != '0;
  assign st_last  = (st_fire && (!st_split || st_half)) || (st_pend && st.strb == '0);

  assign req_valid = ld_req || st_req;
  assign req_we    = !ld_req;
  assign req_unc   = ld_req && pick_valid && pick.io;
  always_comb begin
    for (int b = 0; b < 8; b++) req_wdata[8*b+:8] = st_data[8*(3'(b)-st.offset)+:8];
  end
  assign req_wstrb = st_half ? st.strb[15:8] : st.strb[7:0];
  assign req_addr  = {ld_req ? (ld.split && ld_half ? ld.word2 : ld.addr[63:3])
                             : (st_half ? st.word2 : st.word), 3'b000};

  // ------------------------------------------------------------- store search
  logic conflict, covered, fwd_ok, block, any_up;
  logic [SQ_DEPTH-1:0] overlap, covers;
  logic [SqW-1:0] fwd_id;
  logic [63:0] fwd_data;
  logic [7:0] ov_lo, ov_hi;
  always_comb begin
    ov_lo = '0;
    ov_hi = '0;
    for (int i = 0; i < SQ_DEPTH; i++) begin
      ov_lo      = sq[i].word == re.addr[63:3] ? sq[i].strb[7:0] & re.mask : '0;
      ov_hi      = sq[i].word2 == re.addr[63:3] ? sq[i].strb[15:8] & re.mask : '0;
      overlap[i] = re.older[i] && (ov_lo | ov_hi) != '0;
      covers[i]  = ov_lo == re.mask || ov_hi == re.mask;
    end
    // The youngest one wins. Seen from the load, the entries below its own
    // position are younger than the ones above it.
    any_up = (overlap & re.upper) != '0;
    fwd_id = '0;
    for (int i = 0; i < SQ_DEPTH; i++)
      if (overlap[i] && (re.upper[i] || !any_up)) fwd_id = SqW'(i);
  end
  assign conflict = overlap != '0;
  assign covered  = covers[fwd_id];
  assign fwd_data = sq_data[fwd_id];
  assign fwd_ok   = covered && sq_filled[fwd_id];
  // Not if the event it would wait for happens right now
  assign block    = re_valid && re.ok && conflict && !fwd_ok
                 && (covered ? !(sd_valid && sd_id == fwd_id)
                             : !(st_last && sq_head[SqW-1:0] == fwd_id));
  assign rsp_kill = !re.ok || conflict;

  // ------------------------------------------------------------------- atomics
  // The reservation is the exact address of the last LR. Nothing but an SC
  // ends it: no other agent writes to this memory.
  logic resv_valid, resv_hit, amo_calc, amo_w;
  logic [63:0] resv_addr, amo_rs2, amo_result;
  logic [4:0] amo_op;

  assign resv_hit = resv_valid && resv_addr == re.addr;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) resv_valid <= 1'b0;
    else if (sc_now) resv_valid <= 1'b0;
    else if (ld_fire && ld.atomic && ld.funct5 == 5'b00010) resv_valid <= 1'b1;
  end
  always_ff @(posedge clk) begin
    if (ld_fire && ld.atomic) begin
      if (ld.funct5 == 5'b00010) resv_addr <= ld.addr;
      amo_op <= ld.funct5;
      amo_w  <= !ld.funct3[0];
    end
  end

  // One cycle after the old value arrives, it is in wb_data.
  assign amo_rs2 = amo_w ? {{32{st_data[31]}}, st_data[31:0]} : st_data;
  rv_amo_alu u_amo (.funct5(amo_op), .mem(wb_data), .rs2(amo_rs2), .result(amo_result));

  // ------------------------------------------------------------------- results
  logic have, rsp_live, sc_now;
  logic [63:0] first, raw, res;

  assign have     = re.ok && (re.sc || (conflict ? fwd_ok : rsp_hit));
  assign sc_now   = re_valid && re.sc;  // the oldest instruction: no flush can kill it
  assign rsp_live = re_valid && have && !re.part && !killed(flush, re.rob, rob_head);

  always_comb begin
    if (re.sc) raw = {63'b0, !resv_hit};
    else if (conflict) raw = 64'({2{fwd_data}} >> {re.addr[2:0] - sq[fwd_id].offset, 3'b000});
    else raw = 64'({rsp_rdata, re.second ? first : rsp_rdata} >> {re.addr[2:0], 3'b000});
    case (re.funct3)
      3'd0: res = {{56{raw[7]}}, raw[7:0]};
      3'd1: res = {{48{raw[15]}}, raw[15:0]};
      // Single precision fills the upper half with ones.
      3'd2: res = {{32{raw[31] || re.fp}}, raw[31:0]};
      3'd4: res = {56'b0, raw[7:0]};
      3'd5: res = {48'b0, raw[15:0]};
      3'd6: res = {32'b0, raw[31:0]};
      default: res = raw;
    endcase
  end

  // Dependents wake up when the last part of a load is sent.
  logic spec_q;
  assign wake        = ld_fire && ld.rd_we && !(ld.split && !ld_half);
  assign wake_pdst   = ld.pdst;
  assign cancel      = spec_q && !have;
  assign cancel_pdst = re.pdst;

  always_ff @(posedge clk) begin
    wb_we   <= re.rd_we;
    wb_pdst <= re.pdst;
    wb_rob  <= re.rob;
    wb_data <= res;
    if (re_valid && have && re.part) first <= rsp_rdata;
    re <= {pick_valid || (agu_valid && !agu_fault && !agu_io && stores_ok), ld.split && !ld_half,
           ld.split && ld_half, is_sc, ld.atomic && ld.funct5 != 5'b00010 && !is_sc, ld.fp, ld.funct3,
           ld.addr, ld.mask, ld_older, ld_upper, ld_id, ld.rob, ld.pdst, ld.rd_we};
    re_sent <= req_ready;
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
      sq_known <= '0;
      lq_blocked  <= '0;
      lq_for_data <= '0;
      lq_for_fill <= '0;
      lq_blocker  <= '0;
      lq_fill     <= '0;
      ld_half  <= 1'b0;
      st_half  <= 1'b0;
      re_valid <= 1'b0;
      wb_valid <= 1'b0;
      amo_calc <= 1'b0;
      spec_q   <= 1'b0;
      pick_valid <= 1'b0;
    end else begin
      spec_q     <= wake;
      pick_valid <= sel_valid && !flush.valid && (!sta_try || sta_valid);
      known_end  <= sq_head + known_cnt[sta_valid];
      wb_valid <= rsp_live;
      amo_calc <= rsp_live && re.amo;

      if (sta_valid) sq_known[sta_op.sq[SqW-1:0]] <= 1'b1;
      if (sc_now || amo_calc) sq_known[sq_head[SqW-1:0]] <= 1'b1;
      for (int i = 0; i < LQ_DEPTH; i++) if (unblock[i]) lq_blocked[i] <= 1'b0;
      // Send it again if there was no result, or go on with the second half. If
      // the load was killed its entry may be free, but it cannot be in use again
      // yet.
      if (re_valid && re.ok && (!have || re.part)) lq_done[re.lq] <= 1'b0;
      if (block) begin
        lq_blocked[re.lq]  <= 1'b1;
        lq_for_fill[re.lq] <= 1'b0;
        lq_for_data[re.lq] <= covered;
        lq_blocker[re.lq]  <= fwd_id;
      end else if (re_valid && re.ok && re_sent && !have && !conflict && rsp_wait && !fill[rsp_id]) begin
        lq_blocked[re.lq]  <= 1'b1;
        lq_for_fill[re.lq] <= 1'b1;
        lq_fill[re.lq]     <= rsp_id;
      end
      if (re_valid && have && (re.part || re.second)) ld_half <= re.part;
      if (pick_valid && ld_fire) lq_done[pick_id] <= 1'b1;
      if (agu_valid && agu_op.load) begin
        lq_known[agu_op.lq[LqW-1:0]]   <= 1'b1;
        lq_done[agu_op.lq[LqW-1:0]]    <= agu_fault || (direct && ld_fire && !agu_io && stores_ok);
        lq_blocked[agu_op.lq[LqW-1:0]] <= 1'b0;
      end
      if (st_fire) st_half <= st_split && !st_half;

      // New entries
      for (int k = 0; k < DW; k++) begin
        if (disp_load[k]) lq_known[lq_new[k][LqW-1:0]] <= 1'b0;
        if (disp_store[k]) sq_known[sq_new[k][SqW-1:0]] <= 1'b0;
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
                   sc_now || amo_calc |-> sq_count != '0 && !st_pend);
  assert property (@(posedge clk) disable iff (!rst_n) rsp_hit |-> re_valid);
  // A committed store has everything.
  assert property (@(posedge clk) disable iff (!rst_n)
                   st_pend |-> sq_known[sq_head[SqW-1:0]] && sq_filled[sq_head[SqW-1:0]]);
  assert property (@(posedge clk) disable iff (!rst_n)
                   sq_id_t'(sq_cmt - sq_head) <= sq_count);
  // A device register may change when it is read.
  assert property (@(posedge clk) disable iff (!rst_n)
                   req_unc |-> pick_valid && ld.rob == rob_head && ld.sq == sq_head);
endmodule
