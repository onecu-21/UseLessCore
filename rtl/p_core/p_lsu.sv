// Load and store queues.
//
// Loads run out of order, but only once the addresses of all older stores are
// known, so no memory order violation can happen. A load takes its data from
// the youngest older store that overlaps it if that store covers it fully,
// and otherwise waits until that store has gone to the cache. Addresses and
// data of stores arrive separately: the store queue watches for the data
// register itself and reads it as soon as it is ready. Stores leave
// the queue in order after they commit. An address that arrives while no
// other load is ready goes straight to the cache.
//
// The cache answers a read in the next cycle. After a miss the load steps aside
// until its line is there, and then it is sent again.
//
// A load that crosses an 8-byte boundary runs as two reads, and only as the
// oldest instruction with no older store pending. A crossing store is written
// in two parts.
//
// Atomics and loads from devices run like crossing loads: as the oldest
// instruction, with all older stores gone. SC and AMOs also own a store queue entry. It becomes known to
// younger loads once its data is final, and is written after commit like any
// store. A failed SC leaves an entry without strobes, which writes nothing.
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
    input  logic [1:0]   disp_load,
    input  logic [1:0]   disp_store,
    input  preg_t [1:0]  disp_ps2,   // store data
    input  logic [1:0]   disp_rdy2,
    input  rob_id_t [1:0] disp_rob,

    input  logic [3:0]   wake_valid,
    input  preg_t [3:0]  wake_preg,

    // Store data: read from the register file in the cycle after the pick
    output preg_t        sd_preg,
    input  logic [63:0]  sd_data,
    output logic         sd_done,    // completes a store that has its address
    output rob_id_t      sd_done_rob,

    // Computed address
    input  logic         agu_valid,
    input  mem_op_t      agu_op,
    input  logic         agu_fault,  // the instruction will trap
    input  logic         agu_io,     // device register: uncached, never speculative
    input  logic [63:0]  agu_addr,   // physical
    input  logic [63:3]  agu_word2,  // the word after it, maybe in another page
    input  rob_id_t      agu_rob,
    input  preg_t        agu_pdst,
    input  logic         agu_rd_we,
    output logic         agu_has_data,  // the store has its data already

    input  logic [1:0]   cmt_loads,   // number committing this cycle
    input  logic [1:0]   cmt_stores,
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
    logic       woken;   // dependents know already
    logic       part;    // first half of a crossing load
    logic       second;
    logic       amo;
    logic       fp;
    logic [2:0] funct3;
    logic [2:0] offset;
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
  logic [15:0] agu_strb;
  logic [7:0] agu_size;
  lq_ent_t agu_ent;
  always_comb begin
    case (agu_op.funct3[1:0])
      2'd0: agu_size = 8'h01;
      2'd1: agu_size = 8'h03;
      2'd2: agu_size = 8'h0f;
      default: agu_size = 8'hff;
    endcase
    agu_strb = {8'b0, agu_size} << agu_addr[2:0];
  end

  always_ff @(posedge clk) begin
    if (agu_valid && agu_op.store) sq[agu_op.sq[SqW-1:0]] <= {agu_addr[63:3], agu_word2, agu_addr[2:0], agu_strb};
    if (sd_valid) sq_data[sd_id] <= sd_data;
    // The atomic's own store is at the head of the queue by now.
    if (amo_calc) sq_data[sq_head[SqW-1:0]] <= amo_result;
    if (sc_fire && !resv_hit) sq[sq_head[SqW-1:0]].strb <= '0;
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
  logic [SqW-1:0] sd_sel, sd_id, di, new1;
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
  assign new1         = sq_tail[SqW-1:0] + SqW'(disp_store[0]);
  assign sd_done      = sd_valid && sq_known[sd_id] && !killed(flush, sd_rob, rob_head);
  assign sd_done_rob  = sd_rob;
  assign agu_has_data = sq_filled[agu_op.sq[SqW-1:0]] || (sd_valid && sd_id == agu_op.sq[SqW-1:0]);

  always_ff @(posedge clk) begin
    sd_id   <= sd_sel;
    sd_preg <= sq_ps2[sd_sel];
    sd_rob  <= sq_rob[sd_sel];
    if (disp_store[0]) sq_ps2[sq_tail[SqW-1:0]] <= disp_ps2[0];
    if (disp_store[0]) sq_rob[sq_tail[SqW-1:0]] <= disp_rob[0];
    if (disp_store[1]) sq_ps2[new1] <= disp_ps2[1];
    if (disp_store[1]) sq_rob[new1] <= disp_rob[1];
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
        for (int w = 0; w < 4; w++) if (wake_valid[w] && wake_preg[w] == sq_ps2[i]) sq_ready[i] <= 1'b1;
        if (cancel && cancel_pdst == sq_ps2[i]) sq_ready[i] <= 1'b0;
      end
      if (disp_store[0]) begin
        sq_ready[sq_tail[SqW-1:0]]  <= disp_rdy2[0];
        sq_sent[sq_tail[SqW-1:0]]   <= 1'b0;
        sq_filled[sq_tail[SqW-1:0]] <= 1'b0;
      end
      if (disp_store[1]) begin
        sq_ready[new1]  <= disp_rdy2[1];
        sq_sent[new1]   <= 1'b0;
        sq_filled[new1] <= 1'b0;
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
  logic sel_valid, direct, ld_valid;
  logic [LqW-1:0] sel, ld_id, li;
  logic [SqW-1:0] fi;
  sq_id_t known_n, older_n;  // leading stores with an address / older stores
  lq_ent_t ld;

  // known_end: up to here all stores have an address. It is found one cycle
  // ahead. That is safe: a store keeps its address, and after a flush the
  // value is right again before a new store can be in the queue.
  sq_id_t known_end, known_end_n;
  logic [SQ_DEPTH-1:0] known_now;
  logic [SqW-1:0] si;
  always_comb begin
    known_now = sq_known;
    if (agu_valid && agu_op.store && !agu_op.load) known_now[agu_op.sq[SqW-1:0]] = 1'b1;
    known_end_n = sq_tail;
    for (int o = SQ_DEPTH - 1; o >= 0; o--) begin
      si = sq_head[SqW-1:0] + SqW'(o);
      if (sq_id_t'(o) < sq_count && !known_now[si]) known_end_n = sq_head + sq_id_t'(o);
    end
  end
  assign known_n = known_end - sq_head;

  always_comb begin
    sel_valid = 1'b0;
    sel       = '0;
    for (int o = LQ_DEPTH - 1; o >= 0; o--) begin
      li = lq_head[LqW-1:0] + LqW'(o);
      if (lq_id_t'(o) < lq_count && lq_known[li] && !lq_done[li] && !lq_blocked[li]
          && !(lq[li].atomic && lq[li].funct5 != 5'b00010 && !sq_filled[sq_head[SqW-1:0]])
          && (lq[li].split || lq[li].atomic || lq[li].io ? lq[li].rob == rob_head && lq[li].sq == sq_head
                           : sq_id_t'(lq[li].sq - sq_head) <= known_n)) begin
        sel_valid = 1'b1;
        sel       = li;
      end
    end
  end
  assign direct   = agu_valid && agu_op.load && !agu_fault && !agu_op.atomic && !agu_io && !agu_ent.split
                 && sq_id_t'(agu_op.sq - sq_head) <= known_n;
  assign ld_valid = sel_valid || direct;
  assign ld_id    = sel_valid ? sel : agu_op.lq[LqW-1:0];
  assign ld       = sel_valid ? lq[sel] : agu_ent;
  assign older_n = ld.sq - sq_head;

  // ---------------------------------------------------------------- forwarding
  logic conflict, covered, block;
  logic [SqW-1:0] fwd_id;
  logic [63:0] fwd_data;
  logic [7:0] ov_lo, ov_hi;
  always_comb begin
    conflict = 1'b0;
    covered  = 1'b0;
    fwd_id   = '0;
    ov_lo    = '0;
    ov_hi    = '0;
    for (int o = 0; o < SQ_DEPTH; o++) begin  // oldest first: the youngest wins
      fi    = sq_head[SqW-1:0] + SqW'(o);
      ov_lo = sq[fi].word == ld.addr[63:3] ? sq[fi].strb[7:0] & ld.mask : '0;
      ov_hi = sq[fi].word2 == ld.addr[63:3] ? sq[fi].strb[15:8] & ld.mask : '0;
      if (sq_id_t'(o) < older_n && (ov_lo | ov_hi) != '0) begin
        conflict = 1'b1;
        covered  = ov_lo == ld.mask || ov_hi == ld.mask;
        fwd_id   = fi;
      end
    end
  end
  assign fwd_data = sq_data[fwd_id];

  // -------------------------------------------------------------- cache access
  rsp_ent_t re;     // the read that the cache answers now
  logic re_valid, re_miss;
  logic is_sc, sc_fire, ld_req, ld_fire, ld_fwd, ld_now, ld_half;
  logic st_pend, st_req, st_fire, st_half, st_split, st_last;
  sq_ent_t st;
  logic [63:0] st_data;

  assign is_sc    = ld.atomic && ld.funct5 == 5'b00011;
  assign ld_req   = ld_valid && !flush.valid && !is_sc && !conflict;
  assign ld_fire  = ld_req && req_ready;
  // The result register is shared with cache answers, which cannot wait.
  assign ld_fwd   = ld_valid && !flush.valid && conflict && covered && sq_filled[fwd_id] && !re_valid;
  // Not if the event it would wait for happens right now
  assign block    = ld_valid && conflict && !is_sc
                 && (covered ? !sq_filled[fwd_id] && !(sd_valid && sd_id == fwd_id)
                             : !(st_last && sq_head[SqW-1:0] == fwd_id));
  assign sc_fire  = sel_valid && !flush.valid && is_sc && !re_valid;
  assign ld_now   = ld_fwd || sc_fire;

  assign st       = sq[sq_head[SqW-1:0]];
  assign st_data  = sq_data[sq_head[SqW-1:0]];
  assign st_pend  = sq_head != sq_cmt;
  assign st_req   = !ld_req && st_pend && st.strb != '0;
  assign st_fire  = st_req && req_ready;
  assign st_split = st.strb[15:8] != '0;
  assign st_last  = (st_fire && (!st_split || st_half)) || (st_pend && st.strb == '0);

  assign req_valid = ld_req || st_req;
  assign req_we    = !ld_req;
  assign req_unc   = ld_req && ld.io;
  always_comb begin
    for (int b = 0; b < 8; b++) req_wdata[8*b+:8] = st_data[8*(3'(b)-st.offset)+:8];
  end
  assign req_wstrb = st_half ? st.strb[15:8] : st.strb[7:0];
  assign req_addr  = {ld_req ? (ld.split && ld_half ? ld.word2 : ld.addr[63:3])
                             : (st_half ? st.word2 : st.word), 3'b000};

  // ------------------------------------------------------------------- atomics
  // The reservation is the exact address of the last LR. Nothing but an SC
  // ends it: no other agent writes to this memory.
  logic resv_valid, resv_hit, amo_calc, amo_w;
  logic [63:0] resv_addr, amo_rs2, amo_result;
  logic [4:0] amo_op;

  assign resv_hit = resv_valid && resv_addr == ld.addr;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) resv_valid <= 1'b0;
    else if (sc_fire) resv_valid <= 1'b0;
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
  logic rsp_live;
  logic [63:0] first, raw, res;
  logic [2:0] res_f3;

  assign re_miss  = re_valid && !rsp_hit;
  assign rsp_live = re_valid && rsp_hit && !re.part && !killed(flush, re.rob, rob_head);

  always_comb begin
    if (sc_fire) raw = {63'b0, !resv_hit};
    else if (ld_fwd) raw = 64'({2{fwd_data}} >> {ld.addr[2:0] - sq[fwd_id].offset, 3'b000});
    else raw = 64'({rsp_rdata, re.second ? first : rsp_rdata} >> {re.offset, 3'b000});
    res_f3 = ld_now ? ld.funct3 : re.funct3;
    case (res_f3)
      3'd0: res = {{56{raw[7]}}, raw[7:0]};
      3'd1: res = {{48{raw[15]}}, raw[15:0]};
      // Single precision fills the upper half with ones.
      3'd2: res = {{32{raw[31] || (ld_now ? ld.fp : re.fp)}}, raw[31:0]};
      3'd4: res = {56'b0, raw[7:0]};
      3'd5: res = {48'b0, raw[15:0]};
      3'd6: res = {32'b0, raw[31:0]};
      default: res = raw;
    endcase
  end

  // There is one wake-up per cycle. A result that has not used one yet goes
  // first; then a load that is sent in the same cycle wakes nobody until it
  // is back. The same goes for loads in two parts.
  logic late_wake, spec, spec_q;
  preg_t spec_pdst;
  assign late_wake   = rsp_live && re.rd_we && !re.woken;
  assign spec        = ld_fire && ld.rd_we && !ld.split && !late_wake;
  assign wake        = ld_now ? ld.rd_we : late_wake || spec;
  assign wake_pdst   = late_wake && !ld_now ? re.pdst : ld.pdst;
  assign cancel      = spec_q && !rsp_hit;
  assign cancel_pdst = spec_pdst;

  always_ff @(posedge clk) begin
    spec_pdst <= ld.pdst;
    wb_we   <= ld_now ? ld.rd_we : rsp_live && re.rd_we;
    wb_pdst <= ld_now ? ld.pdst : re.pdst;
    wb_rob  <= ld_now ? ld.rob : re.rob;
    wb_data <= res;
    if (rsp_hit && re.part) first <= rsp_rdata;
    re <= {spec, ld.split && !ld_half, ld.split && ld_half, ld.atomic && ld.funct5 != 5'b00010, ld.fp,
           ld.funct3, ld.addr[2:0], ld_id, ld.rob, ld.pdst, ld.rd_we};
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
    end else begin
      spec_q    <= spec;
      known_end <= known_end_n;
      wb_valid <= ld_now || rsp_live;
      amo_calc <= rsp_live && re.amo;

      if (agu_valid && agu_op.store && !agu_op.load) sq_known[agu_op.sq[SqW-1:0]] <= 1'b1;
      if (sc_fire || amo_calc) sq_known[sq_head[SqW-1:0]] <= 1'b1;
      if (agu_valid && agu_op.load) begin
        lq_known[agu_op.lq[LqW-1:0]] <= 1'b1;
        lq_done[agu_op.lq[LqW-1:0]]  <= agu_fault;
      end
      for (int i = 0; i < LQ_DEPTH; i++) begin
        if (lq_for_fill[i] ? fill[lq_fill[i]]
            : lq_for_data[i] ? sd_valid && sd_id == lq_blocker[i]
            : st_last && sq_head[SqW-1:0] == lq_blocker[i]) lq_blocked[i] <= 1'b0;
      end
      if (agu_valid && agu_op.load) lq_blocked[agu_op.lq[LqW-1:0]] <= 1'b0;
      if (block) begin
        lq_blocked[ld_id]  <= 1'b1;
        lq_for_fill[ld_id] <= 1'b0;
        lq_for_data[ld_id] <= covered;
        lq_blocker[ld_id]  <= fwd_id;
      end
      if (ld_now || ld_fire) lq_done[ld_id] <= 1'b1;
      // Send it again after a miss, or go on with the second half. If the load
      // was killed its entry may be free, but it cannot be in use again yet.
      if (re_miss || (re_valid && re.part)) lq_done[re.lq] <= 1'b0;
      if (re_miss && rsp_wait && !fill[rsp_id]) begin
        lq_blocked[re.lq]  <= 1'b1;
        lq_for_fill[re.lq] <= 1'b1;
        lq_fill[re.lq]     <= rsp_id;
      end
      if (rsp_hit && (re.part || re.second)) ld_half <= re.part;
      if (st_fire) st_half <= st_split && !st_half;

      // New entries, at most one per slot
      if (disp_load[0]) lq_known[lq_tail[LqW-1:0]] <= 1'b0;
      if (disp_load[1]) lq_known[lq_tail[LqW-1:0] + LqW'(disp_load[0])] <= 1'b0;
      if (disp_store[0]) sq_known[sq_tail[SqW-1:0]] <= 1'b0;
      if (disp_store[1]) sq_known[new1] <= 1'b0;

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
        lq_tail <= lq_tail + lq_id_t'(disp_load[0]) + lq_id_t'(disp_load[1]);
        sq_tail <= sq_tail + sq_id_t'(disp_store[0]) + sq_id_t'(disp_store[1]);
      end

      re_valid <= ld_fire;
    end
  end

  logic unused;
  assign unused = &{1'b0, agu_op};

  assert property (@(posedge clk) disable iff (!rst_n) lq_count <= lq_id_t'(LQ_DEPTH));
  assert property (@(posedge clk) disable iff (!rst_n) sq_count <= sq_id_t'(SQ_DEPTH));
  assert property (@(posedge clk) disable iff (!rst_n) known_n <= sq_id_t'(SQ_DEPTH));
  // An atomic changes its store before that store can be written.
  assert property (@(posedge clk) disable iff (!rst_n)
                   sc_fire || amo_calc |-> sq_count != '0 && !st_pend);
  assert property (@(posedge clk) disable iff (!rst_n) rsp_hit |-> re_valid);
  // A committed store has everything.
  assert property (@(posedge clk) disable iff (!rst_n)
                   st_pend |-> sq_known[sq_head[SqW-1:0]] && sq_filled[sq_head[SqW-1:0]]);
  assert property (@(posedge clk) disable iff (!rst_n)
                   sq_id_t'(sq_cmt - sq_head) <= sq_count);
  // A device register may change when it is read.
  assert property (@(posedge clk) disable iff (!rst_n)
                   req_unc |-> ld.rob == rob_head && ld.sq == sq_head);
endmodule
