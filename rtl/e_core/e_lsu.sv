// E-core load/store unit: translation, protection and range checks, then the
// memory accesses. It handles one instruction at a time.
//
// An access that crosses an 8-byte boundary becomes two aligned ones. If it
// also crosses a page, both pages are checked before the first access, so a
// store that traps has written nothing.
//
// A store is done when the memory has taken it. Nothing can go wrong after
// that, so its response is only counted; `idle` tells that all have arrived.
// In the same way a plain load is done early, with `late` set: its data comes
// with `late_valid`, and the next access must not start before that.
//
// `valid` and the inputs must stay stable until `done`.
module e_lsu
  import rv_pkg::*;
#(
    parameter logic [63:0] RAM_BASE = 64'h8000_0000,
    parameter logic [63:0] RAM_SIZE = 64'h20_0000,
    parameter logic [63:0] IO_BASE  = 64'h0200_0000,
    parameter logic [63:0] IO_SIZE  = 64'h1_0000,
    parameter int unsigned TLB_DEPTH = 8
) (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        valid,
    input  logic        load,     // SC and AMOs are load and store
    input  logic        store,
    input  logic        atomic,
    input  logic        fp,       // single precision fills the upper half with ones
    input  logic [ 4:0] funct5,
    input  logic [ 2:0] funct3,
    input  logic [63:0] addr,     // virtual
    input  logic [63:0] wdata,
    output logic        done,
    output logic [63:0] rdata,
    output logic        err,
    output logic        page_fault,
    output logic [63:0] err_addr,
    output logic        idle,
    output logic        late,
    output logic        late_valid,
    output logic [63:0] late_data,

    // Address translation
    input  logic        xlate,
    input  priv_e       prv,
    input  logic        sum,
    input  logic        mxr,
    input  pmp_t [PMP_ENTRIES-1:0] pmp,
    input  logic        tlb_flush,
    output logic        walk,
    output logic [38:12] walk_vpn,
    input  logic        walked,
    input  tlb_ent_t    walk_ent,
    input  logic        walk_pf,
    input  logic        walk_af,

    output logic        req_valid,
    input  logic        req_ready,
    output logic        req_we,
    output logic [63:0] req_addr,
    output logic [63:0] req_wdata,
    output logic [ 7:0] req_wstrb,
    input  logic        rsp_valid,
    input  logic [63:0] rsp_rdata
);
  localparam logic [4:0] LR = 5'b00010, SC = 5'b00011;

  // ---------------------------------------------------------------- the access
  logic [2:0] len;  // size - 1
  logic [7:0] size_mask;
  logic [15:0] strb;
  logic [63:0] va, pa;
  logic [63:12] next_page;
  logic [12:0] last;  // last byte, relative to the first page
  logic [63:3] first_word;
  logic crosses, split, odd;

  always_comb begin
    case (funct3[1:0])
      2'd0: size_mask = 8'h01;
      2'd1: size_mask = 8'h03;
      2'd2: size_mask = 8'h0f;
      default: size_mask = 8'hff;
    endcase
  end
  assign len     = {size_mask[7], size_mask[3], size_mask[1]};
  assign last    = {1'b0, addr[11:0]} + 13'(len);
  assign strb    = {8'b0, size_mask} << addr[2:0];
  assign crosses = strb[15:8] != '0;
  assign split   = last[12];
  assign odd     = (addr[2:0] & len) != '0;

  // ------------------------------------------------------------------- checks
  // `page2`: the first page is fine, now the second one is checked.
  logic page2, hit, perm, wf_valid, wf_pf, known, bad, canonical, pf, af, io, pmp_ok, checked;
  logic [55:12] ppn;
  logic [11:6] hi;

  assign va = page2 ? {next_page, 12'b0} : addr;
  assign hi = split && !page2 ? 6'h3f : last[11:6];
  rv_tlb #(
      .ENTRIES(TLB_DEPTH)
  ) u_tlb (
      .clk, .rst_n, .flush(tlb_flush), .vpn(va[38:12]), .w(store), .x(1'b0),
      .s_mode(prv == PRV_S), .sum, .mxr, .hit, .fault(perm), .ppn,
      .fill(walked && !walk_pf && !walk_af), .fill_ent(walk_ent)
  );
  rv_pmp u_pmp (
      .pmp, .lo(pa[55:6]), .hi({pa[55:12], hi}), .r(!store), .w(store), .x(1'b0),
      .m_mode(prv == PRV_M), .ok(pmp_ok)
  );

  // Atomics must be aligned and in RAM, device accesses aligned. Page faults
  // come first.
  assign canonical = va[63:38] == '0 || va[63:38] == '1;
  assign known     = !xlate || !canonical || hit || wf_valid;
  assign pf        = xlate && (!canonical || (hit ? perm : wf_pf));
  assign pa        = xlate ? {8'b0, ppn, va[11:0]} : va;
  assign io        = in_region(pa, IO_BASE, IO_SIZE);
  assign af        = (atomic && odd) || !pmp_ok || !(io || in_region(pa, RAM_BASE, RAM_SIZE))
                  || (xlate && !hit) || (io && (atomic || odd));
  // A fault is reported one cycle later: this keeps the long way through the
  // checks apart from the trap logic.
  assign bad        = valid && known && (pf || af);
  assign page_fault = pf;
  assign err_addr   = va;
  assign checked    = valid && known && !pf && !af && (!split || page2);
  assign walk       = valid && !known;
  assign walk_vpn   = va[38:12];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      page2    <= 1'b0;
      err      <= 1'b0;
      wf_valid <= 1'b0;
      wf_pf    <= 1'b0;
    end else begin
      err <= bad && !err;
      if (done) page2 <= 1'b0;
      else if (valid && known && !bad && split) page2 <= 1'b1;
      // A walk that ends in a fault leaves no TLB entry. The unit asks for one
      // page at a time and never gives up, so the result is for this access.
      if (done) wf_valid <= 1'b0;
      else if (walked && (walk_pf || walk_af)) begin
        wf_valid <= 1'b1;
        wf_pf    <= walk_pf;
      end
    end
  end
  always_ff @(posedge clk) begin
    next_page <= addr[63:12] + 1'b1;
    if (!page2) first_word <= pa[63:3];
  end

  // ----------------------------------------------------------------- accesses
  // Loads: send one or two requests, then collect as many responses. An AMO
  // reads first and writes when it has calculated the new value.
  logic sent, sent2;           // requests taken so far
  logic got;                   // the first half has arrived
  logic amo_write, amo_ready;  // the old value is there / the new one too
  logic resv_valid, resv_hit, is_amo, is_sc, sc_fail, wr, second, load_rsp, load_last, fire, plain;
  logic pend, pend_fp;         // a late load is on its way
  logic [2:0] pend_offset, pend_f3;
  logic [2:0] st_pend;
  logic [63:0] resv_addr, first, old, amo_result, amo_rs2, amo_new, sdata;
  logic [127:0] store_data;

  assign is_sc    = atomic && funct5 == SC;
  assign is_amo   = atomic && funct5 != SC && funct5 != LR;
  assign resv_hit = resv_valid && resv_addr == pa;
  assign sc_fail  = is_sc && !resv_hit;
  assign wr       = store && (!is_amo || amo_write);
  assign second   = sent;

  assign req_valid = checked && !sc_fail && !sent2 && (!sent || crosses) && !(&st_pend)
                  && !(amo_write && !amo_ready);
  assign req_we    = wr;
  assign fire      = req_valid && req_ready;
  assign req_addr  = {second ? (page2 ? pa[63:3] : pa[63:3] + 61'd1)
                             : (page2 ? first_word : pa[63:3]), 3'b000};
  assign sdata      = is_amo ? amo_new : wdata;
  assign store_data = {64'b0, sdata} << {addr[2:0], 3'b000};
  assign req_wdata = second ? store_data[127:64] : store_data[63:0];
  assign req_wstrb = second ? strb[15:8] : strb[7:0];

  // Responses arrive in order, and every store before a load is older.
  assign load_rsp   = rsp_valid && st_pend == '0 && !pend;
  assign late_valid = rsp_valid && st_pend == '0 && pend;
  assign plain      = !store && !atomic && !crosses;
  assign late       = plain && !err;
  assign load_last = load_rsp && (got || !crosses);
  assign idle      = st_pend == '0;

  always_comb begin
    if (err || (checked && sc_fail)) done = 1'b1;
    else if (wr || plain) done = fire && (second || !crosses);
    else done = load_last && !is_amo;
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      sent       <= 1'b0;
      sent2      <= 1'b0;
      got        <= 1'b0;
      amo_write  <= 1'b0;
      amo_ready  <= 1'b0;
      st_pend    <= '0;
      resv_valid <= 1'b0;
      pend       <= 1'b0;
    end else begin
      if (fire && plain) pend <= 1'b1;
      else if (late_valid) pend <= 1'b0;
      st_pend <= st_pend + 3'(fire && wr) - 3'(rsp_valid && st_pend != '0);
      if (done || (is_amo && load_last)) begin
        sent  <= 1'b0;
        sent2 <= 1'b0;
        got   <= 1'b0;
      end else begin
        if (fire) sent <= 1'b1;
        if (fire && sent) sent2 <= 1'b1;
        if (load_rsp) got <= 1'b1;
      end
      amo_write <= !done && (amo_write || (is_amo && load_last));
      amo_ready <= amo_write && !done;
      // Only an SC ends a reservation: no other agent writes to this memory.
      if (done && !err && is_sc) resv_valid <= 1'b0;
      if (done && !err && atomic && funct5 == LR) resv_valid <= 1'b1;
    end
  end
  always_ff @(posedge clk) begin
    if (load_rsp) first <= rsp_rdata;
    if (fire && plain) begin
      pend_offset <= addr[2:0];
      pend_f3     <= funct3;
      pend_fp     <= fp;
    end
    if (load_last) old <= value;
    if (done && !err && atomic && funct5 == LR) resv_addr <= pa;
    amo_new <= amo_result;
  end

  assign amo_rs2 = funct3[0] ? wdata : {{32{wdata[31]}}, wdata[31:0]};
  rv_amo_alu u_amo (.funct5, .mem(old), .rs2(amo_rs2), .result(amo_result));

  // ------------------------------------------------------------------ results
  // Align the loaded bytes to bit 0, then extend.
  logic [63:0] raw, value;
  logic [2:0] offset, f3;
  assign offset = pend ? pend_offset : addr[2:0];
  assign f3     = pend ? pend_f3 : funct3;
  assign raw = 64'((got ? {rsp_rdata, first} : {64'b0, rsp_rdata}) >> {offset, 3'b000});
  always_comb begin
    case (f3)
      3'd0: value = {{56{raw[7]}}, raw[7:0]};
      3'd1: value = {{48{raw[15]}}, raw[15:0]};
      3'd2: value = {{32{raw[31] || (pend ? pend_fp : fp)}}, raw[31:0]};
      3'd4: value = {56'b0, raw[7:0]};
      3'd5: value = {48'b0, raw[15:0]};
      3'd6: value = {32'b0, raw[31:0]};
      default: value = raw;
    endcase
    late_data = value;
    rdata = value;
    if (is_amo) rdata = old;
    if (is_sc) rdata = {63'b0, sc_fail};
  end

  logic unused;
  assign unused = &{1'b0, load, last[5:0]};

  assert property (@(posedge clk) disable iff (!rst_n) rsp_valid |-> st_pend != '0 || sent || pend);
endmodule
