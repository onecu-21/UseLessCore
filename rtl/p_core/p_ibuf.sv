// Instruction buffer between the aligner and decode: a FIFO that accepts any of
// four slots per cycle and delivers up to two items. The user pushes only with
// `room`, and checks `valid` before popping.
//
// As in p_fifo2 everything it delivers comes straight from registers.
module p_ibuf #(
    parameter int unsigned W     = 32,
    parameter int unsigned DEPTH = 16  // power of two
) (
    input  logic              clk,
    input  logic              rst_n,
    input  logic              flush,
    input  logic [3:0]        push,       // slot 0 is the oldest
    input  logic [3:0][W-1:0] push_data,
    input  logic [1:0]        pop_n,
    output logic [1:0]        valid,
    output logic [1:0][W-1:0] data,
    output logic              room        // for four
);
  localparam int unsigned PtrW = $clog2(DEPTH);
  logic [W-1:0] mem[DEPTH];
  logic [PtrW-1:0] head, tail, at;
  logic [3:0][PtrW-1:0] to;
  logic [PtrW:0] count;

  // The new items without gaps
  logic [2:0] n;
  logic [3:0][W-1:0] item;
  always_comb begin
    n    = '0;
    item = push_data;
    for (int k = 0; k < 4; k++) to[k] = tail + PtrW'(k);
    for (int k = 0; k < 4; k++) begin
      if (push[k]) begin
        item[n[1:0]] = push_data[k];
        n            = n + 3'd1;
      end
    end
  end

  // The items at head + 0 to 3, as they are after this cycle's push
  logic [3:0][W-1:0] next;
  logic [4:0][2:0][PtrW:0] count_n;  // by n and pop_n
  always_comb begin
    at = '0;
    for (int i = 0; i < 4; i++) begin
      at      = head + PtrW'(i);
      next[i] = i < 2 && (PtrW + 1)'(i) < count ? data[i%2] : mem[at];
      for (int k = 0; k <= i; k++) if ((PtrW + 1)'(i) == count + (PtrW + 1)'(k)) next[i] = item[k];
    end
    for (int i = 0; i < 5; i++)
      for (int o = 0; o < 3; o++) count_n[i][o] = count + (PtrW + 1)'(i) - (PtrW + 1)'(o);
  end

  always_ff @(posedge clk) begin
    for (int k = 0; k < 4; k++) begin
      if (3'(k) < n) mem[to[k]] <= item[k];
    end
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
      tail     <= tail + PtrW'(n);
      count    <= count_n[n][pop_n];
      valid[0] <= count_n[n][pop_n] != '0;
      valid[1] <= count_n[n][pop_n] > (PtrW + 1)'(1);
      room     <= count_n[n][pop_n] <= (PtrW + 1)'(DEPTH - 4);
    end
  end

  assert property (@(posedge clk) disable iff (!rst_n) count <= (PtrW + 1)'(DEPTH));
  assert property (@(posedge clk) disable iff (!rst_n) push != '0 |-> room);
  assert property (@(posedge clk) disable iff (!rst_n) (PtrW + 1)'(pop_n) <= count);
endmodule
