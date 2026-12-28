// FIFO that accepts any of IN slots per cycle and delivers up to OUT items. The
// user pushes only with `room`, and checks `valid` before popping.
//
// Everything it delivers comes straight from registers: the oldest items are
// kept in `data`, and `mem` is read one cycle ahead.
module p_fifo #(
    parameter int unsigned W     = 32,
    parameter int unsigned DEPTH = 16,  // power of two, at least 2 * OUT
    parameter int unsigned IN    = 4,
    parameter int unsigned OUT   = 2
) (
    input  logic                     clk,
    input  logic                     rst_n,
    input  logic                     flush,
    input  logic [IN-1:0]            push,       // slot 0 is the oldest
    input  logic [IN-1:0][W-1:0]     push_data,
    input  logic [$clog2(OUT+1)-1:0] pop_n,
    output logic [OUT-1:0]           valid,
    output logic [OUT-1:0][W-1:0]    data,
    output logic                     room        // for IN items
);
  localparam int unsigned PtrW = $clog2(DEPTH);
  localparam int unsigned InW = $clog2(IN);
  typedef logic [PtrW-1:0] ptr_t;
  typedef logic [PtrW:0] cnt_t;
  logic [W-1:0] mem[DEPTH];
  ptr_t head, tail, at;
  cnt_t count, count_n;

  // The new items without gaps. rank[k] is the number of items up to slot k,
  // counted in a tree.
  logic [InW:0] n;
  logic [IN-1:0][InW:0] rank;
  logic [IN-1:0][W-1:0] item;
  logic [IN-1:0][PtrW-1:0] to;
  always_comb begin
    for (int k = 0; k < IN; k++) rank[k] = (InW + 1)'(push[k]);
    for (int l = 1; l < IN; l = l * 2)
      for (int k = 0; k < IN; k++) if ((k & l) != 0) rank[k] = rank[k] + rank[(k&~(l-1))-1];
    n    = rank[IN-1];
    item = '0;
    for (int j = 0; j < IN; j++) begin
      to[j] = tail + ptr_t'(j);
      for (int k = j; k < IN; k++)
        if (push[k] && rank[k] == (InW + 1)'(j + 1)) item[j] = item[j] | push_data[k];
    end
  end

  // The items at head and behind, as they are after this cycle's push
  logic [2*OUT-1:0][W-1:0] next;
  always_comb begin
    at = '0;
    for (int i = 0; i < 2 * OUT; i++) begin
      at      = head + ptr_t'(i);
      next[i] = mem[at];
      for (int k = 0; k <= i && k < IN; k++) if (cnt_t'(i) == count + cnt_t'(k)) next[i] = item[k];
    end
  end
  assign count_n = count + cnt_t'(n) - cnt_t'(pop_n);

  always_ff @(posedge clk) begin
    for (int k = 0; k < IN; k++) if ((InW + 1)'(k) < n) mem[to[k]] <= item[k];
    for (int o = 0; o < OUT; o++)
      for (int p = 0; p <= OUT; p++) if (pop_n == ($clog2(OUT + 1))'(p) && o + p < 2 * OUT) data[o] <= next[(o+p)%(2*OUT)];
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
      head  <= head + ptr_t'(pop_n);
      tail  <= tail + ptr_t'(n);
      count <= count_n;
      for (int o = 0; o < OUT; o++) valid[o] <= count_n > cnt_t'(o);
      room  <= count_n <= cnt_t'(DEPTH - IN);
    end
  end

  assert property (@(posedge clk) disable iff (!rst_n) count <= cnt_t'(DEPTH));
  assert property (@(posedge clk) disable iff (!rst_n) push != '0 |-> room);
  assert property (@(posedge clk) disable iff (!rst_n) cnt_t'(pop_n) <= count);
endmodule
