// P-core fetch: one aligned 8-byte block (two instructions) per cycle, with
// the next block chosen by a branch target buffer and a gshare predictor.
//
// Predictions never affect correctness: decode checks direct jumps and the
// integer pipe checks branches and indirect jumps.
module p_fetch
  import p_pkg::*;
#(
    parameter logic [63:0] RESET_PC = 64'h8000_0000,
    parameter logic [63:0] RAM_BASE = 64'h8000_0000,
    parameter logic [63:0] RAM_SIZE = 64'h20_0000
) (
    input  logic          clk,
    input  logic          rst_n,
    input  logic          redirect,
    input  logic [63:0]   redirect_pc,
    input  ghr_t          redirect_ghr,
    input  train_t        train,

    output logic          req_valid,
    input  logic          req_ready,
    output logic          req_err,
    output logic [63:0]   req_addr,
    input  logic          rsp_valid,
    input  logic [63:0]   rsp_rdata,
    input  logic          rsp_err,

    output logic [1:0]    push_n,
    output finstr_t [1:0] push_data,
    input  logic [$clog2(IBUF_DEPTH):0] ibuf_count
);
  localparam int unsigned BtbW = $clog2(BTB_DEPTH);
  localparam int unsigned TagW = 16;

  typedef struct packed {
    logic [TagW-1:0] tag;
    logic            slot;
    logic            cond;
    logic [63:2]     target;
  } btb_t;

  typedef struct packed {
    logic [63:3] block;
    logic [1:0]  mask;
    logic        taken;
    logic        slot;
    logic [63:2] target;
    ghr_t        ghr;
    logic [1:0]  ctr;
  } pend_t;

  logic [63:2] pc, pc_n;
  ghr_t ghr, ghr_n;

  // --------------------------------------------------------------- prediction
  // The RAMs are read with the next pc, so their outputs belong to `pc`.
  logic [BTB_DEPTH-1:0] btb_valid;
  btb_t btb_q;
  logic [1:0] ctr_q, ctr_new;
  logic btb_hit, taken, fire;

  assign btb_hit = btb_valid[pc[3+:BtbW]] && btb_q.tag == pc[3+BtbW+:TagW] && btb_q.slot >= pc[2];
  assign taken   = btb_hit && (!btb_q.cond || ctr_q[1]);

  always_comb begin
    pc_n  = pc;
    ghr_n = ghr;
    if (redirect) begin
      pc_n  = redirect_pc[63:2];
      ghr_n = redirect_ghr;
    end else if (fire) begin
      pc_n = taken ? btb_q.target : {pc[63:3] + 1'b1, 1'b0};
      if (btb_hit && btb_q.cond) ghr_n = {ghr[GHR_W-2:0], taken};
    end
  end

  always_comb begin
    ctr_new = train.ctr;
    if (train.taken && train.ctr != 2'd3) ctr_new = train.ctr + 2'd1;
    if (!train.taken && train.ctr != 2'd0) ctr_new = train.ctr - 2'd1;
  end

  rv_ram #(
      .DEPTH(BTB_DEPTH), .WIDTH($bits(btb_t))
  ) u_btb (
      .clk, .re(1'b1), .raddr(pc_n[3+:BtbW]), .rdata(btb_q),
      .we(train.valid && train.taken), .waddr(train.pc[3+:BtbW]),
      .wdata({train.pc[3+BtbW+:TagW], train.pc[2], train.cond, train.target[63:2]})
  );
  rv_ram #(
      .DEPTH(2 ** GHR_W), .WIDTH(2)
  ) u_pht (
      .clk, .re(1'b1), .raddr(pc_n[3+:GHR_W] ^ ghr_n), .rdata(ctr_q),
      .we(train.valid && train.cond), .waddr(train.pc[3+:GHR_W] ^ train.ghr), .wdata(ctr_new)
  );

  // ----------------------------------------------------------------- requests
  pend_t pend[8];
  pend_t p;
  logic [2:0] pend_head, pend_tail;
  logic [3:0] inflight, drop, live;

  assign live      = inflight - drop;
  assign req_valid = !redirect && !inflight[3]
                  && 6'(ibuf_count) + {1'b0, live, 1'b0} + 6'd2 <= 6'(IBUF_DEPTH);
  assign req_addr  = {pc[63:3], 3'b000};
  assign req_err   = req_addr - RAM_BASE >= RAM_SIZE;
  assign fire      = req_valid && req_ready;

  always_ff @(posedge clk) begin
    if (fire)
      pend[pend_tail] <= {pc[63:3], !(taken && !btb_q.slot), !pc[2], taken, btb_q.slot,
                          btb_q.target, ghr, ctr_q};
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      pc        <= RESET_PC[63:2];
      ghr       <= '0;
      btb_valid <= '0;
      pend_head <= '0;
      pend_tail <= '0;
      inflight  <= '0;
      drop      <= '0;
    end else begin
      pc  <= pc_n;
      ghr <= ghr_n;
      if (train.valid && train.taken) btb_valid[train.pc[3+:BtbW]] <= 1'b1;
      if (fire) pend_tail <= pend_tail + 1'b1;
      if (rsp_valid) pend_head <= pend_head + 1'b1;
      inflight <= inflight + 4'(fire) - 4'(rsp_valid);
      if (redirect) drop <= inflight - 4'(rsp_valid);
      else if (rsp_valid && drop != '0) drop <= drop - 1'b1;
    end
  end

  // ---------------------------------------------------------------- responses
  finstr_t [1:0] f;
  assign p = pend[pend_head];
  always_comb begin
    for (int i = 0; i < 2; i++) begin
      f[i].pc          = {p.block, 1'(i), 2'b00};
      f[i].instr       = rsp_rdata[32*i+:32];
      f[i].err         = rsp_err;
      f[i].pred_taken  = p.taken && p.slot == 1'(i);
      f[i].pred_target = {p.target, 2'b00};
      f[i].ghr         = p.ghr;
      f[i].ctr         = p.ctr;
    end
    push_data = f;
    if (!p.mask[0]) push_data[0] = f[1];
    push_n = '0;
    if (rsp_valid && drop == '0) push_n = 2'(p.mask[0]) + 2'(p.mask[1]);
  end

  logic unused;
  assign unused = &{1'b0, redirect_pc[1:0], train};
endmodule
