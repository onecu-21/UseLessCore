// FIFO that accepts and delivers up to two items per cycle. The user checks
// `count` before pushing and `valid` before popping.
module p_fifo2 #(
    parameter int unsigned W     = 32,
    parameter int unsigned DEPTH = 8  // power of two
) (
    input  logic                    clk,
    input  logic                    rst_n,
    input  logic                    flush,
    input  logic [1:0]              push_n,
    input  logic [1:0][W-1:0]       push_data,
    input  logic [1:0]              pop_n,
    output logic [1:0]              valid,
    output logic [1:0][W-1:0]       data,
    output logic [$clog2(DEPTH):0]  count
);
  localparam int unsigned PtrW = $clog2(DEPTH);
  logic [W-1:0] mem[DEPTH];
  logic [PtrW:0] head, tail;
  logic [PtrW-1:0] head1, tail1;

  assign count   = tail - head;
  assign head1   = head[PtrW-1:0] + 1'b1;
  assign tail1   = tail[PtrW-1:0] + 1'b1;
  assign valid   = {count > (PtrW + 1)'(1), count != '0};
  assign data[0] = mem[head[PtrW-1:0]];
  assign data[1] = mem[head1];

  always_ff @(posedge clk) begin
    if (push_n != 2'd0) mem[tail[PtrW-1:0]] <= push_data[0];
    if (push_n == 2'd2) mem[tail1] <= push_data[1];
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      head <= '0;
      tail <= '0;
    end else if (flush) begin
      head <= '0;
      tail <= '0;
    end else begin
      head <= head + (PtrW + 1)'(pop_n);
      tail <= tail + (PtrW + 1)'(push_n);
    end
  end

  assert property (@(posedge clk) disable iff (!rst_n) count <= (PtrW + 1)'(DEPTH));
endmodule
