// E-core instruction fetch: requests sequential instructions into a small FIFO.
//
// A redirect empties the FIFO and restarts at the new address. Responses to
// requests made before the redirect are still in flight, so they are counted
// and dropped when they arrive.
module e_fetch #(
    parameter logic [63:0] RESET_PC = 64'h8000_0000,
    parameter int unsigned DEPTH    = 4  // power of two
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        redirect,
    input  logic [63:0] redirect_pc,

    output logic        req_valid,
    input  logic        req_ready,
    output logic [63:0] req_addr,
    input  logic        rsp_valid,
    input  logic [63:0] rsp_rdata,
    input  logic        rsp_err,

    output logic        out_valid,
    input  logic        out_ready,
    output logic [63:0] out_pc,
    output logic [31:0] out_instr,
    output logic        out_err
);
  localparam int unsigned PtrW = $clog2(DEPTH);

  logic [96:0] fifo[DEPTH];  // {err, instr, pc}
  logic [PtrW:0] head, tail, used;
  logic [63:2] req_pc, rsp_pc;  // next address to request / next one to arrive
  logic [PtrW+1:0] inflight, drop;
  logic req_fire, push, pop;

  assign used      = tail - head;
  // Reserve a FIFO slot for every request that will not be dropped.
  assign req_valid = !redirect && ((PtrW + 2)'(used) + (inflight - drop)) < (PtrW + 2)'(DEPTH)
                  && inflight < (PtrW + 2)'(2 * DEPTH - 1);
  assign req_addr  = {req_pc[63:3], 3'b000};
  assign req_fire  = req_valid && req_ready;
  assign push      = rsp_valid && drop == '0 && !redirect;
  assign pop       = out_valid && out_ready;

  assign out_valid = used != '0;
  assign {out_err, out_instr, out_pc} = fifo[head[PtrW-1:0]];

  always_ff @(posedge clk) begin
    if (push)
      fifo[tail[PtrW-1:0]] <= {rsp_err, rsp_pc[2] ? rsp_rdata[63:32] : rsp_rdata[31:0], rsp_pc, 2'b00};
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      head     <= '0;
      tail     <= '0;
      req_pc   <= RESET_PC[63:2];
      rsp_pc   <= RESET_PC[63:2];
      inflight <= '0;
      drop     <= '0;
    end else begin
      inflight <= inflight + (PtrW + 2)'(req_fire) - (PtrW + 2)'(rsp_valid);
      if (redirect) begin
        head   <= '0;
        tail   <= '0;
        req_pc <= redirect_pc[63:2];
        rsp_pc <= redirect_pc[63:2];
        drop   <= inflight - (PtrW + 2)'(rsp_valid);
      end else begin
        if (req_fire) req_pc <= req_pc + 1'b1;
        if (push) begin
          tail   <= tail + 1'b1;
          rsp_pc <= rsp_pc + 1'b1;
        end
        if (pop) head <= head + 1'b1;
        if (rsp_valid && drop != '0) drop <= drop - 1'b1;
      end
    end
  end

  logic unused;
  assign unused = &{1'b0, redirect_pc[1:0]};
endmodule
