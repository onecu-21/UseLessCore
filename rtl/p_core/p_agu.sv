// Address stage of one memory port.
//
// The address is computed and checked in the execute stage: translation, PMP,
// address range. There is no time to translate after the addition, so the page
// of the base register is looked up while the lower 12 bits are added. If the
// sum lies in another page, the access takes one more cycle. It stays while
// its translation is missing and holds back the port meanwhile. An access that
// crosses a page is checked in two steps, page by page; the first failure
// counts.
//
// The port for loads also takes atomics. With STORES the port only gets plain
// stores.
module p_agu
  import rv_pkg::*;
  import p_pkg::*;
#(
    parameter bit STORES = 1'b0,
    parameter logic [63:0] RAM_BASE = 64'h8000_0000,
    parameter logic [63:0] RAM_SIZE = 64'h20_0000,
    parameter regions_t IO_BASE  = {IO_REGIONS{64'h0200_0000}},
    parameter regions_t IO_SIZE  = {IO_REGIONS{64'h1_0000}}
) (
    input  logic         clk,
    input  logic         rst_n,
    input  flush_t       flush,
    input  rob_id_t      rob_head,

    // Execute stage. Everything stays the same while `hold` is high.
    input  logic         in_valid,
    input  mem_op_t      in_op,
    input  iq_tag_t      in_tag,
    input  logic [63:0]  in_base,
    output logic         hold,       // the port has to wait

    // Translation and protection
    input  logic         xlate,
    input  priv_e        prv,
    input  logic         sum,
    input  logic         mxr,
    input  pmp_t [PMP_ENTRIES-1:0] pmp,
    input  logic         tlb_flush,
    output logic         walk,
    output logic [38:12] walk_vpn,
    input  logic         walked,     // a walk ended, maybe not for this port
    input  tlb_ent_t     walk_ent,
    input  logic         walk_pf,
    input  logic         walk_af,

    output logic         try_,       // early: an address may be there
    output logic         valid,      // the address is checked
    output mem_op_t      op,
    output iq_tag_t      tag,
    output logic         fault,
    output logic         io,
    output logic [63:0]  addr,       // physical; bits 11:0 are early too
    output logic [63:3]  word2,      // the word after it, maybe in another page
    output exc_t         exc
);
  logic live, second;
  logic again;      // not the first cycle: the address comes from registers
  logic other;      // the sum lies in another page than the base
  logic other_q;    // that was so in the last cycle
  logic [63:0] va, a, pa, total, va_q, a_q;  // va: address of this step, a: of the access
  logic [12:0] low;
  logic [63:12] first;  // physical page of the first step
  logic bad, bad_pf;    // the first step failed
  logic [2:0] len;      // access size - 1
  logic [12:0] last;    // last byte, relative to the first page
  logic [11:6] end_;
  logic [55:12] ppn;
  logic split, odd, bad_amo, hit, perm, wf_hit, known, done, pf, af, pmp_ok;

  // A walk that ends in a fault leaves no TLB entry. Its result is kept here
  // for the access that waits for it.
  logic wf_valid, wf_pf;
  logic [38:12] wf_vpn;

  function automatic logic canonical(input logic [63:38] x);
    return x == '0 || x == '1;
  endfunction

  assign total = in_base + {{52{in_op.imm[11]}}, in_op.imm};
  assign low   = {1'b0, in_base[11:0]} + {1'b0, in_op.imm};
  assign other = !again && low[12] != in_op.imm[11];
  assign a     = again ? a_q : {in_base[63:12], low[11:0]};
  assign va    = again ? va_q : {in_base[63:12], low[11:0]};
  assign tag   = in_tag;
  assign live  = in_valid && !killed(flush, tag.rob, rob_head);
  always_comb begin
    op = in_op;
    if (STORES) begin
      op.load   = 1'b0;
      op.store  = 1'b1;
      op.atomic = 1'b0;
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      again    <= 1'b0;
      second   <= 1'b0;
      other_q  <= 1'b0;
      wf_valid <= 1'b0;
    end else begin
      again   <= hold && live;
      other_q <= other;
      second  <= hold && live && (second || known);
      if (!hold || tlb_flush) wf_valid <= 1'b0;
      else if (walked && (walk_pf || walk_af)) wf_valid <= 1'b1;
    end
  end
  always_ff @(posedge clk) begin
    if (!again) begin
      a_q  <= total;
      va_q <= total;
    end
    if (known && !second) va_q <= {a[63:12] + 1'b1, 12'b0};
    if (!second) begin
      first  <= pa[63:12];
      bad    <= pf || af;
      bad_pf <= pf;
    end
    if (walked) begin
      wf_vpn <= walk_ent.vpn;
      wf_pf  <= walk_pf;
    end
  end

  always_comb begin
    case (op.funct3[1:0])
      2'd0: len = 3'd0;
      2'd1: len = 3'd1;
      2'd2: len = 3'd3;
      default: len = 3'd7;
    endcase
  end
  assign last  = {1'b0, a[11:0]} + 13'(len);
  assign split = last[12];
  assign odd   = (a[2:0] & len) != '0;
  assign end_  = split && !second ? 6'h3f : last[11:6];

  rv_tlb #(
      .ENTRIES(DTLB_DEPTH)
  ) u_tlb (
      .clk, .rst_n, .flush(tlb_flush), .vpn(va[38:12]), .w(op.store), .x(1'b0),
      .s_mode(prv == PRV_S), .sum, .mxr, .hit, .fault(perm), .ppn,
      .fill(walked && !walk_pf && !walk_af), .fill_ent(walk_ent)
  );
  rv_pmp u_pmp (
      .pmp, .lo(pa[55:6]), .hi(end_), .r(!op.store), .w(op.store),
      .x(1'b0), .m_mode(prv == PRV_M), .ok(pmp_ok)
  );

  // Atomics must be aligned and in RAM, device accesses aligned. Other
  // accesses may cross any boundary. Page faults come first.
  assign bad_amo = op.atomic && odd;
  assign wf_hit  = wf_valid && wf_vpn == va[38:12];
  assign known   = !other && (!xlate || !canonical(va[63:38]) || hit || wf_hit);
  assign pf      = xlate && (!canonical(va[63:38]) || (hit ? perm : wf_hit && wf_pf));
  assign pa      = xlate ? {8'b0, ppn, va[11:0]} : va;
  assign io      = in_regions(pa, IO_BASE, IO_SIZE);
  assign af      = bad_amo || !pmp_ok || !(io || in_region(pa, RAM_BASE, RAM_SIZE))
                || (xlate && !hit) || (io && (op.atomic || odd));
  assign done     = known && (!split || second);
  assign hold     = in_valid && !done;
  assign walk     = live && !known && !other;
  assign walk_vpn = va[38:12];

  assign try_  = in_valid && (again ? other_q : !other);
  assign valid = live && done;
  assign fault = pf || af || (second && bad);
  assign addr  = {second ? first : pa[63:12], a[11:0]};
  assign word2 = second ? pa[63:3] : pa[63:3] + 61'd1;

  always_comb begin
    exc       = '0;
    exc.valid = valid && fault;
    exc.rob   = tag.rob;
    exc.cause = op.store ? CAUSE_STORE_ACCESS : CAUSE_LOAD_ACCESS;
    if (second && bad ? bad_pf : pf) exc.cause = op.store ? CAUSE_STORE_PAGE : CAUSE_LOAD_PAGE;
    exc.tval  = second && bad ? a : va;
  end

  logic unused;
  assign unused = &{1'b0, last, walk_ent};

  assert property (@(posedge clk) disable iff (!rst_n)
                   in_valid |-> STORES == (in_op.store && !in_op.load));
endmodule
