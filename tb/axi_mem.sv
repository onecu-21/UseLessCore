// Simulation memory with an AXI4 port, 64 bits wide. It checks the rules that
// matter to a master: stable requests, bursts that stay in a line, the last word. It
// refuses requests and holds back answers at random with STALL. Reads and writes
// pass each other, as AXI allows; a read of a line that is being written, or the
// other way round, is an error.
module axi_mem #(
    parameter logic [63:0] BASE       = 64'h8000_0000,
    parameter int unsigned SIZE_WORDS = 1 << 18,
    parameter int unsigned LATENCY    = 1,  // from the request to the first word
    parameter int unsigned STALL      = 0,
    parameter int unsigned ADDR_W     = 40
) (
    input  logic clk,
    input  logic rst_n,
    input  logic aw_valid,
    output logic aw_ready,
    input  logic [ADDR_W-1:0] aw_addr,
    input  logic [7:0] aw_len,
    input  logic [2:0] aw_size,
    input  logic [1:0] aw_burst,
    input  logic w_valid,
    output logic w_ready,
    input  logic [63:0] w_data,
    input  logic [7:0] w_strb,
    input  logic w_last,
    output logic b_valid,
    input  logic b_ready,
    output logic [1:0] b_resp,
    input  logic ar_valid,
    output logic ar_ready,
    input  logic [ADDR_W-1:0] ar_addr,
    input  logic [7:0] ar_len,
    input  logic [2:0] ar_size,
    input  logic [1:0] ar_burst,
    output logic r_valid,
    input  logic r_ready,
    output logic [63:0] r_data,
    output logic [1:0] r_resp,
    output logic r_last
);
  localparam int unsigned IdxW = $clog2(SIZE_WORDS);
  logic [63:0] mem[SIZE_WORDS]  /* verilator public_flat_rw */;

  typedef struct packed {
    logic [ADDR_W-1:0] addr;
    logic [63:0] when_;
  } req_t;
  req_t rq[16], wq[16];
  logic [4:0] r_head, r_tail, w_head, w_tail, b_head;  // b: written, waits for its answer
  logic [63:0] b_when[16];
  logic [2:0] r_at, w_at;
  logic [63:0] now;
  logic [31:0] lfsr;
  logic hold_r, hold_b;

  function automatic logic [ADDR_W-1:0] place(input logic [ADDR_W-1:3] first, input logic [2:0] n);
    logic [2:0] w;
    w = first[5:3] + n;
    return {first[ADDR_W-1:6], w, 3'b000};
  endfunction
  function automatic logic good(input logic [ADDR_W-1:0] a);
    return 64'(a) - BASE < 64'(SIZE_WORDS) * 8;
  endfunction
  function automatic logic [IdxW-1:0] index(input logic [ADDR_W-1:0] a);
    return IdxW'((64'(a) - BASE) >> 3);
  endfunction

  logic [ADDR_W-1:0] r_a, w_a;
  logic [IdxW-1:0] w_i;
  assign w_i      = index(w_a);
  assign r_a      = place(rq[r_head[3:0]].addr[ADDR_W-1:3], r_at);
  assign w_a      = place(wq[w_head[3:0]].addr[ADDR_W-1:3], w_at);
  assign ar_ready = r_tail - r_head < 5'd16 && !(STALL != 0 && lfsr[1:0] == '0);
  assign aw_ready = w_tail - b_head < 5'd16 && !(STALL != 0 && lfsr[3:2] == '0);
  // Data may come before their address; this memory takes them only after it.
  assign w_ready  = w_head != w_tail && !(STALL != 0 && lfsr[6:5] == '0);
  // An offered answer has to stay.
  assign r_valid  = r_head != r_tail && now >= rq[r_head[3:0]].when_ && !hold_r;
  assign r_data   = good(r_a) ? mem[index(r_a)] : '0;
  assign r_resp   = good(r_a) ? 2'b00 : 2'b11;
  assign r_last   = r_at == 3'd7;
  assign b_valid  = b_head != w_head && now >= b_when[b_head[3:0]] && !hold_b;
  assign b_resp   = good(wq[b_head[3:0]].addr) ? 2'b00 : 2'b11;

  always_ff @(posedge clk) begin
    if (ar_valid && ar_ready) rq[r_tail[3:0]] <= '{ar_addr, now + 64'(LATENCY)};
    if (aw_valid && aw_ready) wq[w_tail[3:0]] <= '{aw_addr, now};
    if (w_valid && w_ready && good(w_a))
      for (int b = 0; b < 8; b++) if (w_strb[b]) mem[w_i][8*b+:8] <= w_data[8*b+:8];
    if (w_valid && w_ready) b_when[w_head[3:0]] <= now + 64'(LATENCY);
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      r_head <= '0;
      r_tail <= '0;
      w_head <= '0;
      w_tail <= '0;
      b_head <= '0;
      r_at   <= '0;
      w_at   <= '0;
      now    <= '0;
      lfsr   <= 32'h1;
      hold_r <= 1'b0;
      hold_b <= 1'b0;
    end else begin
      now    <= now + 1;
      lfsr   <= {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
      hold_r <= STALL != 0 && lfsr[9:8] == '0 && !(r_valid && !r_ready);
      hold_b <= STALL != 0 && lfsr[12:11] != '0 && !(b_valid && !b_ready);
      if (ar_valid && ar_ready) r_tail <= r_tail + 1'b1;
      if (aw_valid && aw_ready) w_tail <= w_tail + 1'b1;
      if (r_valid && r_ready) begin
        r_at <= r_at + 1'b1;
        if (r_last) r_head <= r_head + 1'b1;
      end
      if (w_valid && w_ready) begin
        w_at <= w_at + 1'b1;
        if (w_at == 3'd7) w_head <= w_head + 1'b1;
      end
      if (b_valid && b_ready) b_head <= b_head + 1'b1;
    end
  end

  // The same line in both directions at the same time
  logic clash;
  always_comb begin
    clash = 1'b0;
    for (int i = 0; i < 16; i++) begin
      if (ar_valid && ar_ready && 5'({1'b0, 4'(i) - b_head[3:0]}) < w_tail - b_head && wq[i].addr[ADDR_W-1:6] == ar_addr[ADDR_W-1:6]) clash = 1'b1;
      if (aw_valid && aw_ready && 5'({1'b0, 4'(i) - r_head[3:0]}) < r_tail - r_head && rq[i].addr[ADDR_W-1:6] == aw_addr[ADDR_W-1:6]) clash = 1'b1;
    end
    if (ar_valid && ar_ready && aw_valid && aw_ready && ar_addr[ADDR_W-1:6] == aw_addr[ADDR_W-1:6]) clash = 1'b1;
  end
  assert property (@(posedge clk) disable iff (!rst_n) !clash);
  assert property (@(posedge clk) disable iff (!rst_n) ar_valid |-> ar_len == 8'd7 && ar_size == 3'd3 && ar_burst == 2'b10 && ar_addr[2:0] == '0);
  assert property (@(posedge clk) disable iff (!rst_n) aw_valid |-> aw_len == 8'd7 && aw_size == 3'd3 && aw_burst == 2'b01 && aw_addr[5:0] == '0);
  assert property (@(posedge clk) disable iff (!rst_n) w_valid && w_ready |-> w_last == (w_at == 3'd7));
  assert property (@(posedge clk) disable iff (!rst_n) w_valid && !w_ready |=> w_valid && $stable({w_data, w_strb, w_last}));
  assert property (@(posedge clk) disable iff (!rst_n) ar_valid && !ar_ready |=> ar_valid && $stable(ar_addr));
  assert property (@(posedge clk) disable iff (!rst_n) aw_valid && !aw_ready |=> aw_valid && $stable(aw_addr));
endmodule
