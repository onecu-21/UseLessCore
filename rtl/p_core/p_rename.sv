// Register renaming: map table, free list, ready bits and branch checkpoints.
//
// A checkpoint holds the map right after a branch, so a misprediction is
// undone in one cycle. Traps restore the committed map instead. A checkpoint is
// free again when its branch and all before it are resolved. The caller
// renames at most BPORTS checkpointed instructions per cycle.
module p_rename
  import p_pkg::*;
(
    input  logic             clk,
    input  logic             rst_n,
    input  flush_t           flush,

    output logic             ok,       // resources for any DW instructions
    input  logic [DW-1:0]    valid,    // no gaps
    input  areg_t [DW-1:0]   rs1,
    input  areg_t [DW-1:0]   rs2,
    input  areg_t [DW-1:0]   rs3,
    input  areg_t [DW-1:0]   rd,
    input  logic [DW-1:0]    rd_we,
    input  logic [DW-1:0]    ckpt,
    input  lq_id_t [DW-1:0]  lq_next,  // queue tails after each instruction
    input  sq_id_t [DW-1:0]  sq_next,
    output preg_t [DW-1:0]   ps1,
    output preg_t [DW-1:0]   ps2,
    output preg_t [DW-1:0]   ps3,
    output preg_t [DW-1:0]   pdst,
    output preg_t [DW-1:0]   pold,
    output logic [DW-1:0]    rdy1,
    output logic [DW-1:0]    rdy2,
    output logic [DW-1:0]    rdy3,
    output ck_id_t [DW-1:0]  ck,

    input  logic [WAKES-1:0] wake_valid,
    input  preg_t [WAKES-1:0] wake_preg,
    input  logic [LPORTS-1:0] cancel,  // these registers are not ready after all
    input  preg_t [LPORTS-1:0] cancel_preg,

    input  logic [DW-1:0]    cmt_we,   // committing register writes
    input  areg_t [DW-1:0]   cmt_rd,
    input  preg_t [DW-1:0]   cmt_pdst,
    input  preg_t [DW-1:0]   cmt_pold,

    input  logic [BPORTS-1:0] res_valid,  // these branches will not flush any more
    input  ck_id_t [BPORTS-1:0] res_ck,

    output lq_id_t           flush_lq,  // queue tails to restore
    output sq_id_t           flush_sq,
    output logic             all_free   // no renamed register is in flight
);
  typedef preg_t [AREGS-1:0] map_t;
  typedef logic [$clog2(FREE_DEPTH):0] fl_ptr_t;
  localparam int unsigned FlW = $clog2(FREE_DEPTH);
  localparam int unsigned CkW = $clog2(CKPTS);

  typedef struct packed {
    map_t    rat;
    fl_ptr_t fl_head;
    lq_id_t  lq;
    sq_id_t  sq;
  } ckpt_t;

  map_t rat, crat, crat_n;
  map_t [DW-1:0] rats;  // after each slot
  preg_t free_list[FREE_DEPTH];
  fl_ptr_t fl_head, fl_chead, fl_chead_n, fl_tail;  // chead: committed
  fl_ptr_t [DW-1:0] fl_heads;
  fl_ptr_t fl_tail_n;
  ck_id_t ck_head_n;
  logic [CKPTS-1:0] ck_done;
  logic [DW-1:0][FlW-1:0] free_at;
  ckpt_t ckpts[CKPTS];
  ckpt_t restore;
  ck_id_t ck_head, ck_tail;
  logic [PREGS-1:0] ready, ready_n;
  logic [DW-1:0] we;

  assign we       = valid & rd_we;
  assign ok       = fl_ptr_t'(fl_tail - fl_head) >= fl_ptr_t'(DW)
                 && ck_id_t'(ck_tail - ck_head) <= ck_id_t'(CKPTS - BPORTS);

  // Slots go in order. So a slot may count on all slots before it, and nothing
  // but the new state has to wait for `valid`.
  preg_t [DW-1:0] fresh;             // the next free registers
  logic [DW:0][$clog2(DW+1)-1:0] used;  // of them, before each slot
  ck_id_t ck_tail_n;
  always_comb begin
    ck_tail_n = ck_tail;
    for (int i = 0; i < DW; i++) begin
      ck[i]     = ck_tail_n;
      ck_tail_n = ck_tail_n + ck_id_t'(valid[i] && ckpt[i]);
    end
  end
  always_comb begin
    map_t m;
    m    = rat;
    used = '0;
    for (int i = 0; i < DW; i++) fresh[i] = free_list[fl_head[FlW-1:0] + FlW'(i)];
    for (int i = 0; i < DW; i++) begin
      pdst[i]   = fresh[used[i][$clog2(DW)-1:0]];
      used[i+1] = used[i] + ($clog2(DW + 1))'(rd_we[i]);
      ps1[i]    = rat[rs1[i]];
      ps2[i]    = rat[rs2[i]];
      ps3[i]    = rat[rs3[i]];
      pold[i]   = rat[rd[i]];
      for (int j = 0; j < i; j++) begin
        if (rd_we[j] && rd[j] == rs1[i]) ps1[i] = pdst[j];
        if (rd_we[j] && rd[j] == rs2[i]) ps2[i] = pdst[j];
        if (rd_we[j] && rd[j] == rs3[i]) ps3[i] = pdst[j];
        if (rd_we[j] && rd[j] == rd[i]) pold[i] = pdst[j];
      end
      if (rd_we[i]) m[rd[i]] = pdst[i];
      rats[i]     = m;
      fl_heads[i] = fl_head + fl_ptr_t'(used[i+1]);
    end
  end

  always_comb begin
    ready_n = ready;
    for (int i = 0; i < WAKES; i++) if (wake_valid[i]) ready_n[wake_preg[i]] = 1'b1;
    for (int i = 0; i < LPORTS; i++) if (cancel[i]) ready_n[cancel_preg[i]] = 1'b0;
    for (int i = 0; i < DW; i++) begin
      rdy1[i] = ready_n[ps1[i]];
      rdy2[i] = ready_n[ps2[i]];
      rdy3[i] = ready_n[ps3[i]];
    end
    // Results of the slots before cannot be ready yet; old ready bits may still
    // be set.
    for (int i = 0; i < DW; i++) begin
      for (int j = 0; j < i; j++) begin
        if (rd_we[j] && ps1[i] == pdst[j]) rdy1[i] = 1'b0;
        if (rd_we[j] && ps2[i] == pdst[j]) rdy2[i] = 1'b0;
        if (rd_we[j] && ps3[i] == pdst[j]) rdy3[i] = 1'b0;
      end
      if (we[i]) ready_n[pdst[i]] = 1'b0;
    end
  end

  // The committed map including this cycle's commits
  always_comb begin
    crat_n      = crat;
    fl_chead_n  = fl_chead;
    fl_tail_n   = fl_tail;
    free_at     = '0;
    for (int i = 0; i < DW; i++) begin
      if (cmt_we[i]) crat_n[cmt_rd[i]] = cmt_pdst[i];
      fl_chead_n    = fl_chead_n + fl_ptr_t'(cmt_we[i]);
      free_at[i]    = fl_tail_n[FlW-1:0];
      fl_tail_n     = fl_tail_n + fl_ptr_t'(cmt_we[i]);
    end
  end

  always_comb begin
    ck_head_n = ck_head;
    for (int i = 0; i < DW; i++)
      if (ck_head_n != ck_tail && ck_done[ck_head_n[CkW-1:0]]) ck_head_n = ck_head_n + 1'b1;
  end

  assign restore  = ckpts[flush.ck[CkW-1:0]];
  assign flush_lq = restore.lq;
  assign flush_sq = restore.sq;
  assign all_free = fl_ptr_t'(fl_tail - fl_head) == fl_ptr_t'(FREE_DEPTH);

  always_ff @(posedge clk) begin
    for (int i = 0; i < DW; i++)
      if (valid[i] && ckpt[i]) ckpts[ck[i][CkW-1:0]] <= {rats[i], fl_heads[i], lq_next[i], sq_next[i]};
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < AREGS; i++) begin
        rat[i]  <= preg_t'(i);
        crat[i] <= preg_t'(i);
      end
      for (int i = 0; i < FREE_DEPTH; i++) free_list[i] <= preg_t'(AREGS + i);
      fl_head  <= '0;
      fl_chead <= '0;
      fl_tail  <= fl_ptr_t'(FREE_DEPTH);
      ck_head  <= '0;
      ck_tail  <= '0;
      ck_done  <= '0;
      ready    <= '1;
    end else begin
      ready <= ready_n;

      // Commit: the old mapping can never be needed again.
      crat <= crat_n;
      for (int i = 0; i < DW; i++) if (cmt_we[i]) free_list[free_at[i]] <= cmt_pold[i];
      fl_tail  <= fl_tail_n;
      fl_chead <= fl_chead_n;
      ck_head  <= ck_head_n;
      for (int i = 0; i < DW; i++) if (valid[i] && ckpt[i]) ck_done[ck[i][CkW-1:0]] <= 1'b0;
      for (int k = 0; k < BPORTS; k++) if (res_valid[k]) ck_done[res_ck[k][CkW-1:0]] <= 1'b1;
      // Not before its flush, for those after it may be resolved already.
      if (flush.valid && !flush.all) ck_done[flush.ck[CkW-1:0]] <= 1'b1;

      if (flush.valid && flush.all) begin
        rat     <= crat_n;
        fl_head <= fl_chead_n;
        ck_tail <= ck_head_n;
      end else if (flush.valid) begin
        rat     <= restore.rat;
        fl_head <= restore.fl_head;
        ck_tail <= flush.ck + 1'b1;
      end else begin
        for (int i = 0; i < DW; i++) begin
          if (valid[i]) begin
            rat     <= rats[i];
            fl_head <= fl_heads[i];
          end
        end
        ck_tail <= ck_tail_n;
      end
    end
  end

  logic unused;
  assign unused = &{1'b0, flush};

  assert property (@(posedge clk) disable iff (!rst_n)
                   fl_ptr_t'(fl_tail - fl_head) <= fl_ptr_t'(FREE_DEPTH));
  assert property (@(posedge clk) disable iff (!rst_n) $countones(valid & ckpt) <= BPORTS);
  assert property (@(posedge clk) disable iff (!rst_n) ck_id_t'(ck_tail - ck_head) <= ck_id_t'(CKPTS));
endmodule
