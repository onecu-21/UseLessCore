// Simulation memory with an AXI4 port, 64 bits wide. It checks the rules that
// matter to a master: stable requests, bursts that stay in a line, the last word. It
// refuses requests and holds back answers at random with STALL. Reads and writes
// pass each other, as AXI allows; a read of a line that is being written, or the
// other way round, is an error. All channels have the same words; each address should
// always come on the same one.
module axi_mem #(
    parameter logic [63:0] BASE       = 64'h8000_0000,
    parameter int unsigned SIZE_WORDS = 1 << 18,
    parameter int unsigned LATENCY    = 1,  // from the request to the first word
    parameter int unsigned STALL      = 0,
    parameter int unsigned ADDR_W     = 40,
    parameter int unsigned CHANNELS   = 1
) (
    input  logic clk,
    input  logic rst_n,
    input  logic [CHANNELS-1:0] aw_valid,
    output logic [CHANNELS-1:0] aw_ready,
    input  logic [CHANNELS-1:0][ADDR_W-1:0] aw_addr,
    input  logic [CHANNELS-1:0][7:0] aw_len,
    input  logic [CHANNELS-1:0][2:0] aw_size,
    input  logic [CHANNELS-1:0][1:0] aw_burst,
    input  logic [CHANNELS-1:0] w_valid,
    output logic [CHANNELS-1:0] w_ready,
    input  logic [CHANNELS-1:0][63:0] w_data,
    input  logic [CHANNELS-1:0][7:0] w_strb,
    input  logic [CHANNELS-1:0] w_last,
    output logic [CHANNELS-1:0] b_valid,
    input  logic [CHANNELS-1:0] b_ready,
    output logic [CHANNELS-1:0][1:0] b_resp,
    input  logic [CHANNELS-1:0] ar_valid,
    output logic [CHANNELS-1:0] ar_ready,
    input  logic [CHANNELS-1:0][ADDR_W-1:0] ar_addr,
    input  logic [CHANNELS-1:0][7:0] ar_len,
    input  logic [CHANNELS-1:0][2:0] ar_size,
    input  logic [CHANNELS-1:0][1:0] ar_burst,
    output logic [CHANNELS-1:0] r_valid,
    input  logic [CHANNELS-1:0] r_ready,
    output logic [CHANNELS-1:0][63:0] r_data,
    output logic [CHANNELS-1:0][1:0] r_resp,
    output logic [CHANNELS-1:0] r_last
);
  localparam int unsigned IdxW = $clog2(SIZE_WORDS);
  logic [63:0] mem[SIZE_WORDS]  /* verilator public_flat_rw */;

  typedef struct packed {
    logic [ADDR_W-1:0] addr;
    logic [63:0] when_;
  } req_t;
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

  logic [CHANNELS-1:0][IdxW-1:0] w_i;
  logic [CHANNELS-1:0] w_ok;
  always_ff @(posedge clk)
    for (int c = 0; c < CHANNELS; c++)
      for (int b = 0; b < 8; b++) if (w_ok[c] && w_strb[c][b]) mem[w_i[c]][8*b+:8] <= w_data[c][8*b+:8];

  for (genvar c = 0; c < CHANNELS; c++) begin : g_c
    req_t rq[16], wq[16];
    logic [4:0] r_head, r_tail, w_head, w_tail, b_head;  // b: written, waits for its answer
    logic [63:0] b_when[16];
    logic [2:0] r_at, w_at;
    logic [63:0] now;
    logic [31:0] lfsr;
    logic hold_r, hold_b;

    logic [ADDR_W-1:0] r_a, w_a;
    assign w_i[c]   = index(w_a);
    assign w_ok[c]  = w_valid[c] && w_ready[c] && good(w_a);
    assign r_a      = place(rq[r_head[3:0]].addr[ADDR_W-1:3], r_at);
    assign w_a      = place(wq[w_head[3:0]].addr[ADDR_W-1:3], w_at);
    assign ar_ready[c] = r_tail - r_head < 5'd16 && !(STALL != 0 && lfsr[1:0] == '0);
    assign aw_ready[c] = w_tail - b_head < 5'd16 && !(STALL != 0 && lfsr[3:2] == '0);
    // Data may come before their address; this memory takes them only after it.
    assign w_ready[c]  = w_head != w_tail && !(STALL != 0 && lfsr[6:5] == '0);
    // An offered answer has to stay.
    assign r_valid[c]  = r_head != r_tail && now >= rq[r_head[3:0]].when_ && !hold_r;
    assign r_data[c]   = good(r_a) ? mem[index(r_a)] : '0;
    assign r_resp[c]   = good(r_a) ? 2'b00 : 2'b11;
    assign r_last[c]   = r_at == 3'd7;
    assign b_valid[c]  = b_head != w_head && now >= b_when[b_head[3:0]] && !hold_b;
    assign b_resp[c]   = good(wq[b_head[3:0]].addr) ? 2'b00 : 2'b11;

    always_ff @(posedge clk) begin
      if (ar_valid[c] && ar_ready[c]) rq[r_tail[3:0]] <= '{ar_addr[c], now + 64'(LATENCY)};
      if (aw_valid[c] && aw_ready[c]) wq[w_tail[3:0]] <= '{aw_addr[c], now};
      if (w_valid[c] && w_ready[c]) b_when[w_head[3:0]] <= now + 64'(LATENCY);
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
        lfsr   <= 32'h1 << (7 * c % 32);
        hold_r <= 1'b0;
        hold_b <= 1'b0;
      end else begin
        now    <= now + 1;
        lfsr   <= {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
        hold_r <= STALL != 0 && lfsr[9:8] == '0 && !(r_valid[c] && !r_ready[c]);
        hold_b <= STALL != 0 && lfsr[12:11] != '0 && !(b_valid[c] && !b_ready[c]);
        if (ar_valid[c] && ar_ready[c]) r_tail <= r_tail + 1'b1;
        if (aw_valid[c] && aw_ready[c]) w_tail <= w_tail + 1'b1;
        if (r_valid[c] && r_ready[c]) begin
          r_at <= r_at + 1'b1;
          if (r_last[c]) r_head <= r_head + 1'b1;
        end
        if (w_valid[c] && w_ready[c]) begin
          w_at <= w_at + 1'b1;
          if (w_at == 3'd7) w_head <= w_head + 1'b1;
        end
        if (b_valid[c] && b_ready[c]) b_head <= b_head + 1'b1;
      end
    end

    // The same line in both directions at the same time
    logic clash;
    always_comb begin
      clash = 1'b0;
      for (int i = 0; i < 16; i++) begin
        if (ar_valid[c] && ar_ready[c] && 5'({1'b0, 4'(i) - b_head[3:0]}) < w_tail - b_head && wq[i].addr[ADDR_W-1:6] == ar_addr[c][ADDR_W-1:6]) clash = 1'b1;
        if (aw_valid[c] && aw_ready[c] && 5'({1'b0, 4'(i) - r_head[3:0]}) < r_tail - r_head && rq[i].addr[ADDR_W-1:6] == aw_addr[c][ADDR_W-1:6]) clash = 1'b1;
      end
      if (ar_valid[c] && ar_ready[c] && aw_valid[c] && aw_ready[c] && ar_addr[c][ADDR_W-1:6] == aw_addr[c][ADDR_W-1:6]) clash = 1'b1;
    end
    assert property (@(posedge clk) disable iff (!rst_n) !clash);
    assert property (@(posedge clk) disable iff (!rst_n) ar_valid[c] |-> ar_len[c] == 8'd7 && ar_size[c] == 3'd3 && ar_burst[c] == 2'b10 && ar_addr[c][2:0] == '0);
    assert property (@(posedge clk) disable iff (!rst_n) aw_valid[c] |-> aw_len[c] == 8'd7 && aw_size[c] == 3'd3 && aw_burst[c] == 2'b01 && aw_addr[c][5:0] == '0);
    assert property (@(posedge clk) disable iff (!rst_n) w_valid[c] && w_ready[c] |-> w_last[c] == (w_at == 3'd7));
    assert property (@(posedge clk) disable iff (!rst_n) w_valid[c] && !w_ready[c] |=> w_valid[c] && $stable({w_data[c], w_strb[c], w_last[c]}));
    assert property (@(posedge clk) disable iff (!rst_n) ar_valid[c] && !ar_ready[c] |=> ar_valid[c] && $stable(ar_addr[c]));
    assert property (@(posedge clk) disable iff (!rst_n) aw_valid[c] && !aw_ready[c] |=> aw_valid[c] && $stable(aw_addr[c]));
  end
endmodule
