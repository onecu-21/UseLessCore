// P-core fetch: one aligned block per cycle, along the path that p_bpred
// predicts. Return addresses come from a stack.
//
// Predictions never affect correctness: decode checks direct jumps and the
// integer pipe checks branches and indirect jumps. Both restore the branch
// history and the stack pointer when they redirect fetch.
module p_fetch
  import p_pkg::*;
#(
    parameter logic [63:0] RESET_PC = 64'h8000_0000
) (
    input  logic          clk,
    input  logic          rst_n,
    input  logic          redirect,
    input  redirect_t     redirect_to,
    input  train_t        train,

    // Return address for decode, if the return was not predicted
    input  ras_ptr_t      ret_ptr,
    output logic [63:1]   ret_addr,

    output logic          req_valid,
    input  logic          req_ready,
    output logic [63:0]   req_addr,        // virtual
    input  logic          req_page_fault,  // belongs to req_addr
    input  logic          rsp_valid,
    input  logic [FETCH_W-1:0][15:0] rsp_rdata,
    input  logic          rsp_err,

    output logic          out_valid,
    output block_t        out,
    input  logic [$clog2(BLKQ_DEPTH):0] out_count  // blocks waiting outside
);
  typedef struct packed {
    logic [63:BLK] block;
    slot_t       first;
    slot_t       last;
    logic        taken;
    logic [63:1] target;
    bpred_t      bp;
    logic        page_fault;
  } pend_t;

  logic [63:1] pc, pc_n, btb_target, target;
  ghr_t ghr, ghr_n;
  logic nopred, taken, fire;
  slot_t last;
  logic [$clog2(BTB_WAYS):0] not_taken;
  br_kind_e kind;
  bpred_t bp;

  p_bpred u_bpred (
      .clk, .rst_n, .next_block(pc_n[63:BLK]), .next_ghr(ghr_n),
      .block(pc[63:BLK]), .first(pc[BLK-1:1]), .off(nopred),
      .taken, .last, .kind, .target(btb_target), .not_taken,
      .way(bp.way), .useful(bp.useful), .victim(bp.victim), .train
  );
  assign bp.ghr = ghr;
  assign bp.ras = ras_ptr;

  // ------------------------------------------------------------ return stack
  // ras_ptr points at the top entry.
  logic [63:1] ras[RAS_DEPTH];
  ras_ptr_t ras_ptr, ras_n;
  logic push;
  assign ret_addr = ras[ret_ptr];
  assign target   = kind == BR_RET ? ras[ras_ptr] : btb_target;

  always_comb begin
    ras_n = ras_ptr;
    push  = 1'b0;
    if (redirect) begin
      if (redirect_to.restore) ras_n = redirect_to.ras;
      push = redirect_to.restore && redirect_to.call;
    end else if (fire && taken) begin
      if (kind == BR_CALL) ras_n = ras_ptr + 1'b1;
      if (kind == BR_RET) ras_n = ras_ptr - 1'b1;
      push = kind == BR_CALL;
    end
  end
  always_ff @(posedge clk) begin
    if (push) ras[ras_n] <= redirect ? redirect_to.link : {pc[63:BLK], last} + 1'b1;
  end

  // ------------------------------------------------------------------ next pc
  always_comb begin
    pc_n  = pc;
    ghr_n = ghr;
    if (redirect) begin
      pc_n = redirect_to.pc[63:1];
      if (redirect_to.restore) ghr_n = redirect_to.ghr;
    end else if (fire) begin
      pc_n  = taken ? target : {pc[63:BLK] + 1'b1, {(BLK - 1) {1'b0}}};
      ghr_n = ghr << not_taken;
      if (taken && kind == BR_COND) ghr_n = {ghr_n[GHR_W-2:0], 1'b1};
    end
  end

  // ----------------------------------------------------------------- requests
  pend_t pend[8];
  pend_t p;
  logic [2:0] pend_head, pend_tail;
  logic [3:0] inflight, drop, live;

  assign live      = inflight - drop;
  assign req_valid = !redirect && !inflight[3] && 5'(out_count) + 5'(live) < 5'(BLKQ_DEPTH);
  assign req_addr  = {pc[63:BLK], {BLK{1'b0}}};
  assign fire      = req_valid && req_ready;

  always_ff @(posedge clk) begin
    if (fire) pend[pend_tail] <= {pc[63:BLK], pc[BLK-1:1], last, taken, target, bp, req_page_fault};
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      pc        <= RESET_PC[63:1];
      nopred    <= 1'b0;
      ghr       <= '0;
      ras_ptr   <= '0;
      pend_head <= '0;
      pend_tail <= '0;
      inflight  <= '0;
      drop      <= '0;
    end else begin
      pc      <= pc_n;
      ghr     <= ghr_n;
      ras_ptr <= ras_n;
      if (redirect) nopred <= redirect_to.nopred;
      else if (fire) nopred <= 1'b0;
      if (fire) pend_tail <= pend_tail + 1'b1;
      if (rsp_valid) pend_head <= pend_head + 1'b1;
      inflight <= inflight + 4'(fire) - 4'(rsp_valid);
      if (redirect) drop <= inflight - 4'(rsp_valid);
      else if (rsp_valid && drop != '0) drop <= drop - 1'b1;
    end
  end

  // ---------------------------------------------------------------- responses
  assign p         = pend[pend_head];
  assign out_valid = rsp_valid && drop == '0;
  assign out       = {p.block, rsp_rdata, rsp_err, p.page_fault, p.first, p.last, p.taken,
                      p.target, p.bp};

  logic unused;
  assign unused = &{1'b0, redirect_to.pc[0]};
endmodule
