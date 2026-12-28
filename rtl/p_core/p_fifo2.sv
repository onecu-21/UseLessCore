// FIFO that accepts and delivers up to two items per cycle. The user pushes only
// with `room`, and checks `valid` before popping.
//
// Everything it delivers comes straight from registers: the two oldest items are
// kept in `data`, and `mem` is read one cycle ahead.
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
    output logic                    room      // for two
);
  localparam int unsigned PtrW = $clog2(DEPTH);
  logic [W-1:0] mem[DEPTH];
  logic [PtrW-1:0] head, tail, tail1;
  logic [PtrW:0] count;
  logic [2:0][2:0][PtrW:0] count_n;  // by push_n and pop_n

  // The items at head + 0 to 3, as they are after this cycle's push
  logic [3:0][W-1:0] next;
  logic [PtrW-1:0] at;
  assign tail1 = tail + 1'b1;
  always_comb begin
    at = '0;
    for (int i = 0; i < 4; i++) begin
      at      = head + PtrW'(i);
      next[i] = i < 2 && (PtrW + 1)'(i) < count ? data[i%2] : mem[at];
      if ((PtrW + 1)'(i) == count) next[i] = push_data[0];
      if ((PtrW + 1)'(i) == count + 1'b1) next[i] = push_data[1];
    end
    for (int i = 0; i < 3; i++)
      for (int o = 0; o < 3; o++) count_n[i][o] = count + (PtrW + 1)'(i) - (PtrW + 1)'(o);
  end

  always_ff @(posedge clk) begin
    if (push_n != 2'd0) mem[tail] <= push_data[0];
    if (push_n == 2'd2) mem[tail1] <= push_data[1];
    data[0] <= pop_n[1] ? next[2] : pop_n[0] ? next[1] : next[0];
    data[1] <= pop_n[1] ? next[3] : pop_n[0] ? next[2] : next[1];
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      head  <= '0;
      tail  <= '0;
      count <= '0;
      valid <= '0;
      room  <= 1'b1;
    end else if (flush) begin
      head  <= '0;
      tail  <= '0;
      count <= '0;
      valid <= '0;
      room  <= 1'b1;
    end else begin
      head     <= head + PtrW'(pop_n);
      tail     <= tail + PtrW'(push_n);
      count    <= count_n[push_n][pop_n];
      valid[0] <= count_n[push_n][pop_n] != '0;
      valid[1] <= count_n[push_n][pop_n] > (PtrW + 1)'(1);
      room     <= count_n[push_n][pop_n] <= (PtrW + 1)'(DEPTH - 2);
    end
  end

  assert property (@(posedge clk) disable iff (!rst_n) count <= (PtrW + 1)'(DEPTH));
  assert property (@(posedge clk) disable iff (!rst_n)
                   (PtrW + 1)'(pop_n) <= count && push_n != 2'd3);
endmodule
