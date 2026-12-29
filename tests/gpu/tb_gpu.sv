// The GPU with a memory of 8 MiB. The C++ side is the host.
module tb_gpu
  import g_pkg::*;
#(
    parameter int unsigned WARPS       = 8,
    parameter int unsigned LANES       = 8,
    parameter int unsigned DCACHE_WAYS = 4,
    parameter int unsigned MEM_LATENCY = 1,
    parameter int unsigned MEM_STALL   = 0
) (
    input  logic                     clk,
    input  logic                     rst_n,
    input  logic                     h_we,
    input  logic [3:0]               h_addr,
    input  logic [31:0]              h_wdata,
    output logic [31:0]              h_rdata,
    output logic                     busy,
    output logic [7:0]               warps,
    output logic [7:0]               lanes,
    output logic                     trace_valid,
    output logic [$clog2(WARPS)-1:0] trace_warp,
    output logic [31:0]              trace_gid,
    output logic [31:0]              trace_pc,
    output logic [15:0]              trace_mask,
    output logic [15:0]              trace_fault,
    output logic [15:0]              trace_wr,
    output logic [$clog2(WARPS)-1:0] trace_wr_warp,
    output logic [4:0]               trace_wr_rd,
    output logic [15:0][31:0]        trace_wr_data,
    output logic [15:0]              trace_fwr,
    output logic [$clog2(WARPS)-1:0] trace_fwr_warp,
    output logic [4:0]               trace_fwr_rd,
    output logic [15:0][31:0]        trace_fwr_data
);
  logic m_valid, m_ready, m_we, m_rsp, m_err;
  logic [63:0] m_addr, m_wdata, m_rdata;
  logic [7:0] m_wstrb;
  logic [LANES-1:0] mask, flt, wr, fwr;
  logic [LANES-1:0][31:0] data, fdata;
  assign warps         = 8'(WARPS);
  assign lanes         = 8'(LANES);
  assign trace_mask    = 16'(mask);
  assign trace_fault   = 16'(flt);
  assign trace_wr      = 16'(wr);
  assign trace_wr_data = 512'(data);
  assign trace_fwr      = 16'(fwr);
  assign trace_fwr_data = 512'(fdata);

  g_top #(
      .WARPS(WARPS), .LANES(LANES), .DCACHE_WAYS(DCACHE_WAYS)
  ) u_gpu (
      .clk, .rst_n, .h_we, .h_addr, .h_wdata, .h_rdata, .busy,
      .m_req_valid(m_valid), .m_req_ready(m_ready), .m_req_we(m_we), .m_req_addr(m_addr),
      .m_req_wdata(m_wdata), .m_req_wstrb(m_wstrb), .m_rsp_valid(m_rsp), .m_rsp_rdata(m_rdata),
      .trace_valid, .trace_warp, .trace_gid, .trace_pc, .trace_mask(mask), .trace_fault(flt),
      .trace_wr(wr), .trace_wr_warp, .trace_wr_rd, .trace_wr_data(data),
      .trace_fwr(fwr), .trace_fwr_warp, .trace_fwr_rd, .trace_fwr_data(fdata)
  );
  rv_mem #(
      .SIZE_WORDS(1 << 20), .LATENCY(MEM_LATENCY), .STALL(MEM_STALL)
  ) u_mem (
      .clk, .rst_n, .req_valid(m_valid), .req_ready(m_ready), .req_we(m_we), .req_addr(m_addr),
      .req_wdata(m_wdata), .req_wstrb(m_wstrb), .rsp_valid(m_rsp), .rsp_rdata(m_rdata), .rsp_err(m_err)
  );
  assert property (@(posedge clk) disable iff (!rst_n) !m_err);
endmodule
