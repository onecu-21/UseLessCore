// P-core: six-wide, out of order, with physical register renaming.
//
//   fetch     p_fetch + instruction cache, into a buffer
//   decode    p_decode, into the uop queue
//   dispatch  p_rename; reserves ROB, issue queue and load/store queue entries
//   issue     p_iq: six integer ports, two for loads, one for stores, two for
//             floating point
//   read      physical registers, with bypass from the integer ports
//   execute   ALUs, branches (ports 0 and 3), CSRs (port 0), multiply and divide
//             (port 1), address generation (memory ports), then address checks
//   commit    in order, up to six per cycle; stores reach the cache after it
//
// CSR instructions, trap returns, WFI and fences run alone: they wait for an
// empty ROB and hold back everything younger until they commit. So the mode
// and the CSRs never change while other instructions are in flight.
//
// A FENCE that has to wait for earlier stores does so at commit. Younger loads may run
// before that: like all loads, they run again if their line changes before they commit.
//
// An interrupt replaces the instruction it finds at dispatch, and is taken
// like an exception when that instruction would commit.
module p_core
  import rv_pkg::*;
  import rv_fp_pkg::fflags_t;
  import p_pkg::*;
#(
    parameter logic [63:0] RESET_PC = 64'h8000_0000,
    // Regions: see in_region for the rules. Any other address faults.
    parameter logic [63:0] RAM_BASE = 64'h8000_0000,
    parameter logic [63:0] RAM_SIZE = 64'h20_0000,
    // Instructions may also come from here, for a boot ROM
    parameter logic [63:0] ROM_BASE = RAM_BASE,
    parameter logic [63:0] ROM_SIZE = RAM_SIZE,
    parameter regions_t IO_BASE  = {IO_REGIONS{64'h0200_0000}},  // device registers
    parameter regions_t IO_SIZE  = {IO_REGIONS{64'h1_0000}}
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [63:0] hart_id,  // mhartid

    input  logic        irq_m_soft,
    input  logic        irq_m_timer,
    input  logic        irq_m_ext,
    input  logic        irq_s_ext,
    input  logic [63:0] mtime,

    // Memory ports: instruction fetch, data, and page table walks
    output logic        i_req_valid,
    input  logic        i_req_ready,
    output logic [63:0] i_req_addr,
    input  logic        i_rsp_valid,
    input  logic [63:0] i_rsp_rdata,

    output logic        w_req_valid,
    input  logic        w_req_ready,
    output logic [63:0] w_req_addr,
    input  logic        w_rsp_valid,
    input  logic [63:0] w_rsp_rdata,

    output logic        d_req_valid,
    input  logic        d_req_ready,
    output logic        d_req_we,
    output logic [63:0] d_req_addr,
    output logic [63:0] d_req_wdata,
    output logic [ 7:0] d_req_wstrb,   // for reads from devices the bytes that are wanted
    output logic        d_req_atomic,  // LR, or with d_req_we an AMO or SC
    output logic [ 4:0] d_req_funct5,
    output logic        d_req_track,   // from now on there must be a probe before the line changes
    input  logic        d_rsp_valid,
    input  logic [63:0] d_rsp_rdata,

    // Probes: the data cache drops this line, then `ready` comes. The memory may
    // not make it wait for anything.
    input  logic        prb_valid,
    output logic        prb_ready,
    input  logic [63:6] prb_line
);
  localparam int unsigned RobW = $clog2(ROB_DEPTH);

  flush_t flush;
  redirect_t flush_to, d_redirect_to;

  priv_e prv, data_prv;
  logic tvm, tw, tsr, irq_now, irq_valid, wfi_wake;
  logic [3:0] irq_cause_now, irq_cause;
  pmp_t [PMP_ENTRIES-1:0] pmp;
  rob_id_t rob_head, rob_tail, rob_count;

  // -------------------------------------------------------- fetch and decode
  logic d_redirect, fe_redirect;
  ras_ptr_t ret_ptr;
  logic [63:1] ret_addr;
  train_t d_train;
  train_t [BPORTS-1:0] x_train;

  logic ic_req_valid, ic_req_ready, ic_req_err, ic_rsp_valid, ic_rsp_err;
  logic [63:0] ic_req_addr;
  logic [FETCH_W-1:0][15:0] ic_rsp_rdata;
  logic [FETCH_W-1:0] f_push;
  logic [DW-1:0] ib_valid, uq_push, uq_valid;
  logic [$clog2(DW+1)-1:0] ib_pop, uq_pop;
  fitem_t [FETCH_W-1:0] f_data;
  finfo_t f_info;
  finstr_t [DW-1:0] ib_data;
  block_t f_block;
  logic f_valid, ib_room, rvc_en;
  logic [$clog2(BLKQ_DEPTH):0] blkq_count;
  dop_t [DW-1:0] d_data, uq_data;
  uop_t [DW-1:0] u;
  logic uq_room, ic_inval;

  // Mispredicted branch, one cycle after it executed
  typedef struct packed {
    logic      valid;
    rob_id_t   rob;
    ck_id_t    ck;
    redirect_t to;
  } br_t;
  br_t br;

  assign fe_redirect = flush.valid || d_redirect;

  // ----------------------------------------------------- address translation
  logic sv39, sum, mxr, tlb_flush;
  logic [55:12] satp_ppn;
  logic f_xlate, d_xlate;
  assign f_xlate   = sv39 && prv != PRV_M;
  assign d_xlate   = sv39 && data_prv != PRV_M;
  assign tlb_flush = c_valid[0] && c_ent[0].resync;

  logic f_walk, d_walk, f_walked, d_walked, walk_pf, walk_af;
  tlb_ent_t walk_ent;
  logic [63:0] f_va, f_pa;
  logic [38:12] d_walk_vpn;
  logic walk_pmp_req, walk_pmp_ok;
  rv_pmp u_walk_pmp (
      .pmp, .lo(w_req_addr[55:6]), .hi(w_req_addr[11:6]), .r(1'b1), .w(1'b0), .x(1'b0), .m_mode(1'b0),
      .ok(walk_pmp_ok)
  );
  rv_ptw #(
      .RAM_BASE(RAM_BASE), .RAM_SIZE(RAM_SIZE)
  ) u_ptw (
      .clk, .rst_n, .flush(tlb_flush), .root(satp_ppn), .pmp_req(walk_pmp_req), .pmp_ok(walk_pmp_ok),
      .i_req(f_walk), .i_vpn(f_va[38:12]), .d_req(d_walk), .d_vpn(d_walk_vpn),
      .i_done(f_walked), .d_done(d_walked), .ent(walk_ent), .page_fault(walk_pf),
      .access_fault(walk_af),
      .m_req_valid(w_req_valid), .m_req_ready(w_req_ready), .m_req_addr(w_req_addr),
      .m_rsp_valid(w_rsp_valid), .m_rsp_rdata(w_rsp_rdata)
  );

  function automatic logic canonical(input logic [63:38] va);
    return va == '0 || va == '1;
  endfunction

  // A walk that ends in a fault leaves no TLB entry. Its result is kept here
  // for the access that waits for it.
  typedef struct packed {
    logic         valid;
    logic [38:12] vpn;
    logic         page_fault;
  } walk_fault_t;
  walk_fault_t f_wf;

  // Fetch address: translation, then PMP and range check, all in the cycle in
  // which the request goes to the cache. The request waits for a TLB miss.
  logic f_req_valid, f_req_ready, f_hit, f_perm, f_wf_hit, f_known, f_pf, f_pmp_ok;
  logic [55:12] f_ppn;
  rv_tlb #(
      .ENTRIES(ITLB_DEPTH)
  ) u_itlb (
      .clk, .rst_n, .flush(tlb_flush), .vpn(f_va[38:12]), .w(1'b0), .x(1'b1),
      .s_mode(prv == PRV_S), .sum, .mxr, .hit(f_hit), .fault(f_perm), .ppn(f_ppn),
      .fill(f_walked && !walk_pf && !walk_af), .fill_ent(walk_ent)
  );
  assign f_wf_hit     = f_wf.valid && f_wf.vpn == f_va[38:12];
  assign f_known      = !f_xlate || !canonical(f_va[63:38]) || f_hit || f_wf_hit;
  assign f_pf         = f_xlate && (!canonical(f_va[63:38]) || (f_hit ? f_perm : f_wf.page_fault));
  assign f_pa         = f_xlate ? {8'b0, f_ppn, f_va[11:0]} : f_va;
  assign f_walk       = f_req_valid && !f_known;
  assign ic_req_valid = f_req_valid && f_known;
  assign f_req_ready  = ic_req_ready && f_known;
  assign ic_req_addr  = f_pa;
  assign ic_req_err   = f_pf || (f_xlate && !f_hit) || !f_pmp_ok || !(in_region(f_pa, RAM_BASE, RAM_SIZE) || in_region(f_pa, ROM_BASE, ROM_SIZE));

  rv_pmp u_fetch_pmp (
      .pmp, .lo(f_pa[55:6]), .hi(f_pa[11:6]), .r(1'b0), .w(1'b0), .x(1'b1),
      .m_mode(prv == PRV_M), .ok(f_pmp_ok)
  );

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      f_wf <= '0;
    end else begin
      if (flush.valid && flush.all) f_wf.valid <= 1'b0;
      else if (f_walked && (walk_pf || walk_af)) f_wf <= {1'b1, walk_ent.vpn, walk_pf};
    end
  end

  // The predictor learns one jump per cycle. More of them wait here: first come
  // those that waited, then those from the integer pipes, then one that decode
  // has found. If there are too many, the last ones are forgotten.
  localparam int unsigned TRAINS = 4;
  localparam int unsigned TrainIn = TRAINS + BPORTS + 1;
  train_t [TRAINS-1:0] t_wait, t_wait_n;
  train_t [TrainIn-1:0] t_all;
  train_t t_now;
  always_comb begin
    logic [$clog2(TrainIn+1)-1:0] n;
    t_all    = {d_train, x_train, t_wait};
    t_now    = '0;
    t_wait_n = '0;
    n        = '0;
    for (int i = 0; i < TrainIn; i++) begin
      if (t_all[i].valid) begin
        if (n == '0) t_now = t_all[i];
        for (int w = 0; w < TRAINS; w++) if (n == ($clog2(TrainIn + 1))'(w + 1)) t_wait_n[w] = t_all[i];
        n = n + 1'b1;
      end
    end
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) t_wait <= '0;
    else t_wait <= t_wait_n;
  end

  p_fetch #(
      .RESET_PC(RESET_PC)
  ) u_fetch (
      .clk, .rst_n,
      .redirect(fe_redirect), .redirect_to(flush.valid ? flush_to : d_redirect_to),
      .train(t_now), .ret_ptr, .ret_addr,
      .req_valid(f_req_valid), .req_ready(f_req_ready), .req_addr(f_va), .req_page_fault(f_pf),
      .rsp_valid(ic_rsp_valid), .rsp_rdata(ic_rsp_rdata), .rsp_err(ic_rsp_err),
      .out_valid(f_valid), .out(f_block), .out_count(blkq_count)
  );

  p_align u_align (
      .clk, .rst_n, .flush(fe_redirect), .rvc_en, .in_valid(f_valid), .in(f_block),
      .count(blkq_count), .out_room(ib_room), .push(f_push), .out(f_data), .out_info(f_info)
  );

  logic ic_wr_idle, ic_m_we;
  logic [63:0] ic_m_wdata;
  logic [7:0] ic_m_wstrb;
  logic [8:0] ic_nc;
  rv_cache #(
      .WORDS(FETCH_W / 4)
  ) u_icache (
      .clk, .rst_n, .inval(ic_inval), .wr_idle(ic_wr_idle),
      .req_valid(ic_req_valid), .req_ready(ic_req_ready), .req_we(1'b0), .req_unc(1'b0),
      .req_err(ic_req_err),
      .req_addr(ic_req_addr), .req_wdata('0), .req_wstrb('0),
      .rsp_valid(ic_rsp_valid), .rsp_rdata(ic_rsp_rdata), .rsp_err(ic_rsp_err),
      .m_req_valid(i_req_valid), .m_req_ready(i_req_ready), .m_req_we(ic_m_we),
      .m_req_addr(i_req_addr), .m_req_wdata(ic_m_wdata), .m_req_wstrb(ic_m_wstrb),
      .m_rsp_valid(i_rsp_valid), .m_rsp_rdata(i_rsp_rdata),
      .req_atomic(1'b0), .req_funct5('0), .wr_done(ic_nc[8]), .prb_valid(1'b0), .prb_ready(ic_nc[7]), .prb_line('0),
      .m_req_atomic(ic_nc[6]), .m_req_funct5(ic_nc[5:1]), .m_req_track(ic_nc[0])
  );

  p_ibuf u_ibuf (
      .clk, .rst_n, .flush(fe_redirect), .push(f_push), .push_item(f_data), .push_info(f_info),
      .pop_n(ib_pop), .valid(ib_valid), .data(ib_data), .room(ib_room)
  );

  p_decode u_decode (
      .clk, .rst_n,
      .flush(flush.valid), .ret_ptr, .ret_addr,
      .in_valid(ib_valid), .in(ib_data), .pop_n(ib_pop),
      .out_room(uq_room), .push(uq_push), .out(d_data),
      .redirect(d_redirect), .redirect_to(d_redirect_to), .train(d_train)
  );

  /* verilator lint_off UNUSEDSIGNAL */
  logic [2*DW-1:0] uq_ahead_valid;
  dop_t [2*DW-1:0] uq_ahead;
  /* verilator lint_on UNUSEDSIGNAL */
  p_fifo #(
      .W($bits(dop_t)), .DEPTH(UOPQ_DEPTH), .IN(DW), .OUT(DW)
  ) u_uopq (
      .clk, .rst_n, .flush(flush.valid), .push(uq_push), .push_data(d_data),
      .pop_n(uq_pop), .valid(uq_valid), .data(uq_data), .room(uq_room),
      .ahead_valid(uq_ahead_valid), .ahead(uq_ahead)
  );

  // ---------------------------------------------------------------- dispatch
  logic [DW-1:0] is_exc, is_sys, is_int, is_mem, is_fp, has_ck, go, rd_we;
  logic fs_off;
  logic [2:0] frm;
  logic irq_go, sys_bad, wfi_wait, resync;
  logic res_ok, sys_ok, sys_busy, rn_ok, iqi_room, iqm_room, iqf_room, ls_room, sq_empty, st_none, dc_wr_done;
  logic [DW-1:0] is_load, is_store;
  preg_t [DW-1:0] ps1, ps2, ps3, pdst, pold;
  logic [DW-1:0] rdy1, rdy2, rdy3;
  ck_id_t [DW-1:0] ck;
  rob_id_t [DW-1:0] rob_id;
  lq_id_t lq_tail, flush_lq;
  sq_id_t sq_tail, flush_sq;
  lq_id_t [DW-1:0] lq_id, lq_next;
  sq_id_t [DW-1:0] sq_id, sq_next;
  logic [WAKES-1:0] wake_valid;
  logic [LPORTS-1:0] ld_cancel;
  preg_t [LPORTS-1:0] ld_cancel_preg;
  preg_t [WAKES-1:0] wake_preg;

  // A WFI that already sleeps completes first, so that the interrupt returns
  // to the instruction after it.
  // One cycle late. What it depends on in the core changes only while a system
  // instruction runs alone, two cycles before the next one can be dispatched, or
  // with a flush.
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) irq_valid <= 1'b0;
    else irq_valid <= irq_now;
  end
  always_ff @(posedge clk) irq_cause <= irq_cause_now;
  assign irq_go = irq_valid && !wfi_wait;
  always_comb begin
    for (int i = 0; i < DW; i++) u[i] = uq_data[i].u;
    if (irq_go) begin
      u[0].dec       = '0;
      u[0].fetch_err = 1'b0;
    end
    // Without floating-point state, or with a reserved rounding mode in frm
    for (int i = 0; i < DW; i++) begin
      if (u[i].dec.fp_any && (fs_off || (u[i].dec.fp_dyn && frm > 3'd4))) begin
        u[i].dec         = '0;
        u[i].dec.illegal = 1'b1;
      end
    end
  end

  // Instructions that the current mode may not execute. CSRs check themselves.
  assign sys_bad = (u[0].dec.mret && prv != PRV_M)
                || (u[0].dec.sret && (prv == PRV_U || (prv == PRV_S && tsr)))
                || (u[0].dec.wfi && (prv == PRV_U || (prv == PRV_S && tw)))
                || (u[0].dec.sfence && (prv == PRV_U || (prv == PRV_S && tvm)));
  // Everything fetched so far may be stale after these.
  assign resync  = u[0].dec.fence_i || u[0].dec.sfence
                || (u[0].dec.csr && (u[0].instr[31:20] == CSR_SATP || u[0].instr[31:20] == CSR_MISA || u[0].instr[31:27] == 5'h07));

  always_comb begin
    for (int i = 0; i < DW; i++) begin
      is_exc[i]   = u[i].fetch_err || u[i].dec.illegal || u[i].dec.ecall || u[i].dec.ebreak
                 || (i == 0 && (irq_go || sys_bad));
      is_sys[i]   = u[i].dec.csr || u[i].dec.mret || u[i].dec.sret || u[i].dec.wfi
                 || u[i].dec.sfence || u[i].dec.fence_i;
      is_load[i]  = u[i].dec.load;
      is_store[i] = u[i].dec.store;
      is_mem[i]   = is_load[i] || is_store[i];
      is_fp[i]    = u[i].dec.fp;
      has_ck[i]   = u[i].dec.branch || u[i].dec.jalr;
      rd_we[i]    = u[i].dec.rd_we;
      // The rest (FENCE, WFI, writes to x0) has nothing to execute.
      is_int[i]   = !is_mem[i] && !is_fp[i] && (rd_we[i] || has_ck[i] || u[i].dec.jal || u[i].dec.csr);
    end
  end

  assign rob_count = rob_tail - rob_head;
  assign res_ok = rob_count <= rob_id_t'(ROB_DEPTH - DW) && rn_ok && iqi_room && iqm_room
               && iqf_room && ls_room;
  // Trap returns wait for the stores too: one of them may clear the interrupt.
  assign sys_ok = rob_count == '0
               && ((sq_empty && dc_wr_done)
                   || !(u[0].dec.fence_i || u[0].dec.sfence || u[0].dec.mret || u[0].dec.sret))
               && (!u[0].dec.wfi || wfi_wake || sys_bad);
  // In order, with at most BPORTS checkpoints. System instructions go alone.
  always_comb begin
    logic stop;
    logic [$clog2(BPORTS+1)-1:0] branches;
    stop    = !res_ok || flush.valid || sys_busy || (is_sys[0] && !sys_ok);
    branches = '0;
    uq_pop  = '0;
    lq_next = '0;
    sq_next = '0;
    for (int i = 0; i < DW; i++) begin
      if (i > 0 && (is_sys[0] || is_sys[i] || irq_go || (has_ck[i] && branches == ($clog2(BPORTS + 1))'(BPORTS)))) stop = 1'b1;
      if (!uq_valid[i]) stop = 1'b1;
      if (has_ck[i] && branches != ($clog2(BPORTS + 1))'(BPORTS)) branches = branches + 1'b1;
      go[i]  = !stop;
      if (go[i]) uq_pop = ($clog2(DW + 1))'(i + 1);

      rob_id[i]  = rob_tail + rob_id_t'(i);
      lq_id[i]   = i == 0 ? lq_tail : lq_next[(i+DW-1)%DW];
      sq_id[i]   = i == 0 ? sq_tail : sq_next[(i+DW-1)%DW];
      lq_next[i] = lq_id[i] + lq_id_t'(is_load[i]);
      sq_next[i] = sq_id[i] + sq_id_t'(is_store[i]);
    end
  end

  logic [DW-1:0] c_valid, c_we;
  areg_t [DW-1:0] c_rd;
  preg_t [DW-1:0] c_pdst, c_pold;
  rob_ent_t [DW-1:0] c_ent;
  areg_t [DW-1:0] a_rs1, a_rs2, a_rs3, a_rd;
  always_comb begin
    for (int i = 0; i < DW; i++) begin
      a_rs1[i] = {u[i].dec.rs1_f, u[i].instr[19:15]};
      a_rs2[i] = {u[i].dec.rs2_f, u[i].instr[24:20]};
      a_rs3[i] = {1'b1, u[i].instr[31:27]};
      a_rd[i]  = {u[i].dec.rd_f, u[i].instr[11:7]};
    end
  end
  logic rn_all_free;

  p_rename u_rename (
      .clk, .rst_n, .flush, .ok(rn_ok), .valid(go),
      .rs1(a_rs1), .rs2(a_rs2), .rs3(a_rs3), .rd(a_rd), .rd_we, .ckpt(has_ck), .lq_next, .sq_next,
      .ps1, .ps2, .ps3, .pdst, .pold, .rdy1, .rdy2, .rdy3, .ck, .wake_valid, .wake_preg, .cancel(ld_cancel), .cancel_preg(ld_cancel_preg),
      .cmt_we(c_we), .cmt_rd(c_rd), .cmt_pdst(c_pdst), .cmt_pold(c_pold),
      .res_valid(b_right), .res_ck(b_ck),
      .flush_lq, .flush_sq, .all_free(rn_all_free)
  );

  // Loads that were too early once wait from then on, until all is forgotten.
  logic [WAIT_DEPTH-1:0] ld_waits;
  logic [WAIT_AGE-1:0] ld_wait_age;
  logic [$clog2(WAIT_DEPTH)-1:0] wait_at;
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [$clog2(WAIT_DEPTH)-1:0] wait_index(input logic [63:1] pc);
    return pc[1+:$clog2(WAIT_DEPTH)] ^ pc[1+$clog2(WAIT_DEPTH)+:$clog2(WAIT_DEPTH)];
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ld_waits    <= '0;
      ld_wait_age <= '0;
    end else begin
      ld_wait_age <= ld_wait_age + 1'b1;
      if (ld_wait_age == '1) ld_waits <= '0;
      if (replay && !exc.cause[0]) ld_waits[wait_at] <= 1'b1;
    end
  end

  assign wait_at = wait_index(c_ent[0].pc[63:1]);
  logic early, early_probe;  // a load has to run again
  logic no_commit;
  rob_id_t early_rob;
  iq_tag_t [DW-1:0] q_tag;
  int_op_t [DW-1:0] q_int;
  mem_op_t [DW-1:0] q_mem;
  fp_op_t [DW-1:0] q_fp;
  always_comb begin
    for (int i = 0; i < DW; i++) begin
      q_tag[i].rob        = rob_id[i];
      q_tag[i].ps1        = ps1[i];
      q_tag[i].ps2        = is_mem[i] ? '0 : ps2[i];  // the store queue fetches store data
      q_tag[i].ps3        = ps3[i];
      q_tag[i].rdy3       = rdy3[i] || !u[i].dec.use_rs3;
      q_tag[i].rdy1       = rdy1[i] || !u[i].dec.use_rs1;
      q_tag[i].rdy2       = rdy2[i] || !u[i].dec.use_rs2 || is_mem[i];
      q_tag[i].pdst       = pdst[i];
      q_tag[i].rd_we      = rd_we[i];
      q_tag[i].branch     = has_ck[i] || u[i].dec.jal || u[i].dec.csr;
      q_tag[i].late       = u[i].dec.mul || u[i].dec.div || (is_store[i] && !is_load[i]);
      q_tag[i].div        = u[i].dec.div || u[i].dec.fp_div;
      q_int[i].ck         = ck[i];
      q_int[i].u          = u[i];
      q_mem[i].imm        = u[i].dec.imm[11:0];
      q_mem[i].funct3     = u[i].instr[14:12];
      q_mem[i].load       = is_load[i];
      q_mem[i].store      = is_store[i];
      q_fp[i].instr       = u[i].instr;
      q_fp[i].rm          = u[i].dec.fp_dyn ? frm : u[i].instr[14:12];
      q_mem[i].fp         = u[i].dec.rd_f;
      q_mem[i].atomic     = u[i].dec.atomic;
      q_mem[i].funct5     = u[i].instr[31:27];
      q_mem[i].rl         = u[i].instr[25];
      q_mem[i].lq         = lq_id[i];
      q_mem[i].sq         = sq_id[i];
      q_mem[i].wait_      = ld_waits[wait_index(u[i].pc[63:1])];
    end
  end

  // ------------------------------------------------------------------- issue
  logic [IPORTS-1:0] ii_valid;
  logic [LPORTS:0] im_valid, m_hold;  // loads and atomics; the last port is for stores
  iq_tag_t [IPORTS-1:0] ii_tag;
  iq_tag_t [LPORTS:0] im_tag;
  int_op_t [IPORTS-1:0] ii_op;
  mem_op_t [LPORTS:0] im_op;
  logic md_next_valid, div_busy, div_unit_busy;
  preg_t md_next_pdst;

  // Integer queues with two ports each: queue 0 feeds ports 0 and 2, queue 1 ports
  // 3 and 1 with the multiplier, queue 2 ports 4 and 5. Instructions take turns, but
  // pass over a queue that holds many more than another one. Only the first two
  // take branches.
  typedef logic [$clog2(IQS)-1:0] qsel_t;
  logic [IQS-1:0] iq_room;
  logic [IQS-1:0][$clog2(IQ_INT+1)-1:0] iq_used;
  logic [IQS-1:0] iq_long, iq_long_n;
  logic iq_alt;
  qsel_t iq_turn, iq_turn_n;
  qsel_t [DW-1:0] to_q;
  function automatic qsel_t iq_next(input qsel_t q);
    return 32'(q) == IQS - 1 ? '0 : q + 1'b1;
  endfunction
  assign iqi_room = iq_room == '1;
  always_comb begin
    iq_turn_n = iq_turn;
    for (int i = 0; i < DW; i++) begin
      to_q[i] = iq_turn_n;
      for (int k = 1; k < IQS; k++) if (iq_long[to_q[i]]) to_q[i] = iq_next(to_q[i]);
      if (has_ck[i] || u[i].dec.jal) to_q[i] = iq_turn_n > qsel_t'(1) ? qsel_t'(iq_alt) : iq_turn_n;
      if (u[i].dec.csr) to_q[i] = '0;
      if (u[i].dec.mul || u[i].dec.div) to_q[i] = qsel_t'(1);
      if (is_int[i]) iq_turn_n = iq_next(to_q[i]);
    end
  end
  always_comb begin
    iq_long_n = '0;
    for (int q = 0; q < IQS; q++)
      for (int o = 0; o < IQS; o++)
        if ({1'b0, iq_used[q]} > {1'b0, iq_used[o]} + ($clog2(IQ_INT + 1) + 1)'(4)) iq_long_n[q] = 1'b1;
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      iq_long <= '0;
      iq_turn <= '0;
      iq_alt  <= 1'b0;
    end else begin
      iq_long <= iq_long_n;
      iq_turn <= iq_turn_n;
      iq_alt  <= !iq_alt;
    end
  end
  for (genvar q = 0; q < IQS; q++) begin : g_iq_int
    localparam int unsigned P0 = q == 0 ? 0 : q == 1 ? 3 : 2 * q;
    localparam int unsigned P1 = q == 0 ? 2 : q == 1 ? 1 : 2 * q + 1;
    logic [DW-1:0] mine;
    always_comb for (int i = 0; i < DW; i++) mine[i] = go[i] && is_int[i] && to_q[i] == qsel_t'(q);
    logic [1:0] v;
    iq_tag_t [1:0] t;
    int_op_t [1:0] o;
    p_iq #(
        .DEPTH(IQ_INT), .PW($bits(int_op_t)), .PORTS(2)
    ) u_iq (
        .clk, .rst_n, .flush, .rob_head, .room(iq_room[q]), .used(iq_used[q]),
        .port1_booked(q == 1 && md_next_valid), .div_busy, .hold('0),
        .enq_valid(mine), .enq_tag(q_tag), .enq_payload(q_int),
        .wake_valid, .wake_preg, .cancel(ld_cancel), .cancel_preg(ld_cancel_preg),
        .iss_valid(v), .iss_tag(t), .iss_payload(o)
    );
    assign {ii_valid[P1], ii_valid[P0]} = v;
    assign {ii_tag[P1], ii_tag[P0]}     = t;
    assign {ii_op[P1], ii_op[P0]}       = o;
  end
  logic [$clog2(IQ_MEM+1)-1:0] iqm_used;
  logic [$clog2(IQ_FP+1)-1:0] iqf_used;
  p_iq #(
      .DEPTH(IQ_MEM), .PW($bits(mem_op_t)), .PORTS(LPORTS + 1), .MEM(1'b1)
  ) u_iq_mem (
      .clk, .rst_n, .flush, .rob_head, .room(iqm_room), .used(iqm_used),
      .port1_booked(1'b0), .div_busy(1'b0), .hold(m_hold),
      .enq_valid(go & is_mem), .enq_tag(q_tag), .enq_payload(q_mem), .wake_valid, .wake_preg, .cancel(ld_cancel), .cancel_preg(ld_cancel_preg),
      .iss_valid(im_valid), .iss_tag(im_tag), .iss_payload(im_op)
  );

  logic [FPORTS-1:0] if_valid;
  iq_tag_t [FPORTS-1:0] if_tag;
  fp_op_t [FPORTS-1:0] if_op;
  logic fdiv_busy;
  p_iq #(
      .DEPTH(IQ_FP), .PW($bits(fp_op_t)), .PORTS(FPORTS), .FP(1'b1)
  ) u_iq_fp (
      .clk, .rst_n, .flush, .rob_head, .room(iqf_room), .used(iqf_used),
      .port1_booked(1'b0), .div_busy(fdiv_busy), .hold('0),
      .enq_valid(go & is_fp), .enq_tag(q_tag), .enq_payload(q_fp), .wake_valid, .wake_preg, .cancel(ld_cancel), .cancel_preg(ld_cancel_preg),
      .iss_valid(if_valid), .iss_tag(if_tag), .iss_payload(if_op)
  );

  // Integer results arrive two cycles after issue, just in time for the bypass,
  // so dependents wake up as soon as the producer issues. Multiply and divide
  // results wake them two cycles ahead, in the port 1 slot they booked. Loads
  // wake them when they are sent to the cache, and take it back if they miss.
  logic [LPORTS-1:0] ld_next_we;
  preg_t [LPORTS-1:0] ld_next_pdst;
  assign wake_valid[0] = ii_valid[0] && ii_tag[0].rd_we;
  assign wake_valid[1] = md_next_valid || (ii_valid[1] && ii_tag[1].rd_we && !ii_tag[1].late);
  for (genvar p = 2; p < IPORTS; p++) begin : g_wake
    assign wake_valid[p] = ii_valid[p] && ii_tag[p].rd_we;
    assign wake_preg[p]  = ii_tag[p].pdst;
  end
  assign wake_valid[IPORTS+:LPORTS] = ld_next_we;
  assign wake_preg[0]  = ii_tag[0].pdst;
  assign wake_preg[1]  = md_next_valid ? md_next_pdst : ii_tag[1].pdst;
  assign wake_preg[IPORTS+:LPORTS] = ld_next_pdst;

  // ----------------------------------------------------------- register read
  // The integer ports come first, then the ports for loads and for stores.
  localparam int unsigned MP = IPORTS;
  localparam int unsigned SP = MP + LPORTS;  // stores
  logic [63:0] prf[PREGS];
  logic [SP:0] r_valid, x_valid, x_live, hold;
  iq_tag_t [SP:0] r_tag, x_tag;
  int_op_t [MP-1:0] r_int, x_int;
  mem_op_t [LPORTS:0] r_mem, x_mem;
  logic [SP:0][63:0] r_a, x_a;
  logic [MP:0][63:0] r_b;
  logic [MP-1:0][63:0] x_b;
  preg_t sd_preg;
  preg_t [MP:0] r_ps2;  // the last one reads store data for the store queue
  always_comb begin
    for (int p = 0; p < MP; p++) r_ps2[p] = r_tag[p].ps2;
    r_ps2[MP] = sd_preg;
  end

  // Results of the floating-point ports, maybe for an integer register
  logic [FPORTS-1:0] fp_valid;
  iq_tag_t [FPORTS-1:0] fp_tag;
  logic [FPORTS-1:0][63:0] fp_data;
  fflags_t [FPORTS-1:0] fp_flags;

  // Results of loads
  logic [LPORTS-1:0] wb_valid, wb_we;
  preg_t [LPORTS-1:0] wb_pdst;
  rob_id_t [LPORTS-1:0] wb_rob;
  logic [LPORTS-1:0][63:0] wb_data;

  // Results of the integer ports; port 1 also delivers multiplies and divides
  logic md_valid;
  iq_tag_t md_tag;
  logic [63:0] md_data;
  logic [MP-1:0] e_valid, e_live;
  iq_tag_t [MP-1:0] e_tag;
  logic [MP-1:0][63:0] e_res;

  always_comb begin
    for (int p = 0; p <= SP; p++) begin
      r_a[p] = r_tag[p].ps1 == '0 ? '0 : prf[r_tag[p].ps1];
      for (int e = 0; e < MP; e++)
        if (e_valid[e] && e_tag[e].rd_we && e_tag[e].pdst == r_tag[p].ps1) r_a[p] = e_res[e];
      for (int q = 0; q < FPORTS; q++)
        if (fp_valid[q] && fp_tag[q].rd_we && fp_tag[q].pdst == r_tag[p].ps1) r_a[p] = fp_data[q];
      for (int l = 0; l < LPORTS; l++)
        if (wb_valid[l] && wb_we[l] && wb_pdst[l] == r_tag[p].ps1) r_a[p] = wb_data[l];
    end
    for (int p = 0; p <= MP; p++) begin
      r_b[p] = r_ps2[p] == '0 ? '0 : prf[r_ps2[p]];
      for (int e = 0; e < MP; e++)
        if (e_valid[e] && e_tag[e].rd_we && e_tag[e].pdst == r_ps2[p]) r_b[p] = e_res[e];
      for (int q = 0; q < FPORTS; q++)
        if (fp_valid[q] && fp_tag[q].rd_we && fp_tag[q].pdst == r_ps2[p]) r_b[p] = fp_data[q];
      for (int l = 0; l < LPORTS; l++)
        if (wb_valid[l] && wb_we[l] && wb_pdst[l] == r_ps2[p]) r_b[p] = wb_data[l];
    end
  end

  assign hold = {m_hold, {MP{1'b0}}};
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      r_valid <= '0;
      x_valid <= '0;
    end else begin
      r_valid <= {im_valid, ii_valid};
      for (int p = 0; p <= SP; p++) begin
        x_valid[p] <= r_valid[p] && !killed(flush, r_tag[p].rob, rob_head);
        if (hold[p]) begin
          r_valid[p] <= r_valid[p] && !killed(flush, r_tag[p].rob, rob_head);
          x_valid[p] <= x_live[p];
        end
      end
    end
  end
  always_ff @(posedge clk) begin
    r_tag[MP-1:0] <= ii_tag;
    r_int         <= ii_op;
    x_tag[MP-1:0] <= r_tag[MP-1:0];
    x_int         <= r_int;
    x_a[MP-1:0]   <= r_a[MP-1:0];
    x_b           <= r_b[MP-1:0];
    for (int m = 0; m <= LPORTS; m++) begin
      if (!m_hold[m]) begin
        r_tag[MP+m] <= im_tag[m];
        r_mem[m]    <= im_op[m];
        x_tag[MP+m] <= r_tag[MP+m];
        x_mem[m]    <= r_mem[m];
        x_a[MP+m]   <= r_a[MP+m];
      end
    end
  end

  always_comb begin
    for (int p = 0; p <= SP; p++) x_live[p] = x_valid[p] && !killed(flush, x_tag[p].rob, rob_head);
  end

  // ---------------------------------------------------------- floating point
  logic [FPORTS-1:0] rf_valid, xf_valid, fp_live;
  iq_tag_t [FPORTS-1:0] rf_tag, xf_tag;
  fp_op_t [FPORTS-1:0] rf_op, xf_op;
  logic [FPORTS-1:0][2:0][63:0] rf_src, xf_src;
  preg_t [FPORTS-1:0][2:0] rf_ps;
  logic [FPORTS-1:0] fdiv_unit_busy;

  always_comb begin
    for (int f = 0; f < FPORTS; f++) begin
      rf_ps[f] = {rf_tag[f].ps3, rf_tag[f].ps2, rf_tag[f].ps1};
      for (int s = 0; s < 3; s++) begin
        rf_src[f][s] = rf_ps[f][s] == '0 ? '0 : prf[rf_ps[f][s]];
        for (int e = 0; e < MP; e++)
          if (e_valid[e] && e_tag[e].rd_we && e_tag[e].pdst == rf_ps[f][s]) rf_src[f][s] = e_res[e];
        for (int q = 0; q < FPORTS; q++)
          if (fp_valid[q] && fp_tag[q].rd_we && fp_tag[q].pdst == rf_ps[f][s]) rf_src[f][s] = fp_data[q];
        for (int l = 0; l < LPORTS; l++)
          if (wb_valid[l] && wb_we[l] && wb_pdst[l] == rf_ps[f][s]) rf_src[f][s] = wb_data[l];
      end
    end
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rf_valid <= '0;
      xf_valid <= '0;
    end else begin
      rf_valid <= if_valid;
      for (int f = 0; f < FPORTS; f++) xf_valid[f] <= rf_valid[f] && !killed(flush, rf_tag[f].rob, rob_head);
    end
  end
  always_ff @(posedge clk) begin
    rf_tag <= if_tag;
    rf_op  <= if_op;
    xf_tag <= rf_tag;
    xf_op  <= rf_op;
    xf_src <= rf_src;
  end

  for (genvar f = 0; f < FPORTS; f++) begin : g_fpu
    p_fpu #(
        .DIV(f == 0)
    ) u_fpu (
        .clk, .rst_n, .flush, .rob_head, .valid(xf_valid[f]), .tag(xf_tag[f]), .op(xf_op[f]),
        .a(xf_src[f][0]), .b(xf_src[f][1]), .c(xf_src[f][2]), .div_busy(fdiv_unit_busy[f]),
        .next_valid(wake_valid[IPORTS+LPORTS+f]), .next_pdst(wake_preg[IPORTS+LPORTS+f]),
        .res_valid(fp_valid[f]), .res_tag(fp_tag[f]), .res_data(fp_data[f]), .res_flags(fp_flags[f])
    );
    assign fp_live[f] = fp_valid[f] && !killed(flush, fp_tag[f].rob, rob_head);
  end
  // Only port 0 divides.
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) fdiv_busy <= 1'b0;
    else fdiv_busy <= fdiv_unit_busy != '0 || (if_valid[0] && if_tag[0].div) || (rf_valid[0] && rf_tag[0].div)
                   || (xf_valid[0] && xf_tag[0].div);
  end

  // --------------------------------------------------------- integer execute
  logic [MP-1:0][63:0] x_alu;
  for (genvar p = 0; p < MP; p++) begin : g_alu
    logic [63:0] opa, opb;
    always_comb begin
      case (x_int[p].u.dec.opa_sel)
        OPA_PC:   opa = x_int[p].u.pc;
        OPA_ZERO: opa = '0;
        default:  opa = x_a[p];
      endcase
      opb = x_int[p].u.dec.opb_imm ? x_int[p].u.dec.imm : x_b[p];
    end
    rv_alu u_alu (.op(x_int[p].u.dec.alu_op), .w(x_int[p].u.dec.alu_w), .a(opa), .b(opb),
                  .result(x_alu[p]));
  end

  // What the predictor needs to know again after a branch, by checkpoint
  binfo_t ck_bp[CKPTS];
  always_ff @(posedge clk) begin
    for (int i = 0; i < DW; i++) if (go[i] && has_ck[i]) ck_bp[ck[i][$clog2(CKPTS)-1:0]] <= uq_data[i].bp;
  end

  // Branch units: port 0, and the last port
  uop_t [BPORTS-1:0] b;
  binfo_t [BPORTS-1:0] b_bp;
  br_kind_e [BPORTS-1:0] b_kind;
  logic [BPORTS-1:0] b_live, cmp, taken, b_exc, b_mispredict, b_right;
  logic [BPORTS-1:0][63:0] b_sum, b_target, b_next, link;
  rob_id_t [BPORTS-1:0] b_rob;
  ck_id_t [BPORTS-1:0] b_ck;
  logic csr_illegal, csr_go, csr_no_write;
  logic [63:0] csr_rdata, csr_wdata;
  for (genvar k = 0; k < BPORTS; k++) begin : g_branch
    localparam int unsigned P = k == 0 ? 0 : 3;
    assign b[k]      = x_int[P].u;
    assign b_live[k] = x_live[P];
    assign b_rob[k]  = x_tag[P].rob;
    assign b_ck[k]   = x_int[P].ck;
    assign b_bp[k]   = ck_bp[b_ck[k][$clog2(CKPTS)-1:0]];
    always_comb begin
      case (b[k].instr[14:13])
        2'b00:   cmp[k] = x_a[P] == x_b[P];
        2'b10:   cmp[k] = $signed(x_a[P]) < $signed(x_b[P]);
        default: cmp[k] = x_a[P] < x_b[P];
      endcase
      taken[k] = b[k].dec.jal || b[k].dec.jalr || (b[k].dec.branch && (cmp[k] ^ b[k].instr[12]));
    end
    assign b_sum[k]        = (b[k].dec.jalr ? x_a[P] : b[k].pc) + b[k].dec.imm;
    assign b_target[k]     = {b_sum[k][63:1], b_sum[k][0] && !b[k].dec.jalr};
    assign link[k]         = b[k].pc + (b[k].rvc ? 64'd2 : 64'd4);
    assign b_next[k]       = taken[k] ? b_target[k] : link[k];
    assign b_exc[k]        = taken[k] && b_target[k][1] && !rvc_en;
    assign b_kind[k]       = b[k].dec.branch ? BR_COND : jump_kind(b[k].instr);
    assign b_right[k] = b_live[k] && (b[k].dec.branch || b[k].dec.jalr) && !b_exc[k] && !b_mispredict[k];
    assign b_mispredict[k] = (b[k].dec.branch || b[k].dec.jalr) && !b_exc[k] && b_next[k] != b[k].pred_next;
  end

  assign csr_go       = x_live[0] && b[0].dec.csr && !csr_illegal;
  assign csr_wdata    = b[0].instr[14] ? {59'b0, b[0].instr[19:15]} : x_a[0];
  assign csr_no_write = b[0].instr[13] && b[0].instr[19:15] == 5'd0;

  always_comb begin
    e_valid = x_valid[MP-1:0];
    e_tag   = x_tag[MP-1:0];
    e_res   = x_alu;
    for (int k = 0; k < BPORTS; k++)
      if (b[k].dec.jal || b[k].dec.jalr) e_res[k == 0 ? 0 : 3] = link[k];
    if (b[0].dec.csr) e_res[0] = csr_rdata;
    if (x_tag[1].late) e_valid[1] = 1'b0;
    if (md_valid) begin
      e_valid[1] = 1'b1;
      e_tag[1]   = md_tag;
      e_res[1]   = md_data;
    end
    for (int p = 0; p < MP; p++) e_live[p] = e_valid[p] && !killed(flush, e_tag[p].rob, rob_head);
  end

  p_muldiv u_muldiv (
      .clk, .rst_n, .flush, .rob_head,
      .valid(x_valid[1] && x_tag[1].late), .tag(x_tag[1]), .funct3(x_int[1].u.instr[14:12]),
      .w(x_int[1].u.dec.alu_w), .a(x_a[1]), .b(x_b[1]), .div_busy(div_unit_busy),
      .next_valid(md_next_valid), .next_pdst(md_next_pdst),
      .res_valid(md_valid), .res_tag(md_tag), .res_data(md_data)
  );
  // Includes a divide that has issued but not reached the unit yet
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) div_busy <= 1'b0;
    else div_busy <= div_unit_busy || (ii_valid[1] && ii_tag[1].div) || (r_valid[1] && r_tag[1].div)
                  || (x_valid[1] && x_tag[1].div);
  end

  // The oldest mispredicted branch counts.
  br_t [BPORTS-1:0] br_n;
  logic [BPORTS-1:0] br_oldest;
  train_t [BPORTS-1:0] x_train_n;
  always_comb begin
    for (int k = 0; k < BPORTS; k++) begin
      br_n[k].valid      = b_live[k] && b_mispredict[k];
      br_n[k].rob        = b_rob[k];
      br_n[k].ck         = b_ck[k];
      br_n[k].to.pc      = b_next[k];
      br_n[k].to.restore = 1'b1;
      br_n[k].to.ghr     = b[k].dec.branch ? ghr_at(b_bp[k]) << 1 | ghr_t'(taken[k]) : ghr_at(b_bp[k]);
      br_n[k].to.ras     = b_kind[k] == BR_CALL ? b_bp[k].ras + 1'b1 : b_kind[k] == BR_RET ? b_bp[k].ras - 1'b1 : b_bp[k].ras;
      br_n[k].to.call    = b_kind[k] == BR_CALL;
      br_n[k].to.link    = link[k][63:1];
      br_n[k].to.nopred  = 1'b0;
      x_train_n[k].valid  = b_live[k] && (b[k].dec.branch || b[k].dec.jalr) && !b_exc[k];
      x_train_n[k].kind   = b_kind[k];
      x_train_n[k].taken  = taken[k];
      x_train_n[k].miss   = b_mispredict[k];
      x_train_n[k].pc     = b[k].pc[63:1] + 63'(!b[k].rvc);
      x_train_n[k].target = b_target[k][63:1];
      x_train_n[k].bp     = b_bp[k];
    end
    for (int k = 0; k < BPORTS; k++) begin
      br_oldest[k] = 1'b1;
      for (int o = 0; o < BPORTS; o++)
        if (o != k && br_n[o].valid && younger(b_rob[k], b_rob[o], rob_head)) br_oldest[k] = 1'b0;
    end
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      br      <= '0;
      x_train <= '0;
    end else begin
      br.valid <= 1'b0;
      for (int k = BPORTS - 1; k >= 0; k--) if (br_n[k].valid && br_oldest[k]) br <= br_n[k];
      x_train <= x_train_n;
    end
  end

  // ------------------------------------------------------------------ memory
  // Every port has its own copy of the TLB. A walk fills all.
  logic [LPORTS:0] m_try, m_go, m_fault, m_io, m_walk;
  mem_op_t [LPORTS:0] m_op;
  iq_tag_t [LPORTS:0] m_tag;
  logic [LPORTS:0][63:0] m_addr;
  logic [LPORTS:0][63:3] m_word2;
  logic [LPORTS:0][38:12] m_walk_vpn;
  exc_t [LPORTS:0] m_exc, mq_exc;
  logic [LPORTS:0] m_end, mq_end;  // has a fault or is a complete store
  rob_id_t [LPORTS:0] mq_rob;
  logic m_has_data, sd_done;
  rob_id_t sd_done_rob;
  logic [$clog2(DW+1)-1:0] cmt_loads, cmt_stores;
  logic [LPORTS-1:0] dc_rd_valid, dc_rd_ready, dc_rsp_kill, dc_rsp_hit, dc_rsp_wait;
  logic dc_rd_unc, dc_rd_atomic, dc_rd_rl, dc_rd_oldest, dc_wr_valid, dc_wr_ready;
  logic [4:0] dc_rd_funct5;
  logic [7:0] dc_rd_strb;
  logic [LPORTS-1:0][2:0] dc_rsp_id;
  logic [4:0] dc_fill;
  logic [LPORTS-1:0][63:3] dc_rd_addr;
  logic [LPORTS-1:0][63:0] dc_rsp_rdata;
  logic [63:3] dc_wr_addr;
  logic [63:0] dc_wr_data;
  logic [7:0] dc_wr_strb;

  for (genvar m = 0; m <= LPORTS; m++) begin : g_agu
    p_agu #(
        .STORES(m == LPORTS), .RAM_BASE(RAM_BASE), .RAM_SIZE(RAM_SIZE), .IO_BASE(IO_BASE), .IO_SIZE(IO_SIZE)
    ) u_agu (
        .clk, .rst_n, .flush, .rob_head,
        .in_valid(x_valid[MP+m]), .in_op(x_mem[m]), .in_tag(x_tag[MP+m]), .in_base(x_a[MP+m]),
        .hold(m_hold[m]),
        .xlate(d_xlate), .prv(data_prv), .sum, .mxr, .pmp, .tlb_flush,
        .walk(m_walk[m]), .walk_vpn(m_walk_vpn[m]), .walked(d_walked), .walk_ent, .walk_pf, .walk_af,
        .try_(m_try[m]), .valid(m_go[m]), .op(m_op[m]), .tag(m_tag[m]), .fault(m_fault[m]),
        .io(m_io[m]), .addr(m_addr[m]), .word2(m_word2[m]), .exc(m_exc[m])
    );
  end
  // Faults and complete stores reach the reorder buffer one cycle later.
  assign m_end = m_go & (m_fault | {m_has_data, {LPORTS{1'b0}}});
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) mq_end <= '0;
    else mq_end <= m_end;
  end
  always_ff @(posedge clk) begin
    mq_exc <= m_exc;
    for (int m = 0; m <= LPORTS; m++) mq_rob[m] <= m_tag[m].rob;
  end

  assign d_walk     = m_walk != '0;
  always_comb begin
    d_walk_vpn = m_walk_vpn[LPORTS];
    for (int m = LPORTS - 1; m >= 0; m--) if (m_walk[m]) d_walk_vpn = m_walk_vpn[m];
  end

  rob_id_t [LPORTS-1:0] l_rob;
  preg_t [LPORTS-1:0] l_pdst;
  logic [LPORTS-1:0] l_rd_we;
  always_comb begin
    for (int m = 0; m < LPORTS; m++) begin
      l_rob[m]   = m_tag[m].rob;
      l_pdst[m]  = m_tag[m].pdst;
      l_rd_we[m] = m_tag[m].rd_we;
    end
  end

  p_lsu #(
      .FILLS(5)
  ) u_lsu (
      .clk, .rst_n, .flush, .flush_lq, .flush_sq, .rob_head,
      .room(ls_room), .lq_tail, .sq_tail, .disp_load(go & is_load), .disp_store(go & is_store), .early, .early_rob, .early_probe,
      .prb_take(prb_ready), .prb_line, .no_commit,
      .disp_ps2(ps2), .disp_rdy2(rdy2), .disp_rob(rob_id), .wake_valid, .wake_preg,
      .sd_preg, .sd_data(r_b[MP]), .sd_done, .sd_done_rob,
      .agu_try(m_try[LPORTS-1:0]), .agu_valid(m_go[LPORTS-1:0]), .agu_op(m_op[LPORTS-1:0]),
      .agu_fault(m_fault[LPORTS-1:0]), .agu_io(m_io[LPORTS-1:0]), .agu_addr(m_addr[LPORTS-1:0]),
      .agu_word2(m_word2[LPORTS-1:0]), .agu_rob(l_rob), .agu_pdst(l_pdst), .agu_rd_we(l_rd_we),
      .sta_try(m_try[LPORTS]), .sta_valid(m_go[LPORTS]), .sta_op(m_op[LPORTS]), .sta_addr(m_addr[LPORTS]),
      .sta_word2(m_word2[LPORTS]), .sta_has_data(m_has_data),
      .cmt_loads, .cmt_stores, .sq_empty, .st_none,
      .wake(ld_next_we), .wake_pdst(ld_next_pdst), .cancel(ld_cancel), .cancel_pdst(ld_cancel_preg),
      .wb_valid, .wb_we, .wb_pdst, .wb_rob, .wb_data,
      .rd_valid(dc_rd_valid), .rd_ready(dc_rd_ready), .rd_unc(dc_rd_unc), .rd_addr(dc_rd_addr), .rsp_kill(dc_rsp_kill),
      .rd_atomic(dc_rd_atomic), .rd_rl(dc_rd_rl), .rd_funct5(dc_rd_funct5), .rd_strb(dc_rd_strb), .rd_oldest(dc_rd_oldest),
      .rsp_hit(dc_rsp_hit), .rsp_rdata(dc_rsp_rdata), .rsp_wait(dc_rsp_wait), .rsp_id(dc_rsp_id), .fill(dc_fill),
      .wr_valid(dc_wr_valid), .wr_ready(dc_wr_ready), .wr_addr(dc_wr_addr), .wr_data(dc_wr_data), .wr_strb(dc_wr_strb)
  );

  p_dcache #(
      .MSHRS(4)
  ) u_dcache (
      .clk, .rst_n, .wr_done(dc_wr_done), .prb_valid, .prb_take(prb_ready), .prb_line,
      .rd_valid(dc_rd_valid), .rd_ready(dc_rd_ready), .rd_unc(dc_rd_unc), .rd_addr(dc_rd_addr), .rsp_kill(dc_rsp_kill),
      .rd_atomic(dc_rd_atomic), .rd_rl(dc_rd_rl), .rd_funct5(dc_rd_funct5), .rd_strb(dc_rd_strb), .rd_oldest(dc_rd_oldest),
      .rsp_hit(dc_rsp_hit), .rsp_rdata(dc_rsp_rdata), .rsp_wait(dc_rsp_wait), .rsp_id(dc_rsp_id), .fill(dc_fill),
      .wr_valid(dc_wr_valid), .wr_ready(dc_wr_ready), .wr_addr(dc_wr_addr), .wr_data(dc_wr_data), .wr_strb(dc_wr_strb),
      .m_req_valid(d_req_valid), .m_req_ready(d_req_ready), .m_req_we(d_req_we),
      .m_req_addr(d_req_addr), .m_req_wdata(d_req_wdata), .m_req_wstrb(d_req_wstrb),
      .m_req_atomic(d_req_atomic), .m_req_funct5(d_req_funct5), .m_req_track(d_req_track),
      .m_rsp_valid(d_rsp_valid), .m_rsp_rdata(d_rsp_rdata)
  );

  always_ff @(posedge clk) begin
    for (int p = 0; p < MP; p++) if (e_live[p] && e_tag[p].rd_we) prf[e_tag[p].pdst] <= e_res[p];
    for (int l = 0; l < LPORTS; l++) if (wb_valid[l] && wb_we[l]) prf[wb_pdst[l]] <= wb_data[l];
    for (int f = 0; f < FPORTS; f++) begin
      if (fp_live[f] && fp_tag[f].rd_we) prf[fp_tag[f].pdst] <= fp_data[f];
      if (fp_live[f]) rob_flags[fp_tag[f].rob[RobW-1:0]] <= fp_flags[f];
    end
  end

  // -------------------------------------------------------------- exceptions
  // Only the oldest pending exception matters; it is taken at commit.
  exc_t exc, exc_n, d_exc;
  localparam int unsigned CN = LPORTS + BPORTS + 3;
  exc_t [CN-1:0] cand;  // from the pipes, and the one that is pending already
  logic [CN-1:0] oldest;

  // Known at dispatch, and so younger than anything in flight
  always_comb begin
    d_exc = '0;
    for (int i = 0; i < DW; i++) begin
      if (go[i] && is_exc[i] && !d_exc.valid) begin
        d_exc.valid = 1'b1;
        d_exc.rob   = rob_id[i];
        d_exc.intr  = i == 0 && irq_go;
        d_exc.tval  = '0;
        if (i == 0 && irq_go) d_exc.cause = irq_cause;
        else if (u[i].fetch_err) begin
          d_exc.cause = u[i].page_fault ? CAUSE_FETCH_PAGE : CAUSE_FETCH_ACCESS;
          d_exc.tval  = u[i].pc + (u[i].err_second ? 64'd2 : 64'd0);
        end else if (u[i].dec.illegal || (i == 0 && sys_bad)) begin
          d_exc.cause = CAUSE_ILLEGAL;
          d_exc.tval  = u[i].rvc ? {48'b0, u[i].raw} : {32'b0, u[i].instr};
        end else if (u[i].dec.ebreak) begin
          d_exc.cause = CAUSE_BREAKPOINT;
          d_exc.tval  = u[i].pc;
        end else d_exc.cause = CAUSE_ECALL_U | {2'b00, prv};
      end
    end
  end

  always_comb begin
    cand          = '0;
    for (int k = 0; k < BPORTS; k++) begin
      cand[k].valid = b_live[k] && (b_exc[k] || (k == 0 && b[0].dec.csr && csr_illegal));
      cand[k].rob   = b_rob[k];
      cand[k].cause = b_exc[k] ? CAUSE_FETCH_MISALIGNED : CAUSE_ILLEGAL;
      cand[k].tval  = b_exc[k] ? b_target[k] : {32'b0, b[k].instr};
    end
    cand[BPORTS+:LPORTS+1] = mq_exc;
    for (int m = 0; m <= LPORTS; m++) cand[BPORTS+m].valid = mq_end[m] && mq_exc[m].valid && !killed(flush, mq_rob[m], rob_head);

    cand[CN-2].valid  = early && !(exc.valid && exc.rob == early_rob);
    cand[CN-2].replay = 1'b1;
    cand[CN-2].cause  = {3'b0, early_probe};
    cand[CN-2].rob    = early_rob;
    cand[CN-1]    = exc;
    if (killed(flush, exc.rob, rob_head)) cand[CN-1].valid = 1'b0;

    // All ages are compared at once, for `valid` comes late.
    exc_n = '0;
    for (int i = 0; i < CN; i++) begin
      oldest[i] = cand[i].valid;
      for (int j = 0; j < CN; j++)
        if (j != i && cand[j].valid && younger(cand[i].rob, cand[j].rob, rob_head)) oldest[i] = 1'b0;
      if (oldest[i]) exc_n = exc_n | cand[i];
    end
    if (d_exc.valid && !exc_n.valid) exc_n = d_exc;
  end

  // ------------------------------------------------------- reorder buffer
  rob_ent_t rob[ROB_DEPTH];
  logic [ROB_DEPTH-1:0] done;
  fflags_t rob_flags[ROB_DEPTH];
  fflags_t c_flags;
  logic c_fs_dirty;
  logic [$clog2(DW+1)-1:0] c_num;  // instructions that commit
  rob_ent_t [DW-1:0] rob_new;
  rob_id_t [DW-1:0] c_rob;
  logic trap, replay, commit_flush, cf_valid, instret_written;
  logic st_done;  // no store is on its way: neither now nor before the next one commits
  logic [63:0] trap_vector, mepc, sepc, cf_pc;

  always_comb begin
    for (int i = 0; i < DW; i++) begin
      rob_new[i].pc      = u[i].pc;
      rob_new[i].instr   = u[i].instr;
      rob_new[i].rvc     = u[i].rvc;
      rob_new[i].rd_we   = rd_we[i];
      rob_new[i].rd_f    = u[i].dec.rd_f;
      // FCLASS and FMV to an integer register have no flags.
      rob_new[i].fp      = is_fp[i] && !(u[i].instr[4] && u[i].instr[31:27] == 5'b11100);
      rob_new[i].pdst    = pdst[i];
      rob_new[i].pold    = pold[i];
      rob_new[i].load    = is_load[i];
      rob_new[i].store   = is_store[i];
      rob_new[i].mret    = u[i].dec.mret;
      rob_new[i].sret    = u[i].dec.sret;
      rob_new[i].fence_i = u[i].dec.fence_i;
      rob_new[i].fence_w = u[i].dec.fence_w;
      rob_new[i].resync  = i == 0 && resync;
    end
  end

  always_comb begin
    for (int i = 0; i < DW; i++) begin
      c_rob[i] = rob_head + rob_id_t'(i);
      c_ent[i] = rob[c_rob[i][RobW-1:0]];
    end
  end

  always_comb begin
    logic ready0, more;
    ready0     = rob_count != '0 && done[rob_head[RobW-1:0]] && !cf_valid && !no_commit;
    trap       = ready0 && exc.valid && exc.rob == rob_head && !exc.replay;
    replay     = ready0 && exc.valid && exc.rob == rob_head && exc.replay;
    c_valid[0] = ready0 && !trap && !replay && (!c_ent[0].fence_w || st_done);
    // The others may be on the wrong path of a branch that was just resolved.
    more = c_valid[0];
    for (int i = 1; i < DW; i++) begin
      more = more && rob_count > rob_id_t'(i) && done[c_rob[i][RobW-1:0]]
          && !(exc.valid && exc.rob == c_rob[i]) && !c_ent[i].fence_w
          && !(br.valid && younger(c_rob[i], br.rob, rob_head));
      c_valid[i] = more;
    end
    c_flags    = '0;
    c_fs_dirty = 1'b0;
    cmt_loads  = '0;
    cmt_stores = '0;
    c_num      = '0;
    for (int i = 0; i < DW; i++) begin
      c_we[i]   = c_valid[i] && c_ent[i].rd_we;
      c_rd[i]   = {c_ent[i].rd_f, c_ent[i].instr[11:7]};
      c_pdst[i] = c_ent[i].pdst;
      c_pold[i] = c_ent[i].pold;
      if (c_valid[i]) begin
        if (c_ent[i].fp) c_flags = c_flags | rob_flags[c_rob[i][RobW-1:0]];
        // Instructions that may raise a flag count as changing fflags.
        if (c_ent[i].fp || c_ent[i].rd_f) c_fs_dirty = 1'b1;
        if (c_ent[i].load) cmt_loads = cmt_loads + 1'b1;
        if (c_ent[i].store) cmt_stores = cmt_stores + 1'b1;
        c_num = ($clog2(DW + 1))'(i + 1);
      end
    end
  end

  assign ic_inval     = c_valid[0] && c_ent[0].fence_i;
  // Takes effect one cycle later, like a mispredicted branch. Nothing commits then.
  assign commit_flush = trap || replay || (c_valid[0] && (c_ent[0].mret || c_ent[0].sret || c_ent[0].resync));

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      cf_valid <= 1'b0;
      st_done  <= 1'b0;
    end else begin
      cf_valid <= commit_flush;
      st_done  <= st_none && cmt_stores == '0 && dc_wr_done;
    end
  end
  always_ff @(posedge clk) begin
    cf_pc <= trap ? trap_vector : replay ? c_ent[0].pc : c_ent[0].mret ? mepc : c_ent[0].sret ? sepc : c_ent[0].pc + 64'd4;
  end
  always_comb begin
    flush.valid = cf_valid || br.valid;
    flush.all   = cf_valid;
    flush.rob   = br.rob;
    flush.ck    = br.ck;
    flush_to = br.to;
    if (cf_valid) begin
      flush_to.restore = 1'b0;
      flush_to.nopred  = 1'b0;
      flush_to.pc      = cf_pc;
    end
  end

  always_ff @(posedge clk) begin
    for (int i = 0; i < DW; i++) if (go[i]) rob[rob_id[i][RobW-1:0]] <= rob_new[i];
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rob_head        <= '0;
      rob_tail        <= '0;
      done            <= '0;
      exc             <= '0;
      sys_busy        <= 1'b0;
      wfi_wait        <= 1'b0;
      instret_written <= 1'b0;
    end else begin
      exc      <= exc_n;
      rob_head <= rob_head + rob_id_t'(c_num);
      if (flush.all) rob_tail <= rob_head;
      else if (flush.valid) rob_tail <= br.rob + 1'b1;
      else rob_tail <= rob_tail + rob_id_t'(uq_pop);

      for (int p = 0; p < MP; p++) if (e_live[p]) done[e_tag[p].rob[RobW-1:0]] <= 1'b1;
      for (int m = 0; m <= LPORTS; m++)
        if (mq_end[m] && !killed(flush, mq_rob[m], rob_head)) done[mq_rob[m][RobW-1:0]] <= 1'b1;
      if (sd_done) done[sd_done_rob[RobW-1:0]] <= 1'b1;
      for (int l = 0; l < LPORTS; l++) if (wb_valid[l]) done[wb_rob[l][RobW-1:0]] <= 1'b1;
      for (int f = 0; f < FPORTS; f++) if (fp_live[f]) done[fp_tag[f].rob[RobW-1:0]] <= 1'b1;
      for (int i = 0; i < DW; i++)
        if (go[i]) done[rob_id[i][RobW-1:0]] <= is_exc[i] || !(is_int[i] || is_mem[i] || is_fp[i]);

      wfi_wait <= uq_valid[0] && uq_data[0].u.dec.wfi && rob_count == '0 && !sys_bad
               && !wfi_wake && !sys_busy && !flush.valid;

      if (go[0] && is_sys[0]) sys_busy <= 1'b1;
      else if (c_valid[0] || trap) sys_busy <= 1'b0;

      // A write to minstret already accounts for the writing instruction.
      if (csr_go && !csr_no_write && b[0].instr[31:20] == CSR_MINSTRET) instret_written <= 1'b1;
      else if (c_valid[0]) instret_written <= 1'b0;
    end
  end

  rv_priv u_priv (
      .clk, .rst_n, .hart_id,
      .csr_valid(csr_go), .csr_addr(b[0].instr[31:20]), .csr_op(b[0].instr[13:12]),
      .csr_no_write, .csr_pc1(b[0].pc[1]), .csr_wdata, .csr_rdata, .csr_illegal,
      .trap_valid(trap), .trap_intr(exc.intr), .trap_cause(exc.cause), .trap_pc(c_ent[0].pc), .trap_tval(exc.tval),
      .mret(c_valid[0] && c_ent[0].mret), .sret(c_valid[0] && c_ent[0].sret),
      .retire(instret_written ? 3'd0 : 3'(c_num)),
      .fflags_set(c_flags), .fs_dirty(c_fs_dirty), .fs_off, .frm,
      .trap_vector, .mepc, .sepc,
      .irq_m_soft, .irq_m_timer, .irq_m_ext, .irq_s_ext, .mtime,
      .irq_valid(irq_now), .irq_cause(irq_cause_now), .wfi_wake, .prv, .data_prv, .sum, .mxr, .sv39, .satp_ppn, .tvm, .tw, .tsr,
      .rvc_en, .pmp
  );

  logic unused;
  assign unused = &{1'b0, ic_nc, walk_pmp_req, iqm_used, iqf_used, ic_wr_idle, ic_m_we, ic_m_wdata, ic_m_wstrb, fp_tag, rf_tag,
                    x_int, x_tag, x_live, e_tag, c_ent, rn_all_free, m_io[LPORTS], b, wb_rob, m_tag, sd_done_rob};

  assert property (@(posedge clk) disable iff (!rst_n) $onehot0(oldest));
  // A booked port 1 slot is never used by another instruction.
  assert property (@(posedge clk) disable iff (!rst_n) md_valid |-> !x_valid[1] || x_tag[1].late);
  // An empty ROB means every speculative register was returned.
  assert property (@(posedge clk) disable iff (!rst_n) rob_count == '0 |-> rn_all_free);
  assert property (@(posedge clk) disable iff (!rst_n) rob_count <= rob_id_t'(ROB_DEPTH));
  assert property (@(posedge clk) disable iff (!rst_n) !(ic_m_we && i_req_valid));
endmodule
