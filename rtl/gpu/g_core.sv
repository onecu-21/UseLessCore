// A GPU core: vector engines that share an instruction cache and a data cache.
//
// Every engine has a small instruction cache of its own (1 KiB), because each of
// them takes an instruction in every cycle. The data cache answers one request of
// one engine per cycle, with a whole line. It writes through, so the engines and the
// host always agree on what is in the memory.
module g_core
  import g_pkg::*;
#(
    parameter int unsigned ENGINES = 4,
    parameter int unsigned WARPS = 8,
    parameter int unsigned LANES = 8,
    parameter int unsigned ICACHE_WAYS = 2,  // of 4 KiB
    parameter int unsigned DCACHE_WAYS = 8,
    parameter logic [31:0] MEM_BASE = 32'h8000_0000,
    parameter int unsigned MEM_BITS = 23,
    localparam int unsigned WarpW = $clog2(WARPS)
) (
    input  logic                    clk,
    input  logic                    rst_n,
    input  logic                    clear,    // empty the caches; only while idle
    input  logic [31:0]             hart_base,  // number of the first hardware thread

    input  logic                    start_valid,
    output logic                    start_ready,
    input  logic [31:0]             start_pc,
    input  logic [31:0]             start_gid,
    input  logic [LANES-1:0]        start_mask,
    input  logic [31:0]             arg,
    input  logic [31:0]             count,
    output logic                    idle,     // and everything is in the memory

    output fault_e                  fault,
    output logic [31:0]             fault_pc,
    output logic [31:0]             fault_gid,

    output logic                    m_req_valid,
    input  logic                    m_req_ready,
    output logic                    m_req_we,
    output logic [63:0]             m_req_addr,
    output logic [63:0]             m_req_wdata,
    output logic [ 7:0]             m_req_wstrb,
    input  logic                    m_rsp_valid,
    input  logic [63:0]             m_rsp_rdata,

    output logic [ENGINES-1:0]                  trace_valid,
    output logic [ENGINES-1:0][WarpW-1:0]       trace_warp,
    output logic [ENGINES-1:0][31:0]            trace_gid,
    output logic [ENGINES-1:0][31:0]            trace_pc,
    output logic [ENGINES-1:0][LANES-1:0]       trace_mask,
    output logic [ENGINES-1:0][LANES-1:0]       trace_fault,
    output logic [ENGINES-1:0][LANES-1:0]       trace_mem,
    output logic [ENGINES-1:0][LANES-1:0]       trace_wr,
    output logic [ENGINES-1:0][WarpW-1:0]       trace_wr_warp,
    output logic [ENGINES-1:0][5:0]             trace_wr_rd,
    output logic [ENGINES-1:0][LANES-1:0][31:0] trace_wr_data
);
  typedef struct packed {
    logic [31:0] addr;
    logic [63:0] wdata;
    logic [7:0]  wstrb;
  } dreq_t;

  logic [ENGINES-1:0] e_ready, e_idle, il_valid, il_ready, il_rsp, d_valid, d_ready, d_we, d_rsp;
  logic [ENGINES-1:0][31:0] il_addr, e_fault_pc, e_fault_gid;
  dreq_t [ENGINES-1:0] d_req;
  fault_e [ENGINES-1:0] e_fault;
  logic [63:0] il_data;
  logic [7:0][63:0] d_line;

  // New threads go to the engines in turn, if they have room.
  localparam int unsigned IdW = ENGINES > 1 ? $clog2(ENGINES) : 1;
  logic [IdW-1:0] last, chosen;
  always_comb begin
    chosen = '0;
    for (int e = ENGINES - 1; e >= 0; e--) if (e_ready[e]) chosen = IdW'(e);
    for (int e = ENGINES - 1; e >= 0; e--) if (e_ready[e] && IdW'(e) > last) chosen = IdW'(e);
  end
  assign start_ready = e_ready != '0;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) last <= '0;
    else if (start_valid && start_ready) last <= chosen;
  end

  for (genvar e = 0; e < ENGINES; e++) begin : g_engine
    logic i_valid, i_ready, i_err, i_rsp, i_rsp_err;
    logic [31:0] i_addr;
    logic [63:0] i_data, l0_addr, l0_wdata;
    logic l0_we, l0_idle;
    logic [7:0] l0_wstrb;
    logic [8:0] l0_nc;
    g_ve #(
        .WARPS(WARPS), .LANES(LANES), .MEM_BASE(MEM_BASE), .MEM_BITS(MEM_BITS)
    ) u_ve (
        .clk, .rst_n, .hart_base(hart_base + 32'(e * WARPS * LANES)),
        .start_valid(start_valid && chosen == IdW'(e)), .start_ready(e_ready[e]), .start_pc, .start_gid,
        .start_mask, .arg, .count, .idle(e_idle[e]),
        .i_req_valid(i_valid), .i_req_ready(i_ready), .i_req_err(i_err), .i_req_addr(i_addr),
        .i_rsp_valid(i_rsp), .i_rsp_err, .i_rsp_data(i_data),
        .d_req_valid(d_valid[e]), .d_req_ready(d_ready[e]), .d_req_we(d_we[e]), .d_req_addr(d_req[e].addr),
        .d_req_wdata(d_req[e].wdata), .d_req_wstrb(d_req[e].wstrb), .d_rsp_valid(d_rsp[e]), .d_rsp_line(d_line),
        .fault(e_fault[e]), .fault_pc(e_fault_pc[e]), .fault_gid(e_fault_gid[e]),
        .trace_valid(trace_valid[e]), .trace_warp(trace_warp[e]), .trace_gid(trace_gid[e]), .trace_pc(trace_pc[e]),
        .trace_mask(trace_mask[e]), .trace_fault(trace_fault[e]), .trace_mem(trace_mem[e]), .trace_wr(trace_wr[e]),
        .trace_wr_warp(trace_wr_warp[e]), .trace_wr_rd(trace_wr_rd[e]), .trace_wr_data(trace_wr_data[e])
    );
    rv_cache #(
        .SETS(8), .WAYS(2)
    ) u_l0 (
        .clk, .rst_n, .inval(clear), .wr_idle(l0_idle),
        .req_valid(i_valid), .req_ready(i_ready), .req_we(1'b0), .req_unc(1'b0), .req_err(i_err),
        .req_addr({32'b0, i_addr}), .req_wdata('0), .req_wstrb('0),
        .rsp_valid(i_rsp), .rsp_rdata(i_data), .rsp_err(i_rsp_err),
        .m_req_valid(il_valid[e]), .m_req_ready(il_ready[e]), .m_req_we(l0_we), .m_req_addr(l0_addr),
        .m_req_wdata(l0_wdata), .m_req_wstrb(l0_wstrb), .m_rsp_valid(il_rsp[e]), .m_rsp_rdata(il_data),
        .req_atomic(1'b0), .req_funct5('0), .wr_done(l0_nc[8]), .prb_valid(1'b0), .prb_ready(l0_nc[7]), .prb_line('0),
        .m_req_atomic(l0_nc[6]), .m_req_funct5(l0_nc[5:1]), .m_req_track(l0_nc[0])
    );
    assign il_addr[e] = l0_addr[31:0];
    logic unused;
    assign unused = &{1'b0, l0_nc, l0_we, l0_idle, l0_addr[63:32], l0_wdata, l0_wstrb};
  end

  // If several engines have a fault in the same cycle, the first one counts.
  always_comb begin
    fault     = FAULT_NONE;
    fault_pc  = '0;
    fault_gid = '0;
    for (int e = ENGINES - 1; e >= 0; e--) begin
      if (e_fault[e] != FAULT_NONE) begin
        fault     = e_fault[e];
        fault_pc  = e_fault_pc[e];
        fault_gid = e_fault_gid[e];
      end
    end
  end

  // ------------------------------------------------------------ shared caches
  logic ia_valid, ia_ready, ia_we, ia_rsp, da_valid, da_ready, da_we, da_rsp;
  logic [31:0] ia_addr;
  dreq_t da_req;
  logic ic_idle, ic_we, ic_err, dc_err, dc_idle, ic_m_valid, ic_m_ready, ic_m_rsp, dc_m_valid, dc_m_ready, dc_m_we, dc_m_rsp;
  logic [63:0] ic_m_addr, ic_m_wdata, dc_m_addr, dc_m_wdata;
  logic [7:0] ic_m_wstrb, dc_m_wstrb;
  logic [8:0] ic_nc, dc_nc;  // the caches of the GPU are not coherent
  g_arb #(
      .N(ENGINES), .REQ_W(32)
  ) u_iarb (
      .clk, .rst_n, .c_valid(il_valid), .c_ready(il_ready), .c_we('0), .c_req(il_addr), .c_rsp_valid(il_rsp),
      .m_valid(ia_valid), .m_ready(ia_ready), .m_we(ia_we), .m_req(ia_addr), .m_rsp_valid(ia_rsp)
  );
  rv_cache #(
      .WAYS(ICACHE_WAYS)
  ) u_icache (
      .clk, .rst_n, .inval(clear), .wr_idle(ic_idle),
      .req_valid(ia_valid), .req_ready(ia_ready), .req_we(1'b0), .req_unc(1'b0), .req_err(1'b0),
      .req_addr({32'b0, ia_addr}), .req_wdata('0), .req_wstrb('0),
      .rsp_valid(ia_rsp), .rsp_rdata(il_data), .rsp_err(ic_err),
      .m_req_valid(ic_m_valid), .m_req_ready(ic_m_ready), .m_req_we(ic_we), .m_req_addr(ic_m_addr),
      .m_req_wdata(ic_m_wdata), .m_req_wstrb(ic_m_wstrb), .m_rsp_valid(ic_m_rsp), .m_rsp_rdata,
      .req_atomic(1'b0), .req_funct5('0), .wr_done(ic_nc[8]), .prb_valid(1'b0), .prb_ready(ic_nc[7]), .prb_line('0),
      .m_req_atomic(ic_nc[6]), .m_req_funct5(ic_nc[5:1]), .m_req_track(ic_nc[0])
  );
  g_arb #(
      .N(ENGINES), .REQ_W($bits(dreq_t))
  ) u_darb (
      .clk, .rst_n, .c_valid(d_valid), .c_ready(d_ready), .c_we(d_we), .c_req(d_req), .c_rsp_valid(d_rsp),
      .m_valid(da_valid), .m_ready(da_ready), .m_we(da_we), .m_req(da_req), .m_rsp_valid(da_rsp)
  );
  rv_cache #(
      .WAYS(DCACHE_WAYS), .WORDS(8)
  ) u_dcache (
      .clk, .rst_n, .inval(clear), .wr_idle(dc_idle),
      .req_valid(da_valid), .req_ready(da_ready), .req_we(da_we), .req_unc(1'b0), .req_err(1'b0),
      .req_addr({32'b0, da_req.addr}), .req_wdata(da_req.wdata), .req_wstrb(da_req.wstrb),
      .rsp_valid(da_rsp), .rsp_rdata(d_line), .rsp_err(dc_err),
      .m_req_valid(dc_m_valid), .m_req_ready(dc_m_ready), .m_req_we(dc_m_we), .m_req_addr(dc_m_addr),
      .m_req_wdata(dc_m_wdata), .m_req_wstrb(dc_m_wstrb), .m_rsp_valid(dc_m_rsp), .m_rsp_rdata,
      .req_atomic(1'b0), .req_funct5('0), .wr_done(dc_nc[8]), .prb_valid(1'b0), .prb_ready(dc_nc[7]), .prb_line('0),
      .m_req_atomic(dc_nc[6]), .m_req_funct5(dc_nc[5:1]), .m_req_track(dc_nc[0])
  );
  assign idle = e_idle == '1 && dc_idle;

  logic w_ready, w_rsp;
  logic [6:0] arb_nc;
  rv_mem_arb u_arb (
      .clk, .rst_n,
      .i_req_valid(ic_m_valid), .i_req_ready(ic_m_ready), .i_req_addr(ic_m_addr), .i_rsp_valid(ic_m_rsp),
      .d_req_valid(dc_m_valid), .d_req_ready(dc_m_ready), .d_req_we(dc_m_we), .d_req_addr(dc_m_addr),
      .d_req_wdata(dc_m_wdata), .d_req_wstrb(dc_m_wstrb), .d_rsp_valid(dc_m_rsp),
      .w_req_valid(1'b0), .w_req_ready(w_ready), .w_req_addr('0), .w_rsp_valid(w_rsp),
      .m_req_valid, .m_req_ready, .m_req_we, .m_req_addr, .m_req_wdata, .m_req_wstrb, .m_rsp_valid,
      .d_req_atomic(1'b0), .d_req_funct5('0), .d_req_track(1'b0),
      .m_req_atomic(arb_nc[6]), .m_req_funct5(arb_nc[5:1]), .m_req_track(arb_nc[0])
  );
  logic unused;
  assign unused = &{1'b0, ia_we, ic_idle, ic_we, ic_err, ic_m_wdata, ic_m_wstrb, dc_err, w_ready, w_rsp, ic_nc, dc_nc, arb_nc};
endmodule
