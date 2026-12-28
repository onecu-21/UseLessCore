// Cuts fetched blocks into instructions of 2 or 4 bytes, one block per
// cycle, and expands the short ones. Blocks wait in a small queue; an empty queue
// is bypassed.
//
// Every instruction leaves in the slot of its last parcel (2 bytes), which is
// also how the branch predictor names it.
//
// The first half of an instruction that continues in the next block is kept
// aside. If fetch predicted a jump behind such a half, the prediction belongs
// to other code: the instruction is delivered as `refetch`, and decode starts
// again from its address without prediction.
module p_align
  import p_pkg::*;
(
    input  logic          clk,
    input  logic          rst_n,
    input  logic          flush,
    input  logic          rvc_en,    // otherwise all instructions have 4 bytes
    input  logic          in_valid,
    input  block_t        in,
    output logic [$clog2(BLKQ_DEPTH):0] count,

    input  logic          out_room,  // space for a whole block
    output logic [FETCH_W-1:0] push,      // any of the slots, the lowest is the oldest
    output finstr_t [FETCH_W-1:0] out
);
  localparam int unsigned PtrW = $clog2(BLKQ_DEPTH);

  block_t mem[BLKQ_DEPTH];
  block_t b;
  logic [PtrW:0] head, tail;
  logic valid, take;

  assign count = tail - head;
  assign valid = count != '0 || in_valid;
  assign b     = count != '0 ? mem[head[PtrW-1:0]] : in;

  // First half of an instruction, from the end of the block before
  logic half_valid;
  logic [15:0] half;
  logic [63:1] half_pc;

  logic [FETCH_W-1:0][15:0] parcel;
  assign parcel = b.data;

  logic [FETCH_W-1:0] short_, second, ends, emit;
  // Whether an instruction goes on after parcel k depends on whether one went
  // on before it. pre[k] holds both answers, first for a single parcel and
  // then, combined in a tree, for all parcels up to k.
  logic [FETCH_W-1:0][1:0] pre;
  logic [FETCH_W-1:0] in_path, more;  // more[k]: parcel k continues an instruction
  logic keep;                         // the last one is not complete
  always_comb begin
    for (int k = 0; k < FETCH_W; k++) begin
      short_[k]  = rvc_en && parcel[k][1:0] != 2'b11;
      in_path[k] = slot_t'(k) >= b.first && slot_t'(k) <= b.last;
      pre[k]     = in_path[k] ? {1'b0, !short_[k]} : 2'b10;
    end
    for (int l = 1; l < FETCH_W; l = l * 2)
      for (int k = 0; k < FETCH_W; k++)
        if ((k & l) != 0) pre[k] = {pre[k][pre[(k&~(l-1))-1][1]], pre[k][pre[(k&~(l-1))-1][0]]};
    more[0] = half_valid;
    for (int k = 1; k < FETCH_W; k++) more[k] = pre[k-1][half_valid];
    keep   = pre[FETCH_W-1][half_valid];
    second = in_path & more;
    ends   = in_path & (more | short_);
    for (int k = 0; k < FETCH_W; k++)
      emit[k] = b.err ? slot_t'(k) == b.first : ends[k] || (keep && b.taken && slot_t'(k) == b.last);
  end

  // A reserved encoding stays as it is, and the decoder refuses it.
  logic [FETCH_W-1:0][31:0] c_instr;
  logic [FETCH_W-1:0] c_bad;
  for (genvar k = 0; k < FETCH_W; k++) begin : g_slot
    logic [15:0] prev;
    assign prev = k == 0 ? half : parcel[(k+FETCH_W-1)%FETCH_W];
    rv_cexp u_cexp (.c(parcel[k]), .instr(c_instr[k]), .illegal(c_bad[k]));
    always_comb begin
      out[k]             = '0;
      out[k].pc          = {b.block, slot_t'(k), 1'b0};
      out[k].instr       = c_instr[k];
      out[k].rvc         = 1'b1;
      out[k].raw         = parcel[k];
      if (second[k]) begin
        out[k].pc    = k == 0 ? {half_pc, 1'b0} : {b.block, slot_t'(k - 1), 1'b0};
        out[k].instr = {parcel[k], prev};
        out[k].rvc   = 1'b0;
        out[k].raw   = prev;
      end
      out[k].refetch     = !b.err && !ends[k];
      out[k].err         = b.err;
      out[k].err_second  = b.err && second[k];
      out[k].page_fault  = b.page_fault;
      out[k].pred_taken  = b.taken && ends[k] && slot_t'(k) == b.last && !b.err;
      out[k].pred_target = {b.target, 1'b0};
      out[k].bp.ghr      = b.bp.ghr;
      out[k].bp.ras      = b.bp.ras;
      out[k].bp.useful   = b.bp.useful;
      out[k].bp.way      = b.bp.victim;
      for (int w = 0; w < BTB_WAYS; w++) begin
        if (b.bp.way[w].hit && b.bp.way[w].slot == slot_t'(k)) begin
          out[k].bp.known = 1'b1;
          out[k].bp.way   = way_t'(w);
          out[k].bp.dir   = b.bp.way[w].dir;
        end
        if (b.bp.way[w].hit && b.bp.way[w].kind == BR_COND && int'(b.bp.way[w].slot) < k)
          out[k].bp.earlier = out[k].bp.earlier + 1'b1;
      end
    end
  end

  assign take = valid && out_room && !flush;
  assign push = take ? emit : '0;

  always_ff @(posedge clk) begin
    if (in_valid) mem[tail[PtrW-1:0]] <= in;
    if (take) begin
      half    <= parcel[FETCH_W-1];
      half_pc <= {b.block, slot_t'('1)};
    end
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      head       <= '0;
      tail       <= '0;
      half_valid <= 1'b0;
    end else if (flush) begin
      head       <= '0;
      tail       <= '0;
      half_valid <= 1'b0;
    end else begin
      if (in_valid) tail <= tail + 1'b1;
      if (take) begin
        head       <= head + 1'b1;
        half_valid <= keep && !b.taken && !b.err;
      end
    end
  end

  logic unused;
  assign unused = &{1'b0, c_bad};

  assert property (@(posedge clk) disable iff (!rst_n)
                   count <= (PtrW + 1)'(BLKQ_DEPTH));
  // Without a predicted jump a block always ends with its last parcel.
  assert property (@(posedge clk) disable iff (!rst_n) in_valid && !in.taken |-> in.last == '1);
  // A half continues at the start of a block.
  assert property (@(posedge clk) disable iff (!rst_n) valid && half_valid |-> b.first == '0);
endmodule
