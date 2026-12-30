// The GPU with a memory of 8 MiB. The C++ side is the host.
module tb_gpu #(
    parameter int unsigned ENGINES     = 4,
    parameter int unsigned WARPS       = 8,
    parameter int unsigned LANES       = 8,
    parameter int unsigned DCACHE_WAYS = 8,
    parameter int unsigned MEM_LATENCY = 1,
    parameter int unsigned MEM_STALL   = 0
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        h_we,
    input  logic [3:0]  h_addr,
    input  logic [31:0] h_wdata,
    output logic [31:0] h_rdata,
    output logic        busy,
    // One entry for each engine, and for each lane
    output logic [31:0] t_valid,
    output logic [31:0] t_warp[ENGINES],
    output logic [31:0] t_gid[ENGINES],
    output logic [31:0] t_pc[ENGINES],
    output logic [31:0] t_mask[ENGINES],
    output logic [31:0] t_fault[ENGINES],
    output logic [31:0] t_mem[ENGINES],
    output logic [31:0] t_wr[ENGINES],
    output logic [31:0] t_wr_warp[ENGINES],
    output logic [31:0] t_wr_rd[ENGINES],
    output logic [31:0] t_wr_data[ENGINES*LANES]
);
  logic irq;
  logic m_valid, m_ready, m_we, m_rsp, m_err;
  logic [63:0] m_addr, m_wdata, m_rdata;
  logic [7:0] m_wstrb;
  logic [ENGINES-1:0] valid;
  logic [ENGINES-1:0][$clog2(WARPS)-1:0] warp, wr_warp;
  logic [ENGINES-1:0][31:0] gid, pc;
  logic [ENGINES-1:0][LANES-1:0] mask, flt, memory, wr;
  logic [ENGINES-1:0][5:0] wr_rd;
  logic [ENGINES-1:0][LANES-1:0][31:0] data;
  assign t_valid = 32'(valid);
  for (genvar e = 0; e < ENGINES; e++) begin : g_e
    assign t_warp[e]    = 32'(warp[e]);
    assign t_gid[e]     = gid[e];
    assign t_pc[e]      = pc[e];
    assign t_mask[e]    = 32'(mask[e]);
    assign t_fault[e]   = 32'(flt[e]);
    assign t_mem[e]     = 32'(memory[e]);
    assign t_wr[e]      = 32'(wr[e]);
    assign t_wr_warp[e] = 32'(wr_warp[e]);
    assign t_wr_rd[e]   = 32'(wr_rd[e]);
    for (genvar l = 0; l < LANES; l++) begin : g_l
      assign t_wr_data[e*LANES+l] = data[e][l];
    end
  end

  g_top #(
      .ENGINES(ENGINES), .WARPS(WARPS), .LANES(LANES), .DCACHE_WAYS(DCACHE_WAYS)
  ) u_gpu (
      .clk, .rst_n, .h_we, .h_addr, .h_wdata, .h_rdata, .busy, .irq,
      .m_req_valid(m_valid), .m_req_ready(m_ready), .m_req_we(m_we), .m_req_addr(m_addr),
      .m_req_wdata(m_wdata), .m_req_wstrb(m_wstrb), .m_rsp_valid(m_rsp), .m_rsp_rdata(m_rdata),
      .trace_valid(valid), .trace_warp(warp), .trace_gid(gid), .trace_pc(pc), .trace_mask(mask), .trace_fault(flt),
      .trace_mem(memory), .trace_wr(wr), .trace_wr_warp(wr_warp), .trace_wr_rd(wr_rd), .trace_wr_data(data)
  );
  rv_mem #(
      .SIZE_WORDS(1 << 20), .LATENCY(MEM_LATENCY), .STALL(MEM_STALL)
  ) u_mem (
      .clk, .rst_n, .req_valid(m_valid), .req_ready(m_ready), .req_we(m_we), .req_addr(m_addr),
      .req_wdata(m_wdata), .req_wstrb(m_wstrb), .rsp_valid(m_rsp), .rsp_rdata(m_rdata), .rsp_err(m_err)
  );
  assert property (@(posedge clk) disable iff (!rst_n) !m_err);
  assert property (@(posedge clk) disable iff (!rst_n) !irq);  // nobody has asked for it
endmodule
