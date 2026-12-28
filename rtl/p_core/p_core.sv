// P-core: four-wide, out of order, with physical register renaming.
//
//   fetch     p_fetch + instruction cache, into a buffer
//   decode    p_decode, into the uop queue
//   dispatch  p_rename; reserves ROB, issue queue and load/store queue entries
//   issue     p_iq: three integer ports, one memory port, one floating-point port
//   read      physical registers, with bypass from the integer ports
//   execute   ALUs, branches and CSRs (port 0), multiply and divide (port 1),
//             address generation (memory port), then address checks
//   commit    in order, up to four per cycle; stores reach the cache after it
//
// CSR instructions, trap returns, WFI and fences run alone: they wait for an
// empty ROB and hold back everything younger until they commit. So the mode
// and the CSRs never change while other instructions are in flight.
//
// An interrupt replaces the instruction it finds at dispatch, and is taken
// like an exception when that instruction would commit.
module p_core
  import rv_pkg::*;
  import rv_fp_pkg::fflags_t;
  import p_pkg::*;
#(
    parameter logic [63:0] RESET_PC = 64'h8000_0000,
    parameter logic [63:0] HART_ID  = 64'd0,
    // Regions: see in_region for the rules. Any other address faults.
    parameter logic [63:0] RAM_BASE = 64'h8000_0000,
    parameter logic [63:0] RAM_SIZE = 64'h20_0000,
    parameter logic [63:0] IO_BASE  = 64'h0200_0000,  // device registers
    parameter logic [63:0] IO_SIZE  = 64'h1_0000
) (
    input  logic        clk,
    input  logic        rst_n,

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
    output logic [ 7:0] d_req_wstrb,
    input  logic        d_rsp_valid,
    input  logic [63:0] d_rsp_rdata
);
  localparam int unsigned RobW = $clog2(ROB_DEPTH);

  flush_t flush;
  redirect_t flush_to, d_redirect_to;

  priv_e prv, data_prv;
  logic tvm, tw, tsr, irq_valid, wfi_wake;
  logic [3:0] irq_cause;
  pmp_t [PMP_ENTRIES-1:0] pmp;
  rob_id_t rob_head, rob_tail, rob_count;

  // -------------------------------------------------------- fetch and decode
  logic d_redirect, fe_redirect;
  ras_ptr_t ret_ptr;
  logic [63:1] ret_addr;
  train_t d_train, x_train;

  logic ic_req_valid, ic_req_ready, ic_req_err, ic_rsp_valid, ic_rsp_err;
  logic [63:0] ic_req_addr;
  logic [FETCH_W-1:0][15:0] ic_rsp_rdata;
  logic [FETCH_W-1:0] f_push;
  logic [DW-1:0] ib_valid, uq_push, uq_valid;
  logic [$clog2(DW+1)-1:0] ib_pop, uq_pop;
  finstr_t [FETCH_W-1:0] f_data;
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
  logic [63:0] f_va, f_pa, m_va, m_pa;
  rv_ptw #(
      .RAM_BASE(RAM_BASE), .RAM_SIZE(RAM_SIZE)
  ) u_ptw (
      .clk, .rst_n, .flush(tlb_flush), .root(satp_ppn), .pmp,
      .i_req(f_walk), .i_vpn(f_va[38:12]), .d_req(d_walk), .d_vpn(m_va[38:12]),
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
  walk_fault_t f_wf, d_wf;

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
  assign ic_req_err   = f_pf || (f_xlate && !f_hit) || !f_pmp_ok || !in_region(f_pa, RAM_BASE, RAM_SIZE);

  rv_pmp u_fetch_pmp (
      .pmp, .lo(f_pa[55:6]), .hi(f_pa[55:6]), .r(1'b0), .w(1'b0), .x(1'b1),
      .m_mode(prv == PRV_M), .ok(f_pmp_ok)
  );

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      f_wf <= '0;
      d_wf <= '0;
    end else begin
      if (flush.valid && flush.all) f_wf.valid <= 1'b0;
      else if (f_walked && (walk_pf || walk_af)) f_wf <= {1'b1, walk_ent.vpn, walk_pf};
      if (!m_hold || tlb_flush) d_wf.valid <= 1'b0;
      else if (d_walked && (walk_pf || walk_af)) d_wf <= {1'b1, walk_ent.vpn, walk_pf};
    end
  end

  p_fetch #(
      .RESET_PC(RESET_PC)
  ) u_fetch (
      .clk, .rst_n,
      .redirect(fe_redirect), .redirect_to(flush.valid ? flush_to : d_redirect_to),
      .train(x_train.valid ? x_train : d_train), .ret_ptr, .ret_addr,
      .req_valid(f_req_valid), .req_ready(f_req_ready), .req_addr(f_va), .req_page_fault(f_pf),
      .rsp_valid(ic_rsp_valid), .rsp_rdata(ic_rsp_rdata), .rsp_err(ic_rsp_err),
      .out_valid(f_valid), .out(f_block), .out_count(blkq_count)
  );

  p_align u_align (
      .clk, .rst_n, .flush(fe_redirect), .rvc_en, .in_valid(f_valid), .in(f_block),
      .count(blkq_count), .out_room(ib_room), .push(f_push), .out(f_data)
  );

  logic ic_wr_idle, ic_m_we;
  logic [63:0] ic_m_wdata;
  logic [7:0] ic_m_wstrb;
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
      .m_rsp_valid(i_rsp_valid), .m_rsp_rdata(i_rsp_rdata)
  );

  p_fifo #(
      .W($bits(finstr_t)), .DEPTH(IBUF_DEPTH), .IN(FETCH_W), .OUT(DW)
  ) u_ibuf (
      .clk, .rst_n, .flush(fe_redirect), .push(f_push), .push_data(f_data),
      .pop_n(ib_pop), .valid(ib_valid), .data(ib_data), .room(ib_room)
  );

  p_decode u_decode (
      .clk, .rst_n,
      .flush(flush.valid), .ret_ptr, .ret_addr,
      .in_valid(ib_valid), .in(ib_data), .pop_n(ib_pop),
      .out_room(uq_room), .push(uq_push), .out(d_data),
      .redirect(d_redirect), .redirect_to(d_redirect_to), .train(d_train)
  );

  p_fifo #(
      .W($bits(dop_t)), .DEPTH(UOPQ_DEPTH), .IN(DW), .OUT(DW)
  ) u_uopq (
      .clk, .rst_n, .flush(flush.valid), .push(uq_push), .push_data(d_data),
      .pop_n(uq_pop), .valid(uq_valid), .data(uq_data), .room(uq_room)
  );

  // ---------------------------------------------------------------- dispatch
  logic [DW-1:0] is_exc, is_sys, is_int, is_mem, is_fp, has_ck, go, rd_we;
  logic fs_off;
  logic [2:0] frm;
  logic irq_go, sys_bad, wfi_wait, resync;
  logic res_ok, sys_ok, sys_busy, rn_ok, iqi_room, iqm_room, iqf_room, ls_room, sq_empty, dc_wr_idle;
  logic [DW-1:0] is_load, is_store;
  preg_t [DW-1:0] ps1, ps2, ps3, pdst, pold;
  logic [DW-1:0] rdy1, rdy2, rdy3;
  ck_id_t ck;
  rob_id_t [DW-1:0] rob_id;
  lq_id_t lq_tail, flush_lq;
  sq_id_t sq_tail, flush_sq;
  lq_id_t [DW-1:0] lq_id, lq_next;
  sq_id_t [DW-1:0] sq_id, sq_next;
  logic [WAKES-1:0] wake_valid;
  logic ld_cancel;
  preg_t ld_cancel_preg;
  preg_t [WAKES-1:0] wake_preg;

  // A WFI that already sleeps completes first, so that the interrupt returns
  // to the instruction after it.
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
               && ((sq_empty && dc_wr_idle)
                   || !(u[0].dec.fence_i || u[0].dec.sfence || u[0].dec.mret || u[0].dec.sret))
               && (!u[0].dec.wfi || wfi_wake || sys_bad);
  // In order, with at most two memory accesses and one checkpoint. System
  // instructions go alone.
  always_comb begin
    logic stop;
    logic [1:0] mems;
    logic branch;
    stop    = !res_ok || flush.valid || sys_busy || (is_sys[0] && !sys_ok);
    mems    = '0;
    branch  = 1'b0;
    uq_pop  = '0;
    lq_next = '0;
    sq_next = '0;
    for (int i = 0; i < DW; i++) begin
      if (i > 0 && (is_sys[0] || is_sys[i] || irq_go || (has_ck[i] && branch) || (is_mem[i] && mems == 2'd2))) stop = 1'b1;
      if (!uq_valid[i]) stop = 1'b1;
      if (is_mem[i] && mems != 2'd2) mems = mems + 2'd1;
      branch = branch || has_ck[i];
      go[i]  = !stop;
      if (go[i]) uq_pop = ($clog2(DW + 1))'(i + 1);

      rob_id[i]  = rob_tail + rob_id_t'(i);
      lq_id[i]   = i == 0 ? lq_tail : lq_next[(i+DW-1)%DW];
      sq_id[i]   = i == 0 ? sq_tail : sq_next[(i+DW-1)%DW];
      lq_next[i] = lq_id[i] + lq_id_t'(is_load[i]);
      sq_next[i] = sq_id[i] + sq_id_t'(is_store[i]);
    end
  end

  logic [DW-1:0] c_valid, c_we, c_ck;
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
      .cmt_we(c_we), .cmt_rd(c_rd), .cmt_pdst(c_pdst), .cmt_pold(c_pold), .cmt_ck(c_ck),
      .flush_lq, .flush_sq, .all_free(rn_all_free)
  );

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
      q_tag[i].port0_only = has_ck[i] || u[i].dec.jal || u[i].dec.csr;
      q_tag[i].late       = u[i].dec.mul || u[i].dec.div;
      q_tag[i].div        = u[i].dec.div || u[i].dec.fp_div;
      q_int[i].ck         = ck;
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
      q_mem[i].lq         = lq_id[i];
      q_mem[i].sq         = sq_id[i];
    end
  end

  // ------------------------------------------------------------------- issue
  logic [IPORTS-1:0] ii_valid;
  logic im_valid;
  iq_tag_t [IPORTS-1:0] ii_tag;
  iq_tag_t im_tag;
  int_op_t [IPORTS-1:0] ii_op;
  mem_op_t im_op;
  logic md_next_valid, div_busy, div_unit_busy;
  preg_t md_next_pdst;

  p_iq #(
      .DEPTH(IQ_INT), .PW($bits(int_op_t)), .PORTS(IPORTS)
  ) u_iq_int (
      .clk, .rst_n, .flush, .rob_head, .room(iqi_room),
      .port1_booked(md_next_valid), .div_busy, .hold(1'b0),
      .enq_valid(go & is_int), .enq_tag(q_tag), .enq_payload(q_int), .wake_valid, .wake_preg, .cancel(ld_cancel), .cancel_preg(ld_cancel_preg),
      .iss_valid(ii_valid), .iss_tag(ii_tag), .iss_payload(ii_op)
  );
  p_iq #(
      .DEPTH(IQ_MEM), .PW($bits(mem_op_t)), .PORTS(1)
  ) u_iq_mem (
      .clk, .rst_n, .flush, .rob_head, .room(iqm_room),
      .port1_booked(1'b0), .div_busy(1'b0), .hold(m_hold),
      .enq_valid(go & is_mem), .enq_tag(q_tag), .enq_payload(q_mem), .wake_valid, .wake_preg, .cancel(ld_cancel), .cancel_preg(ld_cancel_preg),
      .iss_valid(im_valid), .iss_tag(im_tag), .iss_payload(im_op)
  );

  logic if_valid;
  iq_tag_t if_tag;
  fp_op_t if_op;
  logic fdiv_busy, fdiv_unit_busy;
  p_iq #(
      .DEPTH(IQ_FP), .PW($bits(fp_op_t)), .PORTS(1)
  ) u_iq_fp (
      .clk, .rst_n, .flush, .rob_head, .room(iqf_room),
      .port1_booked(1'b0), .div_busy(fdiv_busy), .hold(1'b0),
      .enq_valid(go & is_fp), .enq_tag(q_tag), .enq_payload(q_fp), .wake_valid, .wake_preg, .cancel(ld_cancel), .cancel_preg(ld_cancel_preg),
      .iss_valid(if_valid), .iss_tag(if_tag), .iss_payload(if_op)
  );

  // Integer results arrive two cycles after issue, just in time for the bypass,
  // so dependents wake up as soon as the producer issues. Multiply and divide
  // results wake them two cycles ahead, in the port 1 slot they booked. Loads
  // wake them when they are sent to the cache, and take it back if they miss.
  logic ld_next_we;
  preg_t ld_next_pdst;
  assign wake_valid[0] = ii_valid[0] && ii_tag[0].rd_we;
  assign wake_valid[1] = md_next_valid || (ii_valid[1] && ii_tag[1].rd_we && !ii_tag[1].late);
  for (genvar p = 2; p < IPORTS; p++) begin : g_wake
    assign wake_valid[p] = ii_valid[p] && ii_tag[p].rd_we;
    assign wake_preg[p]  = ii_tag[p].pdst;
  end
  assign wake_valid[IPORTS] = ld_next_we;
  assign wake_preg[0]  = ii_tag[0].pdst;
  assign wake_preg[1]  = md_next_valid ? md_next_pdst : ii_tag[1].pdst;
  assign wake_preg[IPORTS]  = ld_next_pdst;

  // ----------------------------------------------------------- register read
  // The integer ports come first, port MP is the memory port.
  localparam int unsigned MP = IPORTS;
  logic [63:0] prf[PREGS];
  logic [MP:0] r_valid, x_valid, x_live;
  iq_tag_t [MP:0] r_tag, x_tag;
  int_op_t [MP-1:0] r_int, x_int;
  mem_op_t r_mem, x_mem;
  logic [MP:0][63:0] r_a, r_b, x_a;
  logic [MP-1:0][63:0] x_b;
  preg_t sd_preg;
  preg_t [MP:0] r_ps2;  // the memory port reads store data here, for the store queue
  always_comb begin
    for (int p = 0; p < MP; p++) r_ps2[p] = r_tag[p].ps2;
    r_ps2[MP] = sd_preg;
  end

  // Result of the floating-point port, maybe for an integer register
  logic fp_valid;
  iq_tag_t fp_tag;
  logic [63:0] fp_data;
  fflags_t fp_flags;

  // Result of a load
  logic wb_valid, wb_we;
  preg_t wb_pdst;
  rob_id_t wb_rob;
  logic [63:0] wb_data;

  // Results of the integer ports; port 1 also delivers multiplies and divides
  logic md_valid;
  iq_tag_t md_tag;
  logic [63:0] md_data;
  logic [MP-1:0] e_valid, e_live;
  iq_tag_t [MP-1:0] e_tag;
  logic [MP-1:0][63:0] e_res;

  always_comb begin
    for (int p = 0; p <= MP; p++) begin
      r_a[p] = r_tag[p].ps1 == '0 ? '0 : prf[r_tag[p].ps1];
      r_b[p] = r_ps2[p] == '0 ? '0 : prf[r_ps2[p]];
      for (int e = 0; e < MP; e++) begin
        if (e_valid[e] && e_tag[e].rd_we && e_tag[e].pdst == r_tag[p].ps1) r_a[p] = e_res[e];
        if (e_valid[e] && e_tag[e].rd_we && e_tag[e].pdst == r_ps2[p]) r_b[p] = e_res[e];
      end
      if (fp_valid && fp_tag.rd_we && fp_tag.pdst == r_tag[p].ps1) r_a[p] = fp_data;
      if (fp_valid && fp_tag.rd_we && fp_tag.pdst == r_ps2[p]) r_b[p] = fp_data;
      if (wb_valid && wb_we && wb_pdst == r_tag[p].ps1) r_a[p] = wb_data;
      if (wb_valid && wb_we && wb_pdst == r_ps2[p]) r_b[p] = wb_data;
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      r_valid <= '0;
      x_valid <= '0;
    end else begin
      r_valid <= {im_valid, ii_valid};
      for (int p = 0; p <= MP; p++)
        x_valid[p] <= r_valid[p] && !killed(flush, r_tag[p].rob, rob_head);
      if (m_hold) begin
        r_valid[MP] <= r_valid[MP] && !killed(flush, r_tag[MP].rob, rob_head);
        x_valid[MP] <= x_live[MP];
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
    if (!m_hold) begin
      r_tag[MP] <= im_tag;
      r_mem     <= im_op;
      x_tag[MP] <= r_tag[MP];
      x_mem     <= r_mem;
      x_a[MP]   <= r_a[MP];
    end
  end

  always_comb begin
    for (int p = 0; p <= MP; p++) x_live[p] = x_valid[p] && !killed(flush, x_tag[p].rob, rob_head);
  end

  // ---------------------------------------------------------- floating point
  logic rf_valid, xf_valid, fp_live;
  iq_tag_t rf_tag, xf_tag;
  fp_op_t rf_op, xf_op;
  logic [2:0][63:0] rf_src, xf_src;
  preg_t [2:0] rf_ps;

  assign rf_ps = {rf_tag.ps3, rf_tag.ps2, rf_tag.ps1};
  always_comb begin
    for (int s = 0; s < 3; s++) begin
      rf_src[s] = rf_ps[s] == '0 ? '0 : prf[rf_ps[s]];
      for (int e = 0; e < MP; e++)
        if (e_valid[e] && e_tag[e].rd_we && e_tag[e].pdst == rf_ps[s]) rf_src[s] = e_res[e];
      if (fp_valid && fp_tag.rd_we && fp_tag.pdst == rf_ps[s]) rf_src[s] = fp_data;
      if (wb_valid && wb_we && wb_pdst == rf_ps[s]) rf_src[s] = wb_data;
    end
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rf_valid <= 1'b0;
      xf_valid <= 1'b0;
    end else begin
      rf_valid <= if_valid;
      xf_valid <= rf_valid && !killed(flush, rf_tag.rob, rob_head);
    end
  end
  always_ff @(posedge clk) begin
    rf_tag <= if_tag;
    rf_op  <= if_op;
    xf_tag <= rf_tag;
    xf_op  <= rf_op;
    xf_src <= rf_src;
  end

  p_fpu u_fpu (
      .clk, .rst_n, .flush, .rob_head, .valid(xf_valid), .tag(xf_tag), .op(xf_op),
      .a(xf_src[0]), .b(xf_src[1]), .c(xf_src[2]), .div_busy(fdiv_unit_busy),
      .next_valid(wake_valid[IPORTS+1]), .next_pdst(wake_preg[IPORTS+1]),
      .res_valid(fp_valid), .res_tag(fp_tag), .res_data(fp_data), .res_flags(fp_flags)
  );
  assign fdiv_busy = fdiv_unit_busy || (rf_valid && rf_tag.div) || (xf_valid && xf_tag.div);
  assign fp_live   = fp_valid && !killed(flush, fp_tag.rob, rob_head);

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
    for (int i = 0; i < DW; i++) if (go[i] && has_ck[i]) ck_bp[ck[$clog2(CKPTS)-1:0]] <= uq_data[i].bp;
  end

  uop_t b;  // instruction in port 0
  binfo_t b_bp;
  br_kind_e b_kind;
  assign b_bp = ck_bp[x_int[0].ck[$clog2(CKPTS)-1:0]];
  logic cmp, taken, b_exc, b_mispredict, csr_illegal, csr_go, csr_no_write;
  logic [63:0] b_sum, b_target, b_next, link, csr_rdata, csr_wdata;
  assign b = x_int[0].u;

  always_comb begin
    case (b.instr[14:13])
      2'b00:   cmp = x_a[0] == x_b[0];
      2'b10:   cmp = $signed(x_a[0]) < $signed(x_b[0]);
      default: cmp = x_a[0] < x_b[0];
    endcase
    taken = b.dec.jal || b.dec.jalr || (b.dec.branch && (cmp ^ b.instr[12]));
  end
  assign b_sum        = (b.dec.jalr ? x_a[0] : b.pc) + b.dec.imm;
  assign b_target     = {b_sum[63:1], b_sum[0] && !b.dec.jalr};
  assign link         = b.pc + (b.rvc ? 64'd2 : 64'd4);
  assign b_next       = taken ? b_target : link;
  assign b_exc        = taken && b_target[1] && !rvc_en;
  assign b_kind       = b.dec.branch ? BR_COND : jump_kind(b.instr);
  assign b_mispredict = (b.dec.branch || b.dec.jalr) && !b_exc && b_next != b.pred_next;

  assign csr_go       = x_live[0] && b.dec.csr && !csr_illegal;
  assign csr_wdata    = b.instr[14] ? {59'b0, b.instr[19:15]} : x_a[0];
  assign csr_no_write = b.instr[13] && b.instr[19:15] == 5'd0;

  always_comb begin
    e_valid = x_valid[MP-1:0];
    e_tag   = x_tag[MP-1:0];
    e_res   = x_alu;
    if (b.dec.jal || b.dec.jalr) e_res[0] = link;
    if (b.dec.csr) e_res[0] = csr_rdata;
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
  assign div_busy = div_unit_busy || (r_valid[1] && r_tag[1].div) || (x_valid[1] && x_tag[1].div);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      br      <= '0;
      x_train <= '0;
    end else begin
      br.valid       <= x_live[0] && b_mispredict;
      br.rob         <= x_tag[0].rob;
      br.ck          <= x_int[0].ck;
      br.to.pc       <= b_next;
      br.to.restore  <= 1'b1;
      br.to.ghr      <= b.dec.branch ? ghr_at(b_bp) << 1 | ghr_t'(taken) : ghr_at(b_bp);
      br.to.ras      <= b_kind == BR_CALL ? b_bp.ras + 1'b1 : b_kind == BR_RET ? b_bp.ras - 1'b1 : b_bp.ras;
      br.to.call     <= b_kind == BR_CALL;
      br.to.link     <= link[63:1];
      br.to.nopred   <= 1'b0;
      x_train.valid  <= x_live[0] && (b.dec.branch || b.dec.jalr) && !b_exc;
      x_train.kind   <= b_kind;
      x_train.taken  <= taken;
      x_train.miss   <= b_mispredict;
      x_train.pc     <= b.pc[63:1] + 63'(!b.rvc);
      x_train.target <= b_target[63:1];
      x_train.bp     <= b_bp;
    end
  end

  // ------------------------------------------------------------------ memory
  // The address is computed in the execute stage and checked one cycle later.
  // It stays there while its translation is missing, and holds back the port.
  logic m_valid, m_live, m_hold, m_known, m_done, m_go, m_second, m_new;
  mem_op_t m_op;
  iq_tag_t m_tag;
  logic [63:0] m_addr;
  logic [63:12] m_first;  // physical, of a crossing access
  logic m_bad, m_bad_pf;  // its first page failed
  logic [12:0] m_last;    // last byte, relative to the first page
  logic m_has_data, sd_done;
  rob_id_t sd_done_rob;
  logic [2:0] m_len;  // access size - 1
  logic [63:0] m_sum;
  logic [11:6] m_end;
  logic [55:12] m_ppn;
  logic m_split, m_odd, m_bad_amo, m_io, m_hit, m_perm, m_wf_hit, m_pf, m_af, m_pmp_ok, m_fault;
  logic [$clog2(DW+1)-1:0] cmt_loads, cmt_stores;
  logic dc_req_valid, dc_req_ready, dc_req_we, dc_req_unc, dc_rsp_kill, dc_rsp_hit, dc_rsp_wait;
  logic [2:0] dc_rsp_id;
  logic [4:0] dc_fill;
  logic [63:0] dc_req_addr, dc_req_wdata, dc_rsp_rdata;
  logic [7:0] dc_req_wstrb;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      m_valid  <= 1'b0;
      m_second <= 1'b0;
      m_new    <= 1'b0;
    end else begin
      m_valid  <= m_hold ? m_live : x_live[MP];
      m_new    <= !m_hold;
      m_second <= m_hold && (m_second || m_known);
    end
  end
  always_ff @(posedge clk) begin
    if (!m_hold) begin
      m_op   <= x_mem;
      m_tag  <= x_tag[MP];
      m_addr <= m_sum;
      m_va   <= m_sum;
    end else if (m_known && !m_second) m_va <= {m_addr[63:12] + 1'b1, 12'b0};
    if (!m_second) begin
      m_first  <= m_pa[63:12];
      m_bad    <= m_pf || m_af;
      m_bad_pf <= m_pf;
    end
  end
  assign m_sum  = x_a[MP] + {{52{x_mem.imm[11]}}, x_mem.imm};
  assign m_live = m_valid && !killed(flush, m_tag.rob, rob_head);

  always_comb begin
    case (m_op.funct3[1:0])
      2'd0: m_len = 3'd0;
      2'd1: m_len = 3'd1;
      2'd2: m_len = 3'd3;
      default: m_len = 3'd7;
    endcase
  end
  assign m_last  = {1'b0, m_addr[11:0]} + 13'(m_len);
  assign m_split = m_last[12];
  assign m_odd   = (m_addr[2:0] & m_len) != '0;

  // An access that crosses a page is checked in two steps, page by page: m_va
  // is the address of the step. The first failure counts.
  assign m_end = m_split && !m_second ? 6'h3f : m_last[11:6];
  rv_tlb #(
      .ENTRIES(DTLB_DEPTH)
  ) u_dtlb (
      .clk, .rst_n, .flush(tlb_flush), .vpn(m_va[38:12]), .w(m_op.store), .x(1'b0),
      .s_mode(data_prv == PRV_S), .sum, .mxr, .hit(m_hit), .fault(m_perm), .ppn(m_ppn),
      .fill(d_walked && !walk_pf && !walk_af), .fill_ent(walk_ent)
  );
  rv_pmp u_data_pmp (
      .pmp, .lo(m_pa[55:6]), .hi({m_pa[55:12], m_end}), .r(!m_op.store), .w(m_op.store),
      .x(1'b0), .m_mode(data_prv == PRV_M), .ok(m_pmp_ok)
  );

  // Atomics must be aligned and in RAM, device accesses aligned. Other
  // accesses may cross any boundary. Page faults come first.
  assign m_bad_amo = m_op.atomic && m_odd;
  assign m_wf_hit  = d_wf.valid && d_wf.vpn == m_va[38:12];
  assign m_known   = !d_xlate || !canonical(m_va[63:38]) || m_hit || m_wf_hit;
  assign m_pf      = d_xlate && (!canonical(m_va[63:38])
                             || (m_hit ? m_perm : m_wf_hit && d_wf.page_fault));
  assign m_pa      = d_xlate ? {8'b0, m_ppn, m_va[11:0]} : m_va;
  assign m_io      = in_region(m_pa, IO_BASE, IO_SIZE);
  assign m_af      = m_bad_amo || !m_pmp_ok || !(m_io || in_region(m_pa, RAM_BASE, RAM_SIZE))
                  || (d_xlate && !m_hit) || (m_io && (m_op.atomic || m_odd));
  assign m_fault   = m_pf || m_af || (m_second && m_bad);
  assign m_done    = m_known && (!m_split || m_second);
  assign m_hold    = m_valid && !m_done;
  assign m_go      = m_live && m_done;
  assign d_walk    = m_live && !m_known;

  p_lsu #(
      .FILLS(5)
  ) u_lsu (
      .clk, .rst_n, .flush, .flush_lq, .flush_sq, .rob_head,
      .room(ls_room), .lq_tail, .sq_tail, .disp_load(go & is_load), .disp_store(go & is_store),
      .disp_ps2(ps2), .disp_rdy2(rdy2), .disp_rob(rob_id), .wake_valid, .wake_preg,
      .sd_preg, .sd_data(r_b[MP]), .sd_done, .sd_done_rob,
      .agu_try(m_valid && m_new && m_op.load), .agu_valid(m_go), .agu_op(m_op), .agu_fault(m_fault), .agu_io(m_io),
      .agu_addr({m_second ? m_first : m_pa[63:12], m_addr[11:0]}),
      .agu_word2(m_second ? m_pa[63:3] : m_pa[63:3] + 61'd1),
      .agu_has_data(m_has_data), .agu_rob(m_tag.rob), .agu_pdst(m_tag.pdst), .agu_rd_we(m_tag.rd_we),
      .cmt_loads, .cmt_stores, .sq_empty,
      .wake(ld_next_we), .wake_pdst(ld_next_pdst), .cancel(ld_cancel), .cancel_pdst(ld_cancel_preg),
      .wb_valid, .wb_we, .wb_pdst, .wb_rob, .wb_data,
      .req_valid(dc_req_valid), .req_ready(dc_req_ready), .req_we(dc_req_we), .req_unc(dc_req_unc),
      .req_addr(dc_req_addr), .req_wdata(dc_req_wdata), .req_wstrb(dc_req_wstrb), .rsp_kill(dc_rsp_kill),
      .rsp_hit(dc_rsp_hit), .rsp_rdata(dc_rsp_rdata), .rsp_wait(dc_rsp_wait), .rsp_id(dc_rsp_id),
      .fill(dc_fill)
  );

  p_dcache #(
      .MSHRS(4)
  ) u_dcache (
      .clk, .rst_n, .wr_idle(dc_wr_idle),
      .req_valid(dc_req_valid), .req_ready(dc_req_ready), .req_we(dc_req_we), .req_unc(dc_req_unc),
      .req_addr(dc_req_addr), .req_wdata(dc_req_wdata), .req_wstrb(dc_req_wstrb), .rsp_kill(dc_rsp_kill),
      .rsp_hit(dc_rsp_hit), .rsp_rdata(dc_rsp_rdata), .rsp_wait(dc_rsp_wait), .rsp_id(dc_rsp_id),
      .fill(dc_fill),
      .m_req_valid(d_req_valid), .m_req_ready(d_req_ready), .m_req_we(d_req_we),
      .m_req_addr(d_req_addr), .m_req_wdata(d_req_wdata), .m_req_wstrb(d_req_wstrb),
      .m_rsp_valid(d_rsp_valid), .m_rsp_rdata(d_rsp_rdata)
  );

  always_ff @(posedge clk) begin
    for (int p = 0; p < MP; p++) if (e_live[p] && e_tag[p].rd_we) prf[e_tag[p].pdst] <= e_res[p];
    if (wb_valid && wb_we) prf[wb_pdst] <= wb_data;
    if (fp_live && fp_tag.rd_we) prf[fp_tag.pdst] <= fp_data;
    if (fp_live) rob_flags[fp_tag.rob[RobW-1:0]] <= fp_flags;
  end

  // -------------------------------------------------------------- exceptions
  // Only the oldest pending exception matters; it is taken at commit.
  exc_t exc, exc_n, d_exc;
  exc_t [1:0] cand;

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
    cand[0].valid = x_live[0] && (b_exc || (b.dec.csr && csr_illegal));
    cand[0].rob   = x_tag[0].rob;
    cand[0].cause = b_exc ? CAUSE_FETCH_MISALIGNED : CAUSE_ILLEGAL;
    cand[0].tval  = b_exc ? b_target : {32'b0, b.instr};
    cand[1].valid = m_go && m_fault;
    cand[1].rob   = m_tag.rob;
    cand[1].cause = m_op.store ? CAUSE_STORE_ACCESS : CAUSE_LOAD_ACCESS;
    if (m_second && m_bad ? m_bad_pf : m_pf)
      cand[1].cause = m_op.store ? CAUSE_STORE_PAGE : CAUSE_LOAD_PAGE;
    cand[1].tval  = m_second && m_bad ? m_addr : m_va;

    exc_n = exc;
    if (killed(flush, exc.rob, rob_head)) exc_n.valid = 1'b0;
    for (int i = 0; i < 2; i++)
      if (cand[i].valid && (!exc_n.valid || younger(exc_n.rob, cand[i].rob, rob_head)))
        exc_n = cand[i];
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
  logic trap, commit_flush, cf_valid, instret_written;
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
      rob_new[i].ck      = has_ck[i];
      rob_new[i].load    = is_load[i];
      rob_new[i].store   = is_store[i];
      rob_new[i].mret    = u[i].dec.mret;
      rob_new[i].sret    = u[i].dec.sret;
      rob_new[i].fence_i = u[i].dec.fence_i;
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
    ready0     = rob_count != '0 && done[rob_head[RobW-1:0]] && !cf_valid;
    trap       = ready0 && exc.valid && exc.rob == rob_head;
    c_valid[0] = ready0 && !trap;
    // The others may be on the wrong path of a branch that was just resolved.
    more = ready0 && !trap;
    for (int i = 1; i < DW; i++) begin
      more = more && rob_count > rob_id_t'(i) && done[c_rob[i][RobW-1:0]]
          && !(exc.valid && exc.rob == c_rob[i])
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
      c_ck[i]   = c_valid[i] && c_ent[i].ck;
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
  assign commit_flush = trap || (c_valid[0] && (c_ent[0].mret || c_ent[0].sret || c_ent[0].resync));

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) cf_valid <= 1'b0;
    else cf_valid <= commit_flush;
  end
  always_ff @(posedge clk) begin
    cf_pc <= trap ? trap_vector : c_ent[0].mret ? mepc : c_ent[0].sret ? sepc : c_ent[0].pc + 64'd4;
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
      if (m_go && (m_fault || (!m_op.load && m_has_data))) done[m_tag.rob[RobW-1:0]] <= 1'b1;
      if (sd_done) done[sd_done_rob[RobW-1:0]] <= 1'b1;
      if (wb_valid) done[wb_rob[RobW-1:0]] <= 1'b1;
      if (fp_live) done[fp_tag.rob[RobW-1:0]] <= 1'b1;
      for (int i = 0; i < DW; i++)
        if (go[i]) done[rob_id[i][RobW-1:0]] <= is_exc[i] || !(is_int[i] || is_mem[i] || is_fp[i]);

      wfi_wait <= uq_valid[0] && uq_data[0].u.dec.wfi && rob_count == '0 && !sys_bad
               && !wfi_wake && !sys_busy && !flush.valid;

      if (go[0] && is_sys[0]) sys_busy <= 1'b1;
      else if (c_valid[0] || trap) sys_busy <= 1'b0;

      // A write to minstret already accounts for the writing instruction.
      if (csr_go && !csr_no_write && b.instr[31:20] == CSR_MINSTRET) instret_written <= 1'b1;
      else if (c_valid[0]) instret_written <= 1'b0;
    end
  end

  rv_priv #(
      .HART_ID(HART_ID)
  ) u_priv (
      .clk, .rst_n,
      .csr_valid(csr_go), .csr_addr(b.instr[31:20]), .csr_op(b.instr[13:12]),
      .csr_no_write, .csr_pc1(b.pc[1]), .csr_wdata, .csr_rdata, .csr_illegal,
      .trap_valid(trap), .trap_intr(exc.intr), .trap_cause(exc.cause), .trap_pc(c_ent[0].pc), .trap_tval(exc.tval),
      .mret(c_valid[0] && c_ent[0].mret), .sret(c_valid[0] && c_ent[0].sret),
      .retire(instret_written ? 3'd0 : 3'(c_num)),
      .fflags_set(c_flags), .fs_dirty(c_fs_dirty), .fs_off, .frm,
      .trap_vector, .mepc, .sepc,
      .irq_m_soft, .irq_m_timer, .irq_m_ext, .irq_s_ext, .mtime,
      .irq_valid, .irq_cause, .wfi_wake, .prv, .data_prv, .sum, .mxr, .sv39, .satp_ppn, .tvm, .tw, .tsr,
      .rvc_en, .pmp
  );

  logic unused;
  assign unused = &{1'b0, ic_wr_idle, ic_m_we, ic_m_wdata, ic_m_wstrb, fp_tag, rf_tag,
                    x_int, x_tag, x_live[MP-1:1], e_tag, c_ent, rn_all_free, m_last, b, wb_rob, m_tag, sd_done_rob};

  // A booked port 1 slot is never used by another instruction.
  assert property (@(posedge clk) disable iff (!rst_n) md_valid |-> !x_valid[1] || x_tag[1].late);
  // An empty ROB means every speculative register was returned.
  assert property (@(posedge clk) disable iff (!rst_n) rob_count == '0 |-> rn_all_free);
  assert property (@(posedge clk) disable iff (!rst_n) rob_count <= rob_id_t'(ROB_DEPTH));
  assert property (@(posedge clk) disable iff (!rst_n) !(ic_m_we && i_req_valid));
endmodule
