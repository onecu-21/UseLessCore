// Instruction buffer between fetch and decode.
//
// What all instructions of a block have in common is kept once for each block,
// in `info`. The buffer itself holds the rest, with the number of the block.
module p_ibuf
  import p_pkg::*;
(
    input  logic                    clk,
    input  logic                    rst_n,
    input  logic                    flush,
    input  logic [FETCH_W-1:0]      push,       // slot 0 is the oldest
    input  fitem_t [FETCH_W-1:0]    push_item,  // all from one block
    input  finfo_t                  push_info,
    input  logic [$clog2(DW+1)-1:0] pop_n,
    output logic [DW-1:0]           valid,
    output finstr_t [DW-1:0]        data,
    output logic                    room        // for a block
);
  typedef logic [$clog2(IBUF_BLKS)-1:0] blk_t;

  fitem_t [FETCH_W-1:0] in;
  fitem_t [DW-1:0] item;
  /* verilator lint_off UNUSEDSIGNAL */
  fitem_t [2*DW-1:0] ahead;  // only the number of the block
  /* verilator lint_on UNUSEDSIGNAL */
  logic [2*DW-1:0] ahead_valid;
  logic fifo_room;
  blk_t tail, used;

  always_comb begin
    in = push_item;
    for (int k = 0; k < FETCH_W; k++) in[k].blk = tail;
  end
  p_fifo #(
      .W($bits(fitem_t)), .DEPTH(IBUF_DEPTH), .IN(FETCH_W), .OUT(DW)
  ) u_items (
      .clk, .rst_n, .flush, .push, .push_data(in), .pop_n, .valid, .data(item), .room(fifo_room),
      .ahead_valid, .ahead
  );

  // The blocks from that of the oldest instruction up to `tail` are in use.
  finfo_t info[IBUF_BLKS];
  assign used = valid[0] ? tail - item[0].blk : '0;
  assign room = fifo_room && used != '1;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) tail <= '0;
    else if (push != '0) tail <= tail + 1'b1;
  end
  always_ff @(posedge clk) if (push != '0) info[tail] <= push_info;

  // Like `item`, straight from registers
  finfo_t [2*DW-1:0] next;
  finfo_t [DW-1:0] cur;
  always_comb begin
    for (int i = 0; i < 2 * DW; i++) next[i] = ahead_valid[i] ? info[ahead[i].blk] : push_info;
  end
  always_ff @(posedge clk) begin
    for (int o = 0; o < DW; o++)
      for (int p = 0; p <= DW; p++) if (pop_n == ($clog2(DW + 1))'(p) && o + p < 2 * DW) cur[o] <= next[(o+p)%(2*DW)];
  end

  always_comb begin
    for (int o = 0; o < DW; o++) begin
      data[o].pc          = {item[o].carry ? cur[o].before_ : cur[o].block, item[o].at, 1'b0};
      data[o].instr       = item[o].instr;
      data[o].rvc         = item[o].rvc;
      data[o].raw         = item[o].raw;
      data[o].refetch     = item[o].refetch;
      data[o].err         = item[o].err;
      data[o].err_second  = item[o].err_second;
      data[o].page_fault  = item[o].page_fault;
      data[o].pred_taken  = item[o].pred_taken;
      data[o].pred_target = {cur[o].target, 1'b0};
      data[o].bp          = {cur[o].ghr, cur[o].ras, cur[o].useful, item[o].known, item[o].way,
                             item[o].earlier, item[o].dir};
    end
  end

  assert property (@(posedge clk) disable iff (!rst_n) push != '0 |-> room);
endmodule
