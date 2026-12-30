// E-core: single-issue, in-order, five stages.
//
//   F  e_fetch: sequential fetch into a queue
//   D  expand and decode, register read, static branch prediction
//   X  ALU, branch resolution, address generation, privilege checks
//   M  cache access, multiply, divide, floating point, CSR access, traps:
//      the commit point
//   W  register write; a load waits here for its data
//
// An instruction leaves M only when it is certain to complete or to trap, so
// nothing younger than a trapping instruction ever changes state. Long
// operations stay in M until they are done.
//
// A CSR instruction in M holds the next one in X until it is done, so X always
// sees the current mode and control bits. An interrupt replaces the
// instruction that would move from X to M.
module e_core
  import rv_pkg::*;
  import rv_fp_pkg::fflags_t;
#(
    parameter logic [63:0] RESET_PC = 64'h8000_0000,
    // Regions: see in_region for the rules. Any other address faults.
    parameter logic [63:0] RAM_BASE = 64'h8000_0000,
    parameter logic [63:0] RAM_SIZE = 64'h20_0000,
    // Instructions may also come from here, for a boot ROM
    parameter logic [63:0] ROM_BASE = RAM_BASE,
    parameter logic [63:0] ROM_SIZE = RAM_SIZE,
    parameter regions_t IO_BASE  = {IO_REGIONS{64'h0200_0000}},  // device registers
    parameter regions_t IO_SIZE  = {IO_REGIONS{64'h1_0000}},
    parameter int unsigned ITLB_DEPTH = 8,
    parameter int unsigned DTLB_DEPTH = 8,
    parameter int unsigned GRAINS = 2,  // PMP answers that the fetch keeps, power of two
    parameter int unsigned ICACHE_WAYS = 2,  // of 4 KiB
    parameter int unsigned DCACHE_WAYS = 2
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
    output logic [ 7:0] d_req_wstrb,  // for reads from devices the bytes that are wanted
    output logic        d_req_atomic,  // LR, or with d_req_we an AMO or SC
    output logic [ 4:0] d_req_funct5,
    output logic        d_req_track,   // from now on there must be a probe before the line changes
    input  logic        d_rsp_valid,
    input  logic [63:0] d_rsp_rdata,

    // Probes: the data cache drops this line, then `ready` comes. The memory may
    // not make it wait for anything.
    input  logic        prb_valid,
    output logic        prb_ready,
    input  logic [63:6] prb_line,

    // One completed instruction or interrupt per cycle, for verification. If it
    // writes a register, the data follows with trace_wr before the next one
    // completes, or in the same cycle.
    output logic        trace_valid,
    output logic        trace_intr,
    output logic [ 3:0] trace_cause,
    output logic [63:0] trace_pc,
    output logic [31:0] trace_instr,    // expanded
    output logic        trace_rvc,
    output logic        trace_rd_we,
    output logic        trace_rd_f,
    output logic        trace_wr,
    output logic [63:0] trace_wr_data
);
  typedef logic [5:0] reg_t;  // x0 to x31, then f0 to f31

  // What an instruction carries from decode to its end
  typedef struct packed {
    logic [63:0] pc;
    logic [31:0] instr;  // expanded
    logic        rvc;
    logic [15:0] raw;    // the compressed form
    dec_t        dec;
  } uop_t;

  logic x_valid, m_valid, w_valid, m_is_mem, m_commit, dc_idle;
  logic lsu_idle;  // all stores have taken effect
  uop_t x, m;

  logic x_fire, d_fire, m_done, d_redirect, x_redirect, m_redirect, redirect;
  logic [63:0] d_target, x_target, x_link, m_target;

  // -------------------------------------------------------- privileged state
  priv_e prv, data_prv;
  logic sum, mxr, sv39, tvm, tw, tsr, rvc_en, fs_off, irq_valid, wfi_wake, tlb_flush;
  logic [3:0] irq_cause;
  logic [55:12] satp_ppn;
  logic [2:0] frm;
  pmp_t [PMP_ENTRIES-1:0] pmp;

  // ----------------------------------------------------------- PMP checker
  // One for all. The walker goes first, for the load or store in M may be waiting
  // for it, and the instruction fetch last. It needs a check only when it enters
  // another 64-byte grain: the answers for the last ones are kept until a trap, a
  // return or a write to the PMP registers, all of which redirect from M.
  logic w_pmp, d_pmp, f_pmp, pmp_ok, f_grain_hit, f_grain_ans, f_grain_we;
  logic [55:6] d_pmp_lo;
  logic [11:6] d_pmp_hi;
  logic [GRAINS-1:0] f_grain_valid, f_grain_ok;
  logic [GRAINS-1:0][55:6] f_grain;
  logic [$clog2(GRAINS)-1:0] f_grain_next;

  // -------------------------------------------------------- page table walker
  logic f_walk, d_walk, f_walked, d_walked, walk_pf, walk_af;
  logic [38:12] d_walk_vpn;
  tlb_ent_t walk_ent;
  logic [63:0] f_va, f_pa;

  rv_ptw #(
      .RAM_BASE(RAM_BASE), .RAM_SIZE(RAM_SIZE)
  ) u_ptw (
      .clk, .rst_n, .flush(tlb_flush), .root(satp_ppn),
      .pmp_req(w_pmp), .pmp_ok,
      .i_req(f_walk), .i_vpn(f_va[38:12]), .d_req(d_walk), .d_vpn(d_walk_vpn),
      .i_done(f_walked), .d_done(d_walked), .ent(walk_ent), .page_fault(walk_pf),
      .access_fault(walk_af),
      .m_req_valid(w_req_valid), .m_req_ready(w_req_ready), .m_req_addr(w_req_addr),
      .m_rsp_valid(w_rsp_valid), .m_rsp_rdata(w_rsp_rdata)
  );

  // -------------------------------------------------------------------- fetch
  // The address is translated and checked in the cycle of the request, which
  // waits for a TLB miss. The result of a walk that ends in a fault is kept
  // until the next redirect.
  logic f_req, f_xlate, f_hit, f_perm, f_known, f_checked, f_canonical, f_pf, f_pmp_ok, f_bad;
  logic f_wf_valid, f_wf_pf, f_wf_hit;
  logic [38:12] f_wf_vpn;
  logic [55:12] f_ppn;
  logic f_valid, f_rvc, f_err, f_err_second, f_page_fault;
  logic [63:0] f_pc;
  logic [31:0] f_instr;

  assign f_xlate = sv39 && prv != PRV_M;
  rv_tlb #(
      .ENTRIES(ITLB_DEPTH)
  ) u_itlb (
      .clk, .rst_n, .flush(tlb_flush), .vpn(f_va[38:12]), .w(1'b0), .x(1'b1),
      .s_mode(prv == PRV_S), .sum, .mxr, .hit(f_hit), .fault(f_perm), .ppn(f_ppn),
      .fill(f_walked && !walk_pf && !walk_af), .fill_ent(walk_ent)
  );
  assign d_pmp = m_is_mem && !w_pmp;
  assign f_pmp = !m_is_mem && !w_pmp;
  rv_pmp u_pmp (
      .pmp, .lo(w_pmp ? w_req_addr[55:6] : m_is_mem ? d_pmp_lo : f_pa[55:6]),
      .hi(w_pmp ? w_req_addr[11:6] : m_is_mem ? d_pmp_hi : f_pa[11:6]),
      .r(w_pmp || (d_pmp && !m.dec.store)), .w(d_pmp && m.dec.store), .x(f_pmp),
      .m_mode(!w_pmp && (m_is_mem ? data_prv : prv) == PRV_M), .ok(pmp_ok)
  );
  always_comb begin
    f_grain_hit = 1'b0;
    f_grain_ans = 1'b0;
    for (int i = 0; i < GRAINS; i++) begin
      if (f_grain_valid[i] && f_grain[i] == f_pa[55:6]) begin
        f_grain_hit = 1'b1;
        f_grain_ans = f_grain_ans | f_grain_ok[i];
      end
    end
  end
  assign f_pmp_ok   = f_grain_hit ? f_grain_ans : pmp_ok;
  assign f_checked  = f_known && (f_grain_hit || f_pmp);
  assign f_grain_we = f_pmp && f_req && f_known && !f_grain_hit;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      f_grain_valid <= '0;
      f_grain_next  <= '0;
    end else if (m_redirect) f_grain_valid <= '0;
    else if (f_grain_we) begin
      f_grain_valid[f_grain_next] <= 1'b1;
      f_grain_next                <= f_grain_next + 1'b1;
    end
  end
  always_ff @(posedge clk) begin
    if (f_grain_we) begin
      f_grain[f_grain_next]    <= f_pa[55:6];
      f_grain_ok[f_grain_next] <= pmp_ok;
    end
  end
  assign f_canonical = f_va[63:38] == '0 || f_va[63:38] == '1;
  assign f_wf_hit    = f_wf_valid && f_wf_vpn == f_va[38:12];
  assign f_known     = !f_xlate || !f_canonical || f_hit || f_wf_hit;
  assign f_pf        = f_xlate && (!f_canonical || (f_hit ? f_perm : f_wf_pf));
  assign f_pa        = f_xlate ? {8'b0, f_ppn, f_va[11:0]} : f_va;
  assign f_bad       = f_checked && (f_pf || (f_xlate && !f_hit) || !f_pmp_ok
                                   || !(in_region(f_pa, RAM_BASE, RAM_SIZE) || in_region(f_pa, ROM_BASE, ROM_SIZE)));
  assign f_walk      = f_req && !f_known;

  // Both caches answer a hit in the next cycle. They write through, so the
  // walker and the instruction fetch find every store in the memory.
  logic ic_ready, ic_valid, ic_err, ic_idle, i_m_we, dc_req, dc_ready, dc_we, dc_unc, dc_atomic, dc_valid, dc_err;
  logic [8:0] ic_nc;
  logic [63:0] ic_rdata, i_m_wdata, dc_addr, dc_wdata, dc_rdata;
  logic [7:0] i_m_wstrb, dc_wstrb;
  rv_cache #(
      .WAYS(ICACHE_WAYS)
  ) u_icache (
      .clk, .rst_n, .inval(m_commit && m.dec.fence_i), .wr_idle(ic_idle),
      .req_valid(f_req && f_checked && !f_bad), .req_ready(ic_ready), .req_we(1'b0), .req_unc(1'b0),
      .req_err(1'b0), .req_addr(f_pa), .req_wdata('0), .req_wstrb('0),
      .rsp_valid(ic_valid), .rsp_rdata(ic_rdata), .rsp_err(ic_err),
      .m_req_valid(i_req_valid), .m_req_ready(i_req_ready), .m_req_we(i_m_we),
      .m_req_addr(i_req_addr), .m_req_wdata(i_m_wdata), .m_req_wstrb(i_m_wstrb),
      .m_rsp_valid(i_rsp_valid), .m_rsp_rdata(i_rsp_rdata),
      .req_atomic(1'b0), .req_funct5('0), .wr_done(ic_nc[8]), .prb_valid(1'b0), .prb_ready(ic_nc[7]), .prb_line('0),
      .m_req_atomic(ic_nc[6]), .m_req_funct5(ic_nc[5:1]), .m_req_track(ic_nc[0])
  );
  rv_cache #(
      .WAYS(DCACHE_WAYS)
  ) u_dcache (
      .clk, .rst_n, .inval(1'b0), .wr_idle(dc_idle), .wr_done(lsu_idle),
      .req_valid(dc_req), .req_ready(dc_ready), .req_we(dc_we), .req_unc(dc_unc), .req_err(1'b0),
      .req_addr(dc_addr), .req_wdata(dc_wdata), .req_wstrb(dc_wstrb),
      .rsp_valid(dc_valid), .rsp_rdata(dc_rdata), .rsp_err(dc_err),
      .m_req_valid(d_req_valid), .m_req_ready(d_req_ready), .m_req_we(d_req_we),
      .m_req_addr(d_req_addr), .m_req_wdata(d_req_wdata), .m_req_wstrb(d_req_wstrb),
      .m_rsp_valid(d_rsp_valid), .m_rsp_rdata(d_rsp_rdata),
      .req_atomic(dc_atomic), .req_funct5(m.instr[31:27]), .prb_valid, .prb_ready, .prb_line,
      .m_req_atomic(d_req_atomic), .m_req_funct5(d_req_funct5), .m_req_track(d_req_track)
  );

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) f_wf_valid <= 1'b0;
    else if (redirect) f_wf_valid <= 1'b0;
    else if (f_walked && (walk_pf || walk_af)) f_wf_valid <= 1'b1;
  end
  always_ff @(posedge clk) begin
    if (f_walked) begin
      f_wf_vpn <= walk_ent.vpn;
      f_wf_pf  <= walk_pf;
    end
  end

  assign redirect = m_redirect || x_redirect || d_redirect;
  e_fetch #(
      .RESET_PC(RESET_PC)
  ) u_fetch (
      .clk, .rst_n, .redirect,
      .redirect_pc(m_redirect ? m_target : x_redirect ? x_target : d_target), .rvc_en,
      .req_valid(f_req), .req_ready(ic_ready && f_checked), .req_addr(f_va), .req_bad(f_bad),
      .req_page_fault(f_pf), .rsp_valid(ic_valid), .rsp_rdata(ic_rdata),
      .out_valid(f_valid), .out_ready(d_fire), .out_pc(f_pc), .out_instr(f_instr), .out_rvc(f_rvc),
      .out_err(f_err), .out_err_second(f_err_second), .out_page_fault(f_page_fault)
  );

  // ------------------------------------------------------------------- decode
  uop_t d;
  dec_t raw_dec, d_dec;
  logic c_bad, d_taken;
  logic [31:0] c_instr, d_instr;
  logic [63:0] regs[64];
  reg_t d_r1, d_r2, d_r3;

  rv_cexp u_cexp (.c(f_instr[15:0]), .instr(c_instr), .illegal(c_bad));
  rv_decoder u_dec (.instr(d_instr), .dec(raw_dec));

  assign d_instr = f_rvc ? c_instr : f_instr;
  always_comb begin
    d_dec = raw_dec;
    if (f_rvc && c_bad) begin
      d_dec         = '0;
      d_dec.illegal = 1'b1;
    end
  end
  assign d = {f_pc, d_instr, f_rvc, f_instr[15:0], d_dec};

  assign d_r1 = {d_dec.rs1_f, d_instr[19:15]};
  assign d_r2 = {d_dec.rs2_f, d_instr[24:20]};
  assign d_r3 = {1'b1, d_instr[31:27]};

  // Direct jumps are taken here, and backward branches are predicted taken.
  assign d_taken    = d_dec.jal || (d_dec.branch && d_dec.imm[63]);
  assign d_target   = f_pc + d_dec.imm;
  assign d_fire     = f_valid && (!x_valid || x_fire) && !m_redirect && !x_redirect;
  assign d_redirect = d_fire && d_taken;

  // The register being written this cycle is bypassed to the read ports.
  // For a load that is the data from the memory; it goes to registers only,
  // so an instruction in X that needs it starts one cycle later.
  reg_t w_rd;
  logic w_load, w_stall, late_valid;
  logic [63:0] w_data, w_data_q, late_data;
  assign w_data  = w_load ? late_data : w_data_q;
  assign w_stall = w_load && !late_valid;
  function automatic logic [63:0] read_reg(input reg_t r, input logic [63:0] stored,
                                           input logic wv, input reg_t wr, input logic [63:0] wd);
    if (r == '0) return '0;
    if (wv && wr == r) return wd;
    return stored;
  endfunction
  always_ff @(posedge clk) if (w_valid) regs[w_rd] <= w_data;

  // ------------------------------------------------------------------ execute
  logic x_err, x_err_second, x_page_fault, x_pred;
  logic [63:0] x_rs1_q, x_rs2_q, x_rs3_q, x_rs1_w, x_rs2_w, x_rs3_w, x_rs1, x_rs2, x_rs3;
  logic x_m_hit1, x_m_hit2, x_m_hit3, x_w_hit1, x_w_hit2, x_w_hit3;
  logic x_long, x_only_data, m_result_ready, x_hazard, x_cond, x_taken, x_exc, x_sys_bad;
  logic [63:0] x_opa, x_opb, x_alu, x_tval, x_sum, x_jump, m_result;
  reg_t x_r1, x_r2, x_r3, m_rd;
  logic [3:0] x_cause;

  assign x_r1 = {x.dec.rs1_f, x.instr[19:15]};
  assign x_r2 = {x.dec.rs2_f, x.instr[24:20]};
  assign x_r3 = {1'b1, x.instr[31:27]};
  assign m_rd = {m.dec.rd_f, m.instr[11:7]};

  // Forwarding: the newest writer wins, so M is checked before W. Only ALU
  // results are ready in M; users of all others wait until they are in W.
  // The floating-point divider needs a cycle between two operations.
  assign x_m_hit1       = m_valid && m.dec.rd_we && x.dec.use_rs1 && m_rd == x_r1;
  assign x_m_hit2       = m_valid && m.dec.rd_we && x.dec.use_rs2 && m_rd == x_r2;
  assign x_m_hit3       = m_valid && m.dec.rd_we && x.dec.use_rs3 && m_rd == x_r3;
  assign m_result_ready = !m.dec.load && !m.dec.csr && !m.dec.mul && !m.dec.div && !m.dec.fp;
  assign x_w_hit1       = w_valid && w_rd == x_r1;
  assign x_w_hit2       = w_valid && w_rd == x_r2;
  assign x_w_hit3       = w_valid && w_rd == x_r3;
  // The data of a store only has to reach a register, like that of the load in W.
  assign x_only_data    = x.dec.store && late_valid;
  // Long operations cannot be held at their end, so they do not start while a
  // load may still be waiting for its data.
  assign x_long         = x.dec.mul || x.dec.div || x.dec.fp;
  assign x_hazard       = ((x_m_hit1 || x_m_hit2) && !m_result_ready) || x_m_hit3
                       || (w_load && ((x.dec.use_rs1 && x_w_hit1) || (x.dec.use_rs2 && x_w_hit2 && !x_only_data)
                                      || (x.dec.use_rs3 && x_w_hit3)))
                       || (x_long && ((m_valid && m.dec.load) || w_stall))
                       || (m_valid && m.dec.csr);
  assign x_rs1_w        = x_w_hit1 ? w_data : x_rs1_q;
  assign x_rs2_w        = x_w_hit2 ? w_data : x_rs2_q;
  assign x_rs3_w        = x_w_hit3 ? w_data : x_rs3_q;
  assign x_rs1          = x_m_hit1 ? m_result : x_w_hit1 ? w_data_q : x_rs1_q;
  assign x_rs2          = x_m_hit2 ? m_result : x_w_hit2 ? w_data_q : x_rs2_q;
  assign x_rs3          = x_w_hit3 ? w_data_q : x_rs3_q;

  always_comb begin
    case (x.dec.opa_sel)
      OPA_PC:   x_opa = x.pc;
      OPA_ZERO: x_opa = '0;
      default:  x_opa = x_rs1;
    endcase
  end
  // Atomics have no offset; their immediate is zero.
  assign x_opb = x.dec.opb_imm || x.dec.atomic ? x.dec.imm : x_rs2;

  rv_alu u_alu (.op(x.dec.alu_op), .w(x.dec.alu_w), .a(x_opa), .b(x_opb), .result(x_alu));

  always_comb begin
    case (x.instr[14:13])
      2'b00:   x_cond = x_rs1 == x_rs2;
      2'b10:   x_cond = $signed(x_rs1) < $signed(x_rs2);
      default: x_cond = x_rs1 < x_rs2;
    endcase
    x_taken = (x.dec.branch && (x_cond ^ x.instr[12])) || x.dec.jal || x.dec.jalr;
  end
  assign x_sum    = (x.dec.jalr ? x_rs1 : x.pc) + x.dec.imm;
  assign x_jump   = {x_sum[63:1], x_sum[0] && !x.dec.jalr};
  assign x_link   = x.pc + (x.rvc ? 64'd2 : 64'd4);
  assign x_target = x_taken ? x_jump : x_link;

  // Instructions that the current mode may not execute, or that need
  // floating-point state or a valid frm. CSRs check themselves.
  assign x_sys_bad = (x.dec.mret && prv != PRV_M)
                  || (x.dec.sret && (prv == PRV_U || (prv == PRV_S && tsr)))
                  || (x.dec.wfi && (prv == PRV_U || (prv == PRV_S && tw)))
                  || (x.dec.sfence && (prv == PRV_U || (prv == PRV_S && tvm)))
                  || (x.dec.fp_any && (fs_off || (x.dec.fp_dyn && frm > 3'd4)));

  always_comb begin
    x_exc   = 1'b1;
    x_cause = CAUSE_ILLEGAL;
    x_tval  = '0;
    if (irq_valid) begin
      x_cause = irq_cause;
    end else if (x_err) begin
      x_cause = x_page_fault ? CAUSE_FETCH_PAGE : CAUSE_FETCH_ACCESS;
      x_tval  = x.pc + (x_err_second ? 64'd2 : 64'd0);
    end else if (x.dec.illegal || x_sys_bad) begin
      x_tval = x.rvc ? {48'b0, x.raw} : {32'b0, x.instr};
    end else if (x.dec.ecall) begin
      x_cause = CAUSE_ECALL_U | {2'b00, prv};
    end else if (x.dec.ebreak) begin
      x_cause = CAUSE_BREAKPOINT;
      x_tval  = x.pc;
    end else if (x_taken && x_jump[1] && !rvc_en) begin
      x_cause = CAUSE_FETCH_MISALIGNED;
      x_tval  = x_jump;
    end else begin
      x_exc = 1'b0;
    end
  end

  assign x_fire     = x_valid && !x_hazard && (!m_valid || m_done) && !m_redirect;
  assign x_redirect = x_fire && x_taken != x_pred;

  // ------------------------------------------------------------------- memory
  logic m_exc, m_intr, m_resync, lsu_done, lsu_err, lsu_pf, lsu_late;
  logic csr_illegal, csr_go, csr_no_write, m_trap;
  logic [63:0] m_tval, m_wdata, m_next, lsu_rdata, lsu_err_addr, csr_rdata, trap_vector, mepc, sepc;
  logic [63:0] trap_tval, m_data;
  logic [3:0] m_cause, trap_cause;

  // An instruction with m_exc has no other control signal set.
  assign m_is_mem = m_valid && (m.dec.load || m.dec.store);

  e_lsu #(
      .RAM_BASE(RAM_BASE), .RAM_SIZE(RAM_SIZE), .IO_BASE(IO_BASE), .IO_SIZE(IO_SIZE),
      .TLB_DEPTH(DTLB_DEPTH)
  ) u_lsu (
      .clk, .rst_n,
      .valid(m_is_mem && !w_stall), .load(m.dec.load), .store(m.dec.store), .atomic(m.dec.atomic),
      .fp(m.dec.rd_f), .funct5(m.instr[31:27]), .funct3(m.instr[14:12]), .addr(m_result),
      .wdata(m_wdata), .done(lsu_done), .rdata(lsu_rdata), .err(lsu_err), .page_fault(lsu_pf),
      .err_addr(lsu_err_addr), .late(lsu_late), .late_valid, .late_data,
      .xlate(sv39 && data_prv != PRV_M), .prv(data_prv), .sum, .mxr, .tlb_flush,
      .pmp_lo(d_pmp_lo), .pmp_hi(d_pmp_hi), .pmp_ok, .pmp_busy(w_pmp),
      .walk(d_walk), .walk_vpn(d_walk_vpn), .walked(d_walked), .walk_ent, .walk_pf, .walk_af,
      .req_valid(dc_req), .req_ready(dc_ready), .req_we(dc_we), .req_unc(dc_unc), .req_addr(dc_addr),
      .req_wdata(dc_wdata), .req_wstrb(dc_wstrb), .rsp_valid(dc_valid), .rsp_rdata(dc_rdata),
      .req_atomic(dc_atomic), .prb_valid(prb_valid && prb_ready), .prb_line
  );

  // These units start on the way into M and cannot be cancelled there.
  logic mul_done, fp_done, x_go;
  logic [63:0] mul_result, fpu_result;
  logic [2:0] x_rm;
  fflags_t m_flags;

  assign x_go = x_fire && !x_exc;
  assign x_rm = x.dec.fp_dyn ? frm : x.instr[14:12];
  e_fpu u_fpu (
      .clk, .rst_n,
      .mul_start(x_go && (x.dec.mul || x.dec.div)), .fp_start(x_go && x.dec.fp), .mul_div(x.dec.div),
      .mul_w(x.dec.alu_w), .instr(x.instr), .rm(x_rm), .a(x_rs1), .b(x_rs2), .c(x_rs3),
      .mul_done, .mul_result, .fp_done, .fp_result(fpu_result), .fp_flags(m_flags)
  );

  // Everything fetched so far may be stale after these.
  assign m_resync = m.dec.fence_i || m.dec.sfence
                 || (m.dec.csr && (m.instr[31:20] == CSR_SATP || m.instr[31:20] == CSR_MISA
                                   || m.instr[31:27] == 5'h07));

  always_comb begin
    m_done = m_valid;
    if (m.dec.load || m.dec.store) m_done = lsu_done;
    if (m.dec.mul || m.dec.div) m_done = mul_done;
    if (m.dec.fp) m_done = fp_done;
    if (m.dec.wfi) m_done = m_valid && wfi_wake;
    // The walker and the instruction fetch have to see all earlier stores, and
    // a store may clear an interrupt before a trap returns.
    if (m_resync || m.dec.mret || m.dec.sret || m.dec.fence_w) m_done = m_valid && lsu_idle;
    if (w_stall) m_done = 1'b0;
  end

  always_comb begin
    m_trap     = m_done;
    trap_cause = m_cause;
    trap_tval  = m_tval;
    if (m_exc) begin
    end else if (m.dec.csr && csr_illegal) begin
      trap_cause = CAUSE_ILLEGAL;
      trap_tval  = {32'b0, m.instr};
    end else if (m_is_mem && lsu_err) begin
      if (m.dec.store) trap_cause = lsu_pf ? CAUSE_STORE_PAGE : CAUSE_STORE_ACCESS;
      else trap_cause = lsu_pf ? CAUSE_LOAD_PAGE : CAUSE_LOAD_ACCESS;
      trap_tval = lsu_err_addr;
    end else begin
      m_trap = 1'b0;
    end
  end
  assign m_commit     = m_done && !m_trap;
  assign csr_go       = m_commit && m.dec.csr;
  assign csr_no_write = m.instr[13] && m.instr[19:15] == 5'd0;

  // FCLASS and FMV to an integer register have no flags. Any other operation
  // counts as changing them.
  logic m_has_flags;
  assign m_has_flags = m.dec.fp && !(m.instr[4] && m.instr[31:27] == 5'b11100);

  rv_priv u_priv (
      .clk, .rst_n, .hart_id,
      .csr_valid(csr_go), .csr_addr(m.instr[31:20]), .csr_op(m.instr[13:12]), .csr_no_write,
      .csr_pc1(m.pc[1]), .csr_wdata(m_wdata), .csr_rdata, .csr_illegal,
      .trap_valid(m_trap), .trap_intr(m_intr), .trap_cause, .trap_pc(m.pc), .trap_tval, .trap_vector,
      .mret(m_commit && m.dec.mret), .sret(m_commit && m.dec.sret), .mepc, .sepc,
      .retire({2'b0, m_commit}), .fflags_set(m_commit && m_has_flags ? m_flags : '0),
      .fs_dirty(m_commit && (m_has_flags || m.dec.rd_f)),
      .irq_m_soft, .irq_m_timer, .irq_m_ext, .irq_s_ext, .mtime,
      .irq_valid, .irq_cause, .wfi_wake, .prv, .data_prv, .sum, .mxr, .sv39, .satp_ppn, .tvm, .tw, .tsr,
      .rvc_en, .fs_off, .frm, .pmp
  );

  // Not taken from m_commit, for that would be a combinational path from the
  // memory port through the walker back to it.
  assign tlb_flush  = m_valid && m_resync && lsu_idle && !w_stall;
  assign m_redirect = m_trap || (m_commit && (m.dec.mret || m.dec.sret || m_resync));
  always_comb begin
    if (m_trap) m_target = trap_vector;
    else if (m.dec.mret) m_target = mepc;
    else if (m.dec.sret) m_target = sepc;
    else m_target = m_next;
  end

  always_comb begin
    m_data = m_result;
    if (m.dec.load) m_data = lsu_rdata;
    if (m.dec.csr) m_data = csr_rdata;
    if (m.dec.mul || m.dec.div) m_data = mul_result;
    if (m.dec.fp) m_data = fpu_result;
  end

  // ------------------------------------------------------- pipeline registers
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      x_valid <= 1'b0;
      m_valid <= 1'b0;
      w_valid <= 1'b0;
      w_load  <= 1'b0;
    end else begin
      if (m_redirect) x_valid <= 1'b0;
      else if (d_fire) x_valid <= 1'b1;
      else if (x_fire) x_valid <= 1'b0;

      if (x_fire) m_valid <= 1'b1;
      else if (m_done) m_valid <= 1'b0;

      if (!w_stall) begin
        w_valid <= m_commit && m.dec.rd_we;
        w_load  <= m_commit && m.dec.load && lsu_late;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (d_fire) begin
      x            <= d;
      x_err        <= f_err;
      x_err_second <= f_err_second;
      x_page_fault <= f_page_fault;
      x_pred       <= d_taken;
      x_rs1_q      <= read_reg(d_r1, regs[d_r1], w_valid, w_rd, w_data);
      x_rs2_q      <= read_reg(d_r2, regs[d_r2], w_valid, w_rd, w_data);
      x_rs3_q      <= read_reg(d_r3, regs[d_r3], w_valid, w_rd, w_data);
    end else begin
      // A waiting instruction keeps values that pass through W only once.
      x_rs1_q <= x_rs1_w;
      x_rs2_q <= x_rs2_w;
      x_rs3_q <= x_rs3_w;
    end

    if (x_fire) begin
      m        <= x;
      if (x_exc) m.dec <= '0;
      m_exc    <= x_exc;
      m_intr   <= irq_valid;
      m_cause  <= x_cause;
      m_tval   <= x_tval;
      m_next   <= x_link;
      m_result <= x.dec.jal || x.dec.jalr ? x_link : x_alu;
      if (x.dec.csr) m_wdata <= x.instr[14] ? {59'b0, x.instr[19:15]} : x_rs1;
      else m_wdata <= x_m_hit2 ? m_result : x_rs2_w;
    end

    if (!w_stall) begin
      w_rd     <= m_rd;
      w_data_q <= m_data;
    end
  end

  // Fields that only earlier stages need
  logic unused;
  assign unused = &{1'b0, m, ic_nc, dc_idle, ic_err, ic_idle, i_m_we, i_m_wdata, i_m_wstrb, dc_err};

  // -------------------------------------------------------------------- trace
  assign trace_valid   = m_commit;
  assign trace_intr    = m_trap && m_intr;
  assign trace_cause   = trap_cause;
  assign trace_pc      = m.pc;
  assign trace_instr   = m.instr;
  assign trace_rvc     = m.rvc;
  assign trace_rd_we   = m.dec.rd_we;
  assign trace_rd_f    = m.dec.rd_f;
  assign trace_wr      = w_valid && !w_stall;
  assign trace_wr_data = w_data;
endmodule
