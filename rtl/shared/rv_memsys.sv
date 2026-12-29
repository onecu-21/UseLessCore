// The memory system of a single core below the L1 caches: its three ports, L2 and
// L3, one port to memory and one to devices. Several cores share rtl/soc/s_l2.sv
// instead.
//
// L1 caches write through, so the L2 sees every write, in one order. Nobody else
// writes, so there are no probes, and rv_amo_seq does the atomic operations.
// Devices are never cached. A request to the other side waits until all earlier
// ones are answered, which keeps the responses in order.
module rv_memsys #(
    parameter int unsigned L2_SETS = 1024,  // 512 KiB, 0: no L2
    parameter int unsigned L2_WAYS = 8,
    parameter int unsigned L3_SETS = 2048,  // 2 MiB, 0: no L3
    parameter int unsigned L3_WAYS = 16,
    parameter logic [63:0] MEM_BASE = 64'h8000_0000  // devices are below
) (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        i_req_valid,
    output logic        i_req_ready,
    input  logic [63:0] i_req_addr,
    output logic        i_rsp_valid,

    input  logic        w_req_valid,
    output logic        w_req_ready,
    input  logic [63:0] w_req_addr,
    output logic        w_rsp_valid,

    input  logic        d_req_valid,
    output logic        d_req_ready,
    input  logic        d_req_we,
    input  logic [63:0] d_req_addr,
    input  logic [63:0] d_req_wdata,
    input  logic [ 7:0] d_req_wstrb,
    input  logic        d_req_atomic,
    input  logic [ 4:0] d_req_funct5,
    output logic        d_rsp_valid,

    output logic [63:0] rsp_rdata,  // for all three

    // Memory: one response for every request, in order
    output logic        m_req_valid,
    input  logic        m_req_ready,
    output logic        m_req_we,
    output logic [63:0] m_req_addr,
    output logic [63:0] m_req_wdata,
    output logic [ 7:0] m_req_wstrb,
    input  logic        m_rsp_valid,
    input  logic [63:0] m_rsp_rdata,

    // Devices: the same
    output logic        p_req_valid,
    input  logic        p_req_ready,
    output logic        p_req_we,
    output logic [63:0] p_req_addr,
    output logic [63:0] p_req_wdata,
    output logic [ 7:0] p_req_wstrb,
    input  logic        p_rsp_valid,
    input  logic [63:0] p_rsp_rdata
);
  localparam int unsigned Inflight = 32;  // power of two
  localparam int unsigned OpenW = $clog2(Inflight) + 1;

  logic a_valid, a_ready, a_we, a_dev, a_rsp, go;
  logic [63:0] a_addr, a_wdata, a_rdata;
  logic [7:0] a_wstrb;
  logic r_valid, r_ready, r_we, r_atomic, r_track, r_rsp;  // before the atomics
  logic hold, w_ready;  // the walker, which goes first, must not push an AMO aside
  logic [4:0] r_funct5;
  logic [63:0] r_wdata;
  rv_mem_arb #(
      .MAX_INFLIGHT(Inflight)
  ) u_arb (
      .clk, .rst_n,
      .i_req_valid, .i_req_ready, .i_req_addr, .i_rsp_valid,
      .d_req_valid, .d_req_ready, .d_req_we, .d_req_addr, .d_req_wdata, .d_req_wstrb, .d_rsp_valid,
      .w_req_valid(w_req_valid && !hold), .w_req_ready(w_ready), .w_req_addr, .w_rsp_valid,
      .d_req_atomic, .d_req_funct5, .d_req_track(1'b0),
      .m_req_valid(r_valid), .m_req_ready(r_ready), .m_req_we(r_we), .m_req_addr(a_addr),
      .m_req_wdata(r_wdata), .m_req_wstrb(a_wstrb), .m_rsp_valid(r_rsp),
      .m_req_atomic(r_atomic), .m_req_funct5(r_funct5), .m_req_track(r_track)
  );
  assign w_req_ready = w_ready && !hold;
  rv_amo_seq #(
      .OPEN(Inflight)
  ) u_amo (
      .clk, .rst_n,
      .req_valid(r_valid), .req_ready(r_ready), .req_we(r_we), .req_atomic(r_atomic), .req_funct5(r_funct5),
      .req_wdata(r_wdata), .req_wstrb(a_wstrb), .hold, .rsp_valid(r_rsp), .rsp_rdata,
      .m_req_valid(a_valid), .m_req_ready(a_ready), .m_req_we(a_we), .m_req_wdata(a_wdata),
      .m_rsp_valid(a_rsp), .m_rsp_rdata(a_rdata)
  );
  logic unused_track;
  assign unused_track = &{1'b0, r_track};

  // The ports between the levels: 0 above the L2, 1 between them, 2 below
  logic c_valid[3]  /* verilator split_var */;
  logic c_ready[3]  /* verilator split_var */;
  logic c_we[3]  /* verilator split_var */;
  logic c_rsp[3]  /* verilator split_var */;
  logic [63:0] c_addr[3]  /* verilator split_var */;
  logic [63:0] c_wdata[3]  /* verilator split_var */;
  logic [63:0] c_rdata[3]  /* verilator split_var */;
  logic [7:0] c_wstrb[3]  /* verilator split_var */;

  // ------------------------------------------------------------------- devices
  logic side;  // the open requests go to devices
  logic [OpenW-1:0] open;
  assign a_dev       = a_addr < MEM_BASE;
  assign go          = open == '0 || side == a_dev;
  assign c_valid[0]  = a_valid && go && !a_dev;
  assign p_req_valid = a_valid && go && a_dev;
  assign a_ready     = go && (a_dev ? p_req_ready : c_ready[0]);
  assign a_rsp       = c_rsp[0] || p_rsp_valid;
  assign a_rdata     = side ? p_rsp_rdata : c_rdata[0];
  assign p_req_we    = a_we;
  assign p_req_addr  = a_addr;
  assign p_req_wdata = a_wdata;
  assign p_req_wstrb = a_wstrb;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      side <= 1'b0;
      open <= '0;
    end else begin
      open <= open + OpenW'(a_valid && a_ready) - OpenW'(a_rsp);
      if (a_valid && a_ready) side <= a_dev;
    end
  end

  // -------------------------------------------------------------------- levels
  assign c_we[0]    = a_we;
  assign c_addr[0]  = a_addr;
  assign c_wdata[0] = a_wdata;
  assign c_wstrb[0] = a_wstrb;
  for (genvar l = 0; l < 2; l++) begin : g_level
    localparam int unsigned Sets = l == 0 ? L2_SETS : L3_SETS;
    if (Sets != 0) begin : g_cache
      // One core only: nobody to keep coherent
      logic no_probe, unused;
      logic [39:6] no_line;
      assign unused = &{1'b0, no_probe, no_line};
      rv_ucache #(
          .SETS(Sets), .WAYS(l == 0 ? L2_WAYS : L3_WAYS), .MSHRS(8), .QUEUE(32),
          .DATA_LAT(l == 0 ? 2 : 6)
      ) u_cache (
          .clk, .rst_n,
          .req_valid(c_valid[l]), .req_ready(c_ready[l]), .req_we(c_we[l]), .req_addr(c_addr[l]),
          .req_wdata(c_wdata[l]), .req_wstrb(c_wstrb[l]), .req_atomic(1'b0), .req_funct5('0),
          .req_src('0), .req_track(1'b0), .prb_valid(no_probe), .prb_ready(1'b0), .prb_line(no_line), .rsp_valid(c_rsp[l]), .rsp_rdata(c_rdata[l]),
          .m_req_valid(c_valid[l+1]), .m_req_ready(c_ready[l+1]), .m_req_we(c_we[l+1]),
          .m_req_addr(c_addr[l+1]), .m_req_wdata(c_wdata[l+1]), .m_req_wstrb(c_wstrb[l+1]),
          .m_rsp_valid(c_rsp[l+1]), .m_rsp_rdata(c_rdata[l+1])
      );
    end else begin : g_none
      assign c_valid[l+1] = c_valid[l];
      assign c_ready[l]   = c_ready[l+1];
      assign c_we[l+1]    = c_we[l];
      assign c_addr[l+1]  = c_addr[l];
      assign c_wdata[l+1] = c_wdata[l];
      assign c_wstrb[l+1] = c_wstrb[l];
      assign c_rsp[l]     = c_rsp[l+1];
      assign c_rdata[l]   = c_rdata[l+1];
    end
  end
  assign m_req_valid = c_valid[2];
  assign c_ready[2]  = m_req_ready;
  assign m_req_we    = c_we[2];
  assign m_req_addr  = c_addr[2];
  assign m_req_wdata = c_wdata[2];
  assign m_req_wstrb = c_wstrb[2];
  assign c_rsp[2]    = m_rsp_valid;
  assign c_rdata[2]  = m_rsp_rdata;

  assert property (@(posedge clk) disable iff (!rst_n) !(c_rsp[0] && p_rsp_valid));
endmodule
