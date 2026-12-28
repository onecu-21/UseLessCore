// Cuts fetched 8-byte blocks into instructions of 2 or 4 bytes, up to two per
// cycle, and expands the short ones. Blocks wait in a small queue; an empty queue
// is bypassed.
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

    input  logic          out_room,  // space for two
    output logic [1:0]    push_n,
    output finstr_t [1:0] out
);
  finstr_t [1:0] cut;  // before expansion
  localparam int unsigned PtrW = $clog2(BLKQ_DEPTH);

  block_t mem[BLKQ_DEPTH];
  block_t b;
  logic [PtrW:0] head, tail;
  logic valid, take, last;

  assign count = tail - head;
  assign valid = count != '0 || in_valid;
  assign b     = count != '0 ? mem[head[PtrW-1:0]] : in;

  // First half of an instruction, from the end of the block before
  logic half_valid, half_valid_n;
  logic [15:0] half;
  logic [63:1] half_pc;
  logic resume;           // part of block b is already done
  logic [1:0] pos, pos_n, start;

  assign start = resume ? pos : b.first;

  logic [3:0][15:0] parcel;
  assign parcel = b.data;

  logic [1:0] emit;
  logic keep;             // the block ends with a first half
  logic [2:0] at, stop;
  logic [1:0] tail_p;     // last parcel of the instruction
  always_comb begin
    emit = '0;
    keep = 1'b0;
    at   = {1'b0, start};
    stop = {1'b0, b.last} + 3'd1;
    for (int i = 0; i < 2; i++) begin
      cut[i]             = '0;
      cut[i].pc          = {b.block, at[1:0], 1'b0};
      cut[i].instr       = {16'b0, parcel[at[1:0]]};
      cut[i].rvc         = 1'b1;
      cut[i].page_fault  = b.page_fault;
      cut[i].pred_target = {b.target, 1'b0};
      cut[i].bp.ghr      = b.bp.ghr;
      cut[i].bp.ras      = b.bp.ras;
      cut[i].bp.useful   = b.bp.useful;
      cut[i].bp.way      = b.bp.victim;
      if (at != stop && !keep && !(i == 1 && b.err)) begin
        if (i == 0 && half_valid) begin
          cut[i].pc         = {half_pc, 1'b0};
          cut[i].instr      = {parcel[at[1:0]], half};
          cut[i].rvc        = 1'b0;
          cut[i].err        = b.err;
          cut[i].err_second = b.err;
          emit[i]           = 1'b1;
          at                = at + 3'd1;
        end else if (b.err) begin
          cut[i].err = 1'b1;
          emit[i]    = 1'b1;
        end else if (rvc_en && parcel[at[1:0]][1:0] != 2'b11) begin
          emit[i] = 1'b1;
          at      = at + 3'd1;
        end else if (at + 3'd1 != stop) begin
          cut[i].instr = {parcel[at[1:0] + 2'd1], parcel[at[1:0]]};
          cut[i].rvc   = 1'b0;
          emit[i]      = 1'b1;
          at           = at + 3'd2;
        end else begin
          keep           = 1'b1;
          cut[i].refetch = 1'b1;
          emit[i]        = b.taken;
        end
      end
      cut[i].pred_taken = emit[i] && b.taken && at == stop && !cut[i].err;
      tail_p = at[1:0] - 2'd1;
      for (int w = 0; w < 2; w++) begin
        if (b.bp.way[w].hit && b.bp.way[w].slot == tail_p) begin
          cut[i].bp.known = 1'b1;
          cut[i].bp.way   = w == 1;
          cut[i].bp.dir   = b.bp.way[w].dir;
        end
        if (b.bp.way[w].hit && b.bp.way[w].kind == BR_COND && b.bp.way[w].slot < tail_p)
          cut[i].bp.earlier = cut[i].bp.earlier + 2'd1;
      end
    end
    last  = at == stop || keep || b.err;
    pos_n = at[1:0];
  end

  logic [1:0][31:0] c_instr;
  logic [1:0] c_bad;
  for (genvar i = 0; i < 2; i++) begin : g_exp
    rv_cexp u_cexp (.c(cut[i].instr[15:0]), .instr(c_instr[i]), .illegal(c_bad[i]));
    always_comb begin
      out[i]     = cut[i];
      out[i].raw = cut[i].instr[15:0];
      out[i].bad = cut[i].rvc && c_bad[i];
      if (cut[i].rvc) out[i].instr = c_instr[i];
    end
  end

  assign take         = valid && out_room && !flush;
  assign push_n       = take ? 2'(emit[0]) + 2'(emit[1]) : 2'd0;
  assign half_valid_n = keep && !b.taken;

  always_ff @(posedge clk) begin
    if (in_valid) mem[tail[PtrW-1:0]] <= in;
    if (take) begin
      pos     <= pos_n;
      half    <= parcel[3];
      half_pc <= {b.block, 2'd3};
    end
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      head       <= '0;
      tail       <= '0;
      half_valid <= 1'b0;
      resume     <= 1'b0;
    end else if (flush) begin
      head       <= '0;
      tail       <= '0;
      half_valid <= 1'b0;
      resume     <= 1'b0;
    end else begin
      if (in_valid) tail <= tail + 1'b1;
      if (take) begin
        resume <= !last;
        if (last) head <= head + 1'b1;
        half_valid <= half_valid_n;
      end
    end
  end

  assert property (@(posedge clk) disable iff (!rst_n)
                   count <= (PtrW + 1)'(BLKQ_DEPTH));
  // Without a predicted jump a block always ends with its last parcel.
  assert property (@(posedge clk) disable iff (!rst_n) in_valid && !in.taken |-> in.last == 2'd3);
endmodule
