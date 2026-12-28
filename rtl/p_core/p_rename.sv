// Register renaming: map table, free list, ready bits and branch checkpoints.
//
// A checkpoint holds the map right after a branch, so a misprediction is
// undone in one cycle. Traps restore the committed map instead. The caller
// renames at most one checkpointed instruction per cycle.
module p_rename
  import p_pkg::*;
(
    input  logic             clk,
    input  logic             rst_n,
    input  flush_t           flush,

    output logic             ok,       // resources for any two instructions
    input  logic [1:0]       valid,    // slot 1 only together with slot 0
    input  areg_t [1:0]      rs1,
    input  areg_t [1:0]      rs2,
    input  areg_t [1:0]      rs3,
    input  areg_t [1:0]      rd,
    input  logic [1:0]       rd_we,
    input  logic [1:0]       ckpt,
    input  lq_id_t [1:0]     lq_next,  // queue tails after each instruction
    input  sq_id_t [1:0]     sq_next,
    output preg_t [1:0]      ps1,
    output preg_t [1:0]      ps2,
    output preg_t [1:0]      ps3,
    output preg_t [1:0]      pdst,
    output preg_t [1:0]      pold,
    output logic [1:0]       rdy1,
    output logic [1:0]       rdy2,
    output logic [1:0]       rdy3,
    output ck_id_t           ck,

    input  logic [3:0]       wake_valid,
    input  preg_t [3:0]      wake_preg,
    input  logic             cancel,   // this register is not ready after all
    input  preg_t            cancel_preg,

    input  logic [1:0]       cmt_we,   // committing register writes
    input  areg_t [1:0]      cmt_rd,
    input  preg_t [1:0]      cmt_pdst,
    input  preg_t [1:0]      cmt_pold,
    input  logic [1:0]       cmt_ck,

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

  map_t rat, crat, crat_n, rat0, rat1;
  preg_t free_list[FREE_DEPTH];
  fl_ptr_t fl_head, fl_chead, fl_chead_n, fl_tail, fl_head0, fl_head1;  // chead: committed
  ckpt_t ckpts[CKPTS];
  ckpt_t restore;
  ck_id_t ck_head, ck_tail;
  logic [PREGS-1:0] ready, ready_n;
  logic [1:0] we;

  assign we       = valid & rd_we;
  assign fl_head0 = fl_head + fl_ptr_t'(we[0]);
  assign fl_head1 = fl_head0 + fl_ptr_t'(we[1]);
  assign pdst[0]  = free_list[fl_head[FlW-1:0]];
  assign pdst[1]  = free_list[fl_head0[FlW-1:0]];
  assign ok       = fl_ptr_t'(fl_tail - fl_head) >= fl_ptr_t'(2)
                 && ck_id_t'(ck_tail - ck_head) < ck_id_t'(CKPTS);
  assign ck       = ck_tail;

  always_comb begin
    rat0 = rat;
    if (we[0]) rat0[rd[0]] = pdst[0];
    rat1 = rat0;
    if (we[1]) rat1[rd[1]] = pdst[1];
  end

  // Slot 1 reads the map that already contains slot 0's destination.
  assign ps1  = {rat0[rs1[1]], rat[rs1[0]]};
  assign ps2  = {rat0[rs2[1]], rat[rs2[0]]};
  assign ps3  = {rat0[rs3[1]], rat[rs3[0]]};
  assign pold = {rat0[rd[1]], rat[rd[0]]};

  always_comb begin
    ready_n = ready;
    for (int i = 0; i < 4; i++) if (wake_valid[i]) ready_n[wake_preg[i]] = 1'b1;
    if (cancel) ready_n[cancel_preg] = 1'b0;
    for (int i = 0; i < 2; i++) begin
      rdy1[i] = ready_n[ps1[i]];
      rdy2[i] = ready_n[ps2[i]];
      rdy3[i] = ready_n[ps3[i]];
    end
    // Slot 0's result cannot be ready yet; its old ready bit may still be set.
    if (we[0] && ps1[1] == pdst[0]) rdy1[1] = 1'b0;
    if (we[0] && ps2[1] == pdst[0]) rdy2[1] = 1'b0;
    if (we[0] && ps3[1] == pdst[0]) rdy3[1] = 1'b0;
    if (we[0]) ready_n[pdst[0]] = 1'b0;
    if (we[1]) ready_n[pdst[1]] = 1'b0;
  end

  // The committed map including this cycle's commits
  always_comb begin
    crat_n = crat;
    if (cmt_we[0]) crat_n[cmt_rd[0]] = cmt_pdst[0];
    if (cmt_we[1]) crat_n[cmt_rd[1]] = cmt_pdst[1];
  end
  assign fl_chead_n = fl_chead + fl_ptr_t'(cmt_we[0]) + fl_ptr_t'(cmt_we[1]);

  assign restore  = ckpts[flush.ck[CkW-1:0]];
  assign flush_lq = restore.lq;
  assign flush_sq = restore.sq;
  assign all_free = fl_ptr_t'(fl_tail - fl_head) == fl_ptr_t'(FREE_DEPTH);

  always_ff @(posedge clk) begin
    if (valid[0] && ckpt[0]) ckpts[ck_tail[CkW-1:0]] <= {rat0, fl_head0, lq_next[0], sq_next[0]};
    if (valid[1] && ckpt[1]) ckpts[ck_tail[CkW-1:0]] <= {rat1, fl_head1, lq_next[1], sq_next[1]};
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
      ready    <= '1;
    end else begin
      ready <= ready_n;

      // Commit: the old mapping can never be needed again.
      crat <= crat_n;
      if (cmt_we[0]) free_list[fl_tail[FlW-1:0]] <= cmt_pold[0];
      if (cmt_we[1]) free_list[fl_tail[FlW-1:0] + FlW'(cmt_we[0])] <= cmt_pold[1];
      fl_tail  <= fl_tail + fl_ptr_t'(cmt_we[0]) + fl_ptr_t'(cmt_we[1]);
      fl_chead <= fl_chead_n;
      ck_head  <= ck_head + ck_id_t'(cmt_ck[0]) + ck_id_t'(cmt_ck[1]);

      if (flush.valid && flush.all) begin
        rat     <= crat_n;
        fl_head <= fl_chead_n;
        ck_tail <= ck_head + ck_id_t'(cmt_ck[0]) + ck_id_t'(cmt_ck[1]);
      end else if (flush.valid) begin
        rat     <= restore.rat;
        fl_head <= restore.fl_head;
        ck_tail <= flush.ck + 1'b1;
      end else begin
        rat     <= rat1;
        fl_head <= fl_head1;
        ck_tail <= ck_tail + ck_id_t'((valid & ckpt) != '0);
      end
    end
  end

  logic unused;
  assign unused = &{1'b0, flush};

  assert property (@(posedge clk) disable iff (!rst_n)
                   fl_ptr_t'(fl_tail - fl_head) <= fl_ptr_t'(FREE_DEPTH));
  assert property (@(posedge clk) disable iff (!rst_n) !(&(valid & ckpt)));
endmodule
