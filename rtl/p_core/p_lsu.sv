// Load and store queues.
//
// Loads run out of order, but only once the addresses of all older stores are
// known, so no memory order violation can happen. A load takes its data from
// the youngest older store that overlaps it if that store covers it fully,
// and otherwise waits until that store has gone to the cache. Stores leave
// the queue in order after they commit.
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
(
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

    // Computed address (and store data)
    input  logic         agu_valid,
    input  mem_op_t      agu_op,
    input  logic         agu_fault,  // the instruction will trap
    input  logic         agu_io,     // device register: uncached, never speculative
    input  logic [63:0]  agu_addr,   // physical
    input  logic [63:3]  agu_word2,  // the word after it, maybe in another page
    input  logic [63:0]  agu_data,
    input  rob_id_t      agu_rob,
    input  preg_t        agu_pdst,
    input  logic         agu_rd_we,

    input  logic [1:0]   cmt_loads,   // number committing this cycle
    input  logic [1:0]   cmt_stores,
    output logic         sq_empty,

    // Load results: wb_next is one cycle earlier, to wake up dependents
    output logic         wb_next_we,
    output preg_t        wb_next_pdst,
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
    input  logic         rsp_valid,
    input  logic [63:0]  rsp_rdata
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
    logic [15:0] strb;  // lower half for `word`, upper half for `word2`
    logic [63:0] data;  // rotated so that byte lanes match memory
  } sq_ent_t;

  typedef struct packed {
    logic       dead;
    logic       part;    // first half of a crossing load
    logic       second;
    logic       amo;
    logic       fp;
    logic [2:0] funct3;
    logic [2:0] offset;
    rob_id_t    rob;
    preg_t      pdst;
    logic       rd_we;
  } rsp_ent_t;

  lq_ent_t lq[LQ_DEPTH];
  sq_ent_t sq[SQ_DEPTH];
  logic [LQ_DEPTH-1:0] lq_known, lq_done;
  logic [SQ_DEPTH-1:0] sq_known;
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
  logic [63:0] agu_rot;
  always_comb begin
    case (agu_op.funct3[1:0])
      2'd0: agu_size = 8'h01;
      2'd1: agu_size = 8'h03;
      2'd2: agu_size = 8'h0f;
      default: agu_size = 8'hff;
    endcase
    agu_strb = {8'b0, agu_size} << agu_addr[2:0];
    for (int b = 0; b < 8; b++) agu_rot[8*b+:8] = agu_data[8*(3'(b)-agu_addr[2:0])+:8];
  end

  always_ff @(posedge clk) begin
    if (agu_valid && agu_op.store) sq[agu_op.sq[SqW-1:0]] <= {agu_addr[63:3], agu_word2, agu_strb, agu_rot};
    // The atomic's own store is at the head of the queue by now.
    if (amo_calc) sq[sq_head[SqW-1:0]].data <= amo_new;
    if (sc_fire && !resv_hit) sq[sq_head[SqW-1:0]].strb <= '0;
    if (agu_valid && agu_op.load)
      lq[agu_op.lq[LqW-1:0]] <= {agu_addr, agu_strb[7:0], agu_strb[15:8] != '0, agu_word2, agu_op.funct3,
                                 agu_op.atomic, agu_op.fp, agu_op.funct5, agu_io, agu_op.sq, agu_rob, agu_pdst,
                                 agu_rd_we};
  end

  // ------------------------------------------------------------ load selection
  logic sel_valid, stop;
  logic [LqW-1:0] sel, li;
  logic [SqW-1:0] si, fi;
  sq_id_t known_n, older_n;  // leading stores with an address / older stores
  lq_ent_t ld;

  always_comb begin
    known_n = '0;
    stop    = 1'b0;
    for (int o = 0; o < SQ_DEPTH; o++) begin
      si = sq_head[SqW-1:0] + SqW'(o);
      if (sq_id_t'(o) >= sq_count || !sq_known[si]) stop = 1'b1;
      if (!stop) known_n = sq_id_t'(o + 1);
    end
    sel_valid = 1'b0;
    sel       = '0;
    for (int o = LQ_DEPTH - 1; o >= 0; o--) begin
      li = lq_head[LqW-1:0] + LqW'(o);
      if (lq_id_t'(o) < lq_count && lq_known[li] && !lq_done[li]
          && (lq[li].split || lq[li].atomic || lq[li].io ? lq[li].rob == rob_head && lq[li].sq == sq_head
                           : sq_id_t'(lq[li].sq - sq_head) <= known_n)) begin
        sel_valid = 1'b1;
        sel       = li;
      end
    end
  end
  assign ld      = lq[sel];
  assign older_n = ld.sq - sq_head;

  // ---------------------------------------------------------------- forwarding
  logic conflict, covered;
  logic [63:0] fwd_data;
  logic [7:0] ov_lo, ov_hi;
  always_comb begin
    conflict = 1'b0;
    covered  = 1'b0;
    fwd_data = '0;
    ov_lo    = '0;
    ov_hi    = '0;
    for (int o = 0; o < SQ_DEPTH; o++) begin  // oldest first: the youngest wins
      fi    = sq_head[SqW-1:0] + SqW'(o);
      ov_lo = sq[fi].word == ld.addr[63:3] ? sq[fi].strb[7:0] & ld.mask : '0;
      ov_hi = sq[fi].word2 == ld.addr[63:3] ? sq[fi].strb[15:8] & ld.mask : '0;
      if (sq_id_t'(o) < older_n && (ov_lo | ov_hi) != '0) begin
        conflict = 1'b1;
        covered  = ov_lo == ld.mask || ov_hi == ld.mask;
        fwd_data = sq[fi].data;
      end
    end
  end

  // -------------------------------------------------------------- cache access
  rsp_ent_t rq[8];
  logic [2:0] rq_head, rq_tail;
  logic [3:0] rq_count;
  logic is_sc, sc_fire, ld_req, ld_fire, ld_fwd, ld_now, ld_half;
  logic st_pend, st_req, st_fire, st_half, st_split, st_last;
  sq_ent_t st;

  assign is_sc    = ld.atomic && ld.funct5 == 5'b00011;
  assign ld_req   = sel_valid && !flush.valid && !is_sc && !conflict && !rq_count[3];
  assign ld_fire  = ld_req && req_ready;
  // The result register is shared with cache responses, which cannot wait.
  assign ld_fwd   = sel_valid && !flush.valid && conflict && covered && !rsp_valid;
  assign sc_fire  = sel_valid && !flush.valid && is_sc && !rsp_valid;
  assign ld_now   = ld_fwd || sc_fire;

  assign st       = sq[sq_head[SqW-1:0]];
  assign st_pend  = sq_head != sq_cmt;
  assign st_req   = !ld_req && st_pend && st.strb != '0;
  assign st_fire  = st_req && req_ready;
  assign st_split = st.strb[15:8] != '0;
  assign st_last  = (st_fire && (!st_split || st_half)) || (st_pend && st.strb == '0);

  assign req_valid = ld_req || st_req;
  assign req_we    = !ld_req;
  assign req_unc   = ld_req && ld.io;
  assign req_wdata = st.data;
  assign req_wstrb = st_half ? st.strb[15:8] : st.strb[7:0];
  assign req_addr  = {ld_req ? (ld_half ? ld.word2 : ld.addr[63:3])
                             : (st_half ? st.word2 : st.word), 3'b000};

  // ------------------------------------------------------------------- atomics
  // The reservation is the exact address of the last LR. Nothing but an SC
  // ends it: no other agent writes to this memory.
  logic resv_valid, resv_hit, amo_calc, amo_w;
  logic [63:0] resv_addr, amo_rs2, amo_result, amo_new;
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
  assign amo_rs2 = !amo_w ? st.data
                 : st.strb[0] ? {{32{st.data[31]}}, st.data[31:0]}
                              : {{32{st.data[63]}}, st.data[63:32]};
  rv_amo_alu u_amo (.funct5(amo_op), .mem(wb_data), .rs2(amo_rs2), .result(amo_result));
  assign amo_new = amo_w ? {2{amo_result[31:0]}} : amo_result;

  // ------------------------------------------------------------------- results
  rsp_ent_t re;
  logic rsp_live;
  logic [63:0] first, raw, res;
  logic [2:0] res_f3;

  assign re       = rq[rq_head];
  assign rsp_live = rsp_valid && !re.dead && !re.part && !killed(flush, re.rob, rob_head);

  always_comb begin
    if (sc_fire) raw = {63'b0, !resv_hit};
    else if (ld_fwd) raw = 64'({2{fwd_data}} >> {ld.addr[2:0], 3'b000});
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

  assign wb_next_we   = ld_now ? ld.rd_we : rsp_live && re.rd_we;
  assign wb_next_pdst = ld_now ? ld.pdst : re.pdst;

  always_ff @(posedge clk) begin
    wb_we   <= wb_next_we;
    wb_pdst <= wb_next_pdst;
    wb_rob  <= ld_now ? ld.rob : re.rob;
    wb_data <= res;
    if (rsp_valid && re.part) first <= rsp_rdata;
    for (int i = 0; i < 8; i++) if (killed(flush, rq[i].rob, rob_head)) rq[i].dead <= 1'b1;
    if (ld_fire)
      rq[rq_tail] <= {1'b0, ld.split && !ld_half, ld_half, ld.atomic && ld.funct5 != 5'b00010, ld.fp,
                      ld.funct3, ld.addr[2:0], ld.rob,
                      ld.pdst, ld.rd_we};
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      lq_head  <= '0;
      lq_tail  <= '0;
      sq_head  <= '0;
      sq_tail  <= '0;
      sq_cmt   <= '0;
      lq_known <= '0;
      lq_done  <= '0;
      sq_known <= '0;
      ld_half  <= 1'b0;
      st_half  <= 1'b0;
      rq_head  <= '0;
      rq_tail  <= '0;
      rq_count <= '0;
      wb_valid <= 1'b0;
      amo_calc <= 1'b0;
    end else begin
      wb_valid <= ld_now || rsp_live;
      amo_calc <= rsp_live && re.amo;

      if (agu_valid && agu_op.store && !agu_op.load) sq_known[agu_op.sq[SqW-1:0]] <= 1'b1;
      if (sc_fire || amo_calc) sq_known[sq_head[SqW-1:0]] <= 1'b1;
      if (agu_valid && agu_op.load) begin
        lq_known[agu_op.lq[LqW-1:0]] <= 1'b1;
        lq_done[agu_op.lq[LqW-1:0]]  <= agu_fault;
      end
      if (ld_fire) ld_half <= ld.split && !ld_half;
      if (ld_now || (ld_fire && (!ld.split || ld_half))) lq_done[sel] <= 1'b1;
      if (st_fire) st_half <= st_split && !st_half;

      // New entries, at most one per slot
      if (disp_load[0]) lq_known[lq_tail[LqW-1:0]] <= 1'b0;
      if (disp_load[1]) lq_known[lq_tail[LqW-1:0] + LqW'(disp_load[0])] <= 1'b0;
      if (disp_store[0]) sq_known[sq_tail[SqW-1:0]] <= 1'b0;
      if (disp_store[1]) sq_known[sq_tail[SqW-1:0] + SqW'(disp_store[0])] <= 1'b0;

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

      if (ld_fire) rq_tail <= rq_tail + 1'b1;
      if (rsp_valid) rq_head <= rq_head + 1'b1;
      rq_count <= rq_count + 4'(ld_fire) - 4'(rsp_valid);
    end
  end

  logic unused;
  assign unused = &{1'b0, agu_op};

  assert property (@(posedge clk) disable iff (!rst_n) lq_count <= lq_id_t'(LQ_DEPTH));
  assert property (@(posedge clk) disable iff (!rst_n) sq_count <= sq_id_t'(SQ_DEPTH));
  // An atomic changes its store before that store can be written.
  assert property (@(posedge clk) disable iff (!rst_n)
                   sc_fire || amo_calc |-> sq_count != '0 && !st_pend);
  assert property (@(posedge clk) disable iff (!rst_n) rsp_valid |-> rq_count != '0);
  assert property (@(posedge clk) disable iff (!rst_n)
                   sq_id_t'(sq_cmt - sq_head) <= sq_count);
  // A device register may change when it is read.
  assert property (@(posedge clk) disable iff (!rst_n)
                   req_unc |-> ld.rob == rob_head && ld.sq == sq_head);
endmodule
