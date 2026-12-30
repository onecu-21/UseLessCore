// AXI4 master for the memory port of s_l2, which sends whole lines: every read and
// every write becomes one burst of 8 words. Reads wrap, with the wanted word first.
//
// All bursts have the same ID, so the answers come in order. Writes are answered
// to the L3 when they are taken here. AXI does not order reads against writes:
// a read of a line that is still being written waits until the memory has it. The
// other way round nothing has to be done, for the L3 does not write back a line
// before it has read it.
module s_axi #(
    parameter int unsigned ADDR_W = 40,
    parameter int unsigned QUEUE  = 64,  // words on their way, power of two
    parameter int unsigned WRITES = 8    // lines being written, power of two
) (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        req_valid,
    output logic        req_ready,
    input  logic        req_we,
    input  logic [63:0] req_addr,
    input  logic [63:0] req_wdata,
    input  logic [ 7:0] req_wstrb,
    output logic        rsp_valid,
    output logic [63:0] rsp_rdata,
    output logic        error,  // stays set after the memory has reported an error

    output logic              aw_valid,
    input  logic              aw_ready,
    output logic [ADDR_W-1:0] aw_addr,
    output logic [7:0]        aw_len,
    output logic [2:0]        aw_size,
    output logic [1:0]        aw_burst,
    output logic              w_valid,
    input  logic              w_ready,
    output logic [63:0]       w_data,
    output logic [ 7:0]       w_strb,
    output logic              w_last,
    input  logic              b_valid,
    output logic              b_ready,
    input  logic [1:0]        b_resp,
    output logic              ar_valid,
    input  logic              ar_ready,
    output logic [ADDR_W-1:0] ar_addr,
    output logic [7:0]        ar_len,
    output logic [2:0]        ar_size,
    output logic [1:0]        ar_burst,
    input  logic              r_valid,
    output logic              r_ready,
    input  logic [63:0]       r_data,
    input  logic [1:0]        r_resp,
    input  logic              r_last
);
  localparam int unsigned QW = $clog2(QUEUE);
  localparam int unsigned LW = $clog2(WRITES);
  localparam int unsigned DW = LW + 3;  // words of these lines

  logic [2:0] at;  // position in the line
  logic first, fire, is_write[QUEUE];
  logic [QW:0] q_head, q_tail;
  logic [LW:0] l_head, l_tail;
  logic [WRITES-1:0] l_valid;
  logic [ADDR_W-1:6] l_line[WRITES];
  logic [DW:0] d_head, d_tail;
  logic [71:0] d_mem[WRITES*8];
  logic same, q_full, front_write;

  assign first  = at == '0;
  assign q_full = q_tail - q_head == (QW + 1)'(QUEUE);
  always_comb begin
    same = 1'b0;
    for (int i = 0; i < WRITES; i++) if (l_valid[i] && l_line[i] == req_addr[ADDR_W-1:6]) same = 1'b1;
  end
  // The first word needs room for the whole line; the others follow without a check.
  assign req_ready = !q_full && (!first || (req_we ? !aw_valid && l_tail - l_head != (LW + 1)'(WRITES)
                                                   : !ar_valid && !same));
  assign fire      = req_valid && req_ready;

  assign {aw_len, aw_size, aw_burst} = {8'd7, 3'd3, 2'b01};  // INCR
  assign {ar_len, ar_size, ar_burst} = {8'd7, 3'd3, 2'b10};  // WRAP

  // Written words wait here. A line gives its place back with the answer.
  assign w_valid          = d_head != d_tail;
  assign {w_strb, w_data} = d_mem[d_head[DW-1:0]];
  assign w_last           = d_head[2:0] == 3'd7;
  assign b_ready          = 1'b1;

  // Answers in the order of the requests
  assign front_write = is_write[q_head[QW-1:0]];
  assign r_ready     = q_head != q_tail && !front_write;
  assign rsp_valid   = q_head != q_tail && (front_write || r_valid);
  assign rsp_rdata   = r_data;

  always_ff @(posedge clk) begin
    if (fire) is_write[q_tail[QW-1:0]] <= req_we;
    if (fire && first && req_we) begin
      aw_addr                <= req_addr[ADDR_W-1:0];
      l_line[l_tail[LW-1:0]] <= req_addr[ADDR_W-1:6];
    end
    if (fire && first && !req_we) ar_addr <= req_addr[ADDR_W-1:0];
    if (fire && req_we) d_mem[d_tail[DW-1:0]] <= {req_wstrb, req_wdata};
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      at       <= '0;
      q_head   <= '0;
      q_tail   <= '0;
      l_head   <= '0;
      l_tail   <= '0;
      l_valid  <= '0;
      d_head   <= '0;
      d_tail   <= '0;
      aw_valid <= 1'b0;
      ar_valid <= 1'b0;
      error    <= 1'b0;
    end else begin
      if (fire) at <= at + 1'b1;
      q_tail <= q_tail + (QW + 1)'(fire);
      q_head <= q_head + (QW + 1)'(rsp_valid);
      if (aw_ready) aw_valid <= 1'b0;
      if (ar_ready) ar_valid <= 1'b0;
      if (fire && first && req_we) begin
        aw_valid                <= 1'b1;
        l_valid[l_tail[LW-1:0]] <= 1'b1;
        l_tail                  <= l_tail + 1'b1;
      end
      if (fire && first && !req_we) ar_valid <= 1'b1;
      if (fire && req_we) d_tail <= d_tail + 1'b1;
      if (w_valid && w_ready) d_head <= d_head + 1'b1;
      if (b_valid) begin
        l_valid[l_head[LW-1:0]] <= 1'b0;
        l_head                  <= l_head + 1'b1;
      end
      if ((b_valid && b_resp[1]) || (r_valid && r_ready && r_resp[1])) error <= 1'b1;
    end
  end

  logic unused;
  assign unused = &{1'b0, req_addr[63:ADDR_W], b_resp[0], r_resp[0], r_last};

  logic [ADDR_W-1:6] cur_line;
  logic cur_we;
  always_ff @(posedge clk) if (fire && first) {cur_line, cur_we} <= {req_addr[ADDR_W-1:6], req_we};
  assert property (@(posedge clk) disable iff (!rst_n) fire && !first |-> req_addr[ADDR_W-1:6] == cur_line && req_we == cur_we);
  assert property (@(posedge clk) disable iff (!rst_n) fire && first && req_we |-> req_addr[5:3] == '0);
  assert property (@(posedge clk) disable iff (!rst_n) b_valid |-> l_head != l_tail);
  assert property (@(posedge clk) disable iff (!rst_n) l_tail - l_head <= (LW + 1)'(WRITES) && q_tail - q_head <= (QW + 1)'(QUEUE));
  assert property (@(posedge clk) disable iff (!rst_n) aw_valid && !aw_ready |=> aw_valid && $stable(aw_addr));
  assert property (@(posedge clk) disable iff (!rst_n) ar_valid && !ar_ready |=> ar_valid && $stable(ar_addr));
endmodule
