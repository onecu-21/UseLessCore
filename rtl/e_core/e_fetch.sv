// E-core instruction fetch: requests sequential 8-byte blocks into a small
// queue and cuts them into instructions of 2 or 4 bytes. A block that arrives
// is used in the same cycle if the queue has nothing older.
//
// A redirect empties the queue and restarts at the new address. Responses to
// requests made before the redirect are still in flight, so they are counted
// and dropped when they arrive.
//
// The core translates and checks `req_addr` in the same cycle. If fetching from
// there is not allowed, blocks marked as bad fill the queue until the next
// redirect. Such an address never reaches the memory.
module e_fetch #(
    parameter logic [63:0] RESET_PC = 64'h8000_0000,
    parameter int unsigned DEPTH    = 4  // blocks, power of two
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        redirect,
    input  logic [63:0] redirect_pc,
    input  logic        rvc_en,         // otherwise all instructions have 4 bytes

    output logic        req_valid,
    input  logic        req_ready,      // the memory takes the request
    output logic [63:0] req_addr,       // virtual
    input  logic        req_bad,        // must not be fetched; ready is not needed
    input  logic        req_page_fault,
    input  logic        rsp_valid,
    input  logic [63:0] rsp_rdata,

    output logic        out_valid,
    input  logic        out_ready,
    output logic [63:0] out_pc,
    output logic [31:0] out_instr,      // upper half undefined for 2 bytes
    output logic        out_rvc,
    output logic        out_err,
    output logic        out_err_second, // only the second half is bad
    output logic        out_page_fault
);
  localparam int unsigned PtrW = $clog2(DEPTH);

  typedef struct packed {
    logic             err;
    logic             page_fault;
    logic [3:0][15:0] parcel;
  } block_t;

  block_t queue[DEPTH];
  block_t b0, b1;  // the first two blocks
  logic [PtrW:0] head, tail, used, avail;  // waiting / with the arriving one
  logic [63:3] req_block;
  logic [63:1] pc;
  logic [PtrW+1:0] inflight, drop, live;
  logic req_fire, arrive, push, push_bad, pop, pop_block;

  assign used      = tail - head;
  assign live      = inflight - drop;
  // Reserve a place in the queue for every request that will not be dropped.
  assign req_valid = !redirect && (PtrW + 2)'(used) + live < (PtrW + 2)'(DEPTH)
                  && inflight < (PtrW + 2)'(2 * DEPTH - 1);
  assign req_addr  = {req_block, 3'b000};
  assign req_fire  = req_valid && req_ready && !req_bad;
  assign arrive    = rsp_valid && drop == '0;
  assign push      = arrive && !redirect;
  assign push_bad  = req_valid && req_bad && live == '0;

  // ------------------------------------------------------------- instructions
  logic [1:0] pos, second;
  assign avail  = used + (PtrW + 1)'(arrive);
  assign b0     = used != '0 ? queue[head[PtrW-1:0]] : {2'b00, rsp_rdata};
  assign b1     = used > (PtrW + 1)'(1) ? queue[head[PtrW-1:0] + 1'b1] : {2'b00, rsp_rdata};
  assign pos    = pc[2:1];
  assign second = pos + 2'd1;

  always_comb begin
    out_rvc        = rvc_en && b0.parcel[pos][1:0] != 2'b11;
    out_instr      = {pos == 2'd3 ? b1.parcel[0] : b0.parcel[second], b0.parcel[pos]};
    out_err        = b0.err;
    out_err_second = 1'b0;
    out_page_fault = b0.page_fault;
    out_valid      = avail != '0;
    if (!b0.err && !out_rvc && pos == 2'd3) begin
      out_valid      = avail > (PtrW + 1)'(1);
      out_err        = b1.err;
      out_err_second = b1.err;
      out_page_fault = b1.page_fault;
    end
  end
  assign out_pc    = {pc, 1'b0};
  assign pop       = out_valid && out_ready;
  assign pop_block = pop && (pos == 2'd3 || (pos == 2'd2 && !out_rvc));

  always_ff @(posedge clk) begin
    if (push) queue[tail[PtrW-1:0]] <= {2'b00, rsp_rdata};
    if (push_bad) queue[tail[PtrW-1:0]] <= {1'b1, req_page_fault, 64'b0};
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      head      <= '0;
      tail      <= '0;
      req_block <= RESET_PC[63:3];
      pc        <= RESET_PC[63:1];
      inflight  <= '0;
      drop      <= '0;
    end else begin
      inflight <= inflight + (PtrW + 2)'(req_fire) - (PtrW + 2)'(rsp_valid);
      if (redirect) begin
        head      <= '0;
        tail      <= '0;
        req_block <= redirect_pc[63:3];
        pc        <= redirect_pc[63:1];
        drop      <= inflight - (PtrW + 2)'(rsp_valid);
      end else begin
        if (req_fire) req_block <= req_block + 1'b1;
        if (push || push_bad) tail <= tail + 1'b1;
        if (pop) pc <= pc + (out_rvc ? 63'd1 : 63'd2);
        if (pop_block) head <= head + 1'b1;
        if (rsp_valid && drop != '0) drop <= drop - 1'b1;
      end
    end
  end

  logic unused;
  assign unused = &{1'b0, redirect_pc[0]};

  assert property (@(posedge clk) disable iff (!rst_n) used <= (PtrW + 1)'(DEPTH));
  assert property (@(posedge clk) disable iff (!rst_n) !(push && push_bad));
endmodule
