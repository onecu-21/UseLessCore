// The SoC: P-cores and E-cores on one shared, coherent memory. Harts 0 to
// PCORES-1 are the P-cores, the E-cores follow. All have the same instruction set, and
// mhartid is the number of the hart.
//
// Devices are outside, on one port that all cores share; see s_top.
module s_soc
  import s_pkg::*;
  import rv_pkg::*;
#(
    parameter int unsigned PCORES  = 2,
    parameter int unsigned ECORES  = 4,
    parameter int unsigned GCORES  = 0,    // others that use the memory: the cores of the GPU
    parameter int unsigned BANKS   = 8,    // of the L2 and L3, see s_l2
    parameter int unsigned CHANNELS = 1,   // of the memory, see s_l2
    parameter int unsigned L2_SETS = 128,
    parameter int unsigned L2_WAYS = 8,
    parameter int unsigned L3_SETS = 256,
    parameter int unsigned L3_WAYS = 16,
    parameter logic [63:0] RESET_PC = 64'h8000_0000,
    parameter logic [63:0] RAM_BASE = 64'h8000_0000,
    parameter logic [63:0] RAM_SIZE = 64'h20_0000,
    parameter logic [63:0] ROM_BASE = RAM_BASE,
    parameter logic [63:0] ROM_SIZE = RAM_SIZE,
    parameter regions_t IO_BASE  = {IO_REGIONS{64'h0200_0000}},
    parameter regions_t IO_SIZE  = {IO_REGIONS{64'h1_0000}},
    localparam int unsigned HARTS   = PCORES + ECORES,
    localparam int unsigned GPORTS  = GCORES != 0 ? GCORES : 1
) (
    input  logic clk,
    input  logic rst_n,

    input  logic [HARTS-1:0] irq_m_soft,
    input  logic [HARTS-1:0] irq_m_timer,
    input  logic [HARTS-1:0] irq_m_ext,
    input  logic [HARTS-1:0] irq_s_ext,
    input  logic [63:0]      mtime,

    // The cores of the GPU: reads and writes, one response for each, in order. Nobody
    // tells them about writes of others.
    input  logic [GPORTS-1:0]       g_req_valid,
    output logic [GPORTS-1:0]       g_req_ready,
    input  logic [GPORTS-1:0]       g_req_we,
    input  logic [GPORTS-1:0][63:0] g_req_addr,
    input  logic [GPORTS-1:0][63:0] g_req_wdata,
    input  logic [GPORTS-1:0][ 7:0] g_req_wstrb,
    output logic [GPORTS-1:0]       g_rsp_valid,
    output logic [GPORTS-1:0][63:0] g_rsp_rdata,

    // Memory, for each channel: one response for every request, in order
    output logic [CHANNELS-1:0]       m_req_valid,
    input  logic [CHANNELS-1:0]       m_req_ready,
    output logic [CHANNELS-1:0]       m_req_we,
    output logic [CHANNELS-1:0][63:0] m_req_addr,
    output logic [CHANNELS-1:0][63:0] m_req_wdata,
    output logic [CHANNELS-1:0][ 7:0] m_req_wstrb,
    input  logic [CHANNELS-1:0]       m_rsp_valid,
    input  logic [CHANNELS-1:0][63:0] m_rsp_rdata,

    // Devices: the same, but only one request at a time. For reads the strobes are the
    // bytes that are wanted; an instruction fetch wants all, whatever they say.
    output logic        p_req_valid,
    input  logic        p_req_ready,
    output logic        p_req_we,
    output logic [63:0] p_req_addr,
    output logic [63:0] p_req_wdata,
    output logic [ 7:0] p_req_wstrb,
    input  logic        p_rsp_valid,
    input  logic [63:0] p_rsp_rdata
);
  localparam int unsigned HW = HARTS > 1 ? $clog2(HARTS) : 1;

  logic [HARTS-1:0] i_req_valid, i_req_ready, i_rsp_valid, w_req_valid, w_req_ready, w_rsp_valid;
  logic [HARTS-1:0] d_req_valid, d_req_ready, d_req_we, d_req_atomic, d_req_track, d_rsp_valid;
  logic [HARTS-1:0][63:0] i_req_addr, w_req_addr, d_req_addr, d_req_wdata, rsp_rdata;
  logic [HARTS-1:0][7:0] d_req_wstrb;
  logic [HARTS-1:0][4:0] d_req_funct5;
  logic [HARTS-1:0] prb_valid, prb_ready, l_valid, l_ready, l_rsp, dev_valid, dev_ready, dev_rsp;
  logic [HARTS-1:0][ADDR_W-1:6] prb_line;
  logic [HARTS-1:0][63:0] l_rdata;
  req_t [HARTS-1:0] req;

  for (genvar h = 0; h < PCORES; h++) begin : g_p
    p_core #(
        .RESET_PC(RESET_PC), .RAM_BASE(RAM_BASE), .RAM_SIZE(RAM_SIZE), .ROM_BASE(ROM_BASE), .ROM_SIZE(ROM_SIZE), .IO_BASE(IO_BASE),
        .IO_SIZE(IO_SIZE)
    ) u_core (
        .clk, .rst_n, .hart_id(64'(h)), .irq_m_soft(irq_m_soft[h]), .irq_m_timer(irq_m_timer[h]), .irq_m_ext(irq_m_ext[h]),
        .irq_s_ext(irq_s_ext[h]), .mtime,
        .i_req_valid(i_req_valid[h]), .i_req_ready(i_req_ready[h]), .i_req_addr(i_req_addr[h]),
        .i_rsp_valid(i_rsp_valid[h]), .i_rsp_rdata(rsp_rdata[h]),
        .w_req_valid(w_req_valid[h]), .w_req_ready(w_req_ready[h]), .w_req_addr(w_req_addr[h]),
        .w_rsp_valid(w_rsp_valid[h]), .w_rsp_rdata(rsp_rdata[h]),
        .d_req_valid(d_req_valid[h]), .d_req_ready(d_req_ready[h]), .d_req_we(d_req_we[h]),
        .d_req_addr(d_req_addr[h]), .d_req_wdata(d_req_wdata[h]), .d_req_wstrb(d_req_wstrb[h]),
        .d_req_atomic(d_req_atomic[h]), .d_req_funct5(d_req_funct5[h]), .d_req_track(d_req_track[h]),
        .d_rsp_valid(d_rsp_valid[h]), .d_rsp_rdata(rsp_rdata[h]),
        .prb_valid(prb_valid[h]), .prb_ready(prb_ready[h]), .prb_line({24'b0, prb_line[h]})
    );
  end

  for (genvar e = 0; e < ECORES; e++) begin : g_e
    localparam int unsigned H = PCORES + e;
    logic trace_valid, trace_intr, trace_rvc, trace_rd_we, trace_rd_f, trace_wr, unused;
    logic [3:0] trace_cause;
    logic [63:0] trace_pc, trace_wr_data;
    logic [31:0] trace_instr;
    e_core #(
        .RESET_PC(RESET_PC), .RAM_BASE(RAM_BASE), .RAM_SIZE(RAM_SIZE), .ROM_BASE(ROM_BASE), .ROM_SIZE(ROM_SIZE), .IO_BASE(IO_BASE),
        .IO_SIZE(IO_SIZE)
    ) u_core (
        .clk, .rst_n, .hart_id(64'(H)), .irq_m_soft(irq_m_soft[H]), .irq_m_timer(irq_m_timer[H]), .irq_m_ext(irq_m_ext[H]),
        .irq_s_ext(irq_s_ext[H]), .mtime,
        .i_req_valid(i_req_valid[H]), .i_req_ready(i_req_ready[H]), .i_req_addr(i_req_addr[H]),
        .i_rsp_valid(i_rsp_valid[H]), .i_rsp_rdata(rsp_rdata[H]),
        .w_req_valid(w_req_valid[H]), .w_req_ready(w_req_ready[H]), .w_req_addr(w_req_addr[H]),
        .w_rsp_valid(w_rsp_valid[H]), .w_rsp_rdata(rsp_rdata[H]),
        .d_req_valid(d_req_valid[H]), .d_req_ready(d_req_ready[H]), .d_req_we(d_req_we[H]),
        .d_req_addr(d_req_addr[H]), .d_req_wdata(d_req_wdata[H]), .d_req_wstrb(d_req_wstrb[H]),
        .d_req_atomic(d_req_atomic[H]), .d_req_funct5(d_req_funct5[H]), .d_req_track(d_req_track[H]),
        .d_rsp_valid(d_rsp_valid[H]), .d_rsp_rdata(rsp_rdata[H]),
        .prb_valid(prb_valid[H]), .prb_ready(prb_ready[H]), .prb_line({24'b0, prb_line[H]}),
        .trace_valid, .trace_intr, .trace_cause, .trace_pc, .trace_instr, .trace_rvc, .trace_rd_we, .trace_rd_f,
        .trace_wr, .trace_wr_data
    );
    assign unused = &{1'b0, trace_valid, trace_intr, trace_cause, trace_pc, trace_instr, trace_rvc, trace_rd_we,
                      trace_rd_f, trace_wr, trace_wr_data};
  end

  for (genvar h = 0; h < HARTS; h++) begin : g_port
    s_port #(
        .MEM_BASE(RAM_BASE)
    ) u_port (
        .clk, .rst_n,
        .i_req_valid(i_req_valid[h]), .i_req_ready(i_req_ready[h]), .i_req_addr(i_req_addr[h]), .i_rsp_valid(i_rsp_valid[h]),
        .w_req_valid(w_req_valid[h]), .w_req_ready(w_req_ready[h]), .w_req_addr(w_req_addr[h]), .w_rsp_valid(w_rsp_valid[h]),
        .d_req_valid(d_req_valid[h]), .d_req_ready(d_req_ready[h]), .d_req_we(d_req_we[h]), .d_req_addr(d_req_addr[h]),
        .d_req_wdata(d_req_wdata[h]), .d_req_wstrb(d_req_wstrb[h]), .d_req_atomic(d_req_atomic[h]),
        .d_req_funct5(d_req_funct5[h]), .d_req_track(d_req_track[h]), .d_rsp_valid(d_rsp_valid[h]),
        .rsp_rdata(rsp_rdata[h]),
        .m_req_valid(l_valid[h]), .m_req_ready(l_ready[h]), .p_req_valid(dev_valid[h]), .p_req_ready(dev_ready[h]),
        .req(req[h]), .m_rsp_valid(l_rsp[h]), .m_rsp_rdata(l_rdata[h]), .p_rsp_valid(dev_rsp[h]), .p_rsp_rdata
    );
  end

  // The harts come first, then the GPU.
  localparam int unsigned N = HARTS + GCORES;
  logic [N-1:0] a_valid, a_ready, a_rsp;
  logic [N-1:0][63:0] a_rdata;
  req_t [N-1:0] a_req;
  assign {a_valid[HARTS-1:0], a_req[HARTS-1:0]}  = {l_valid, req};
  assign {l_ready, l_rsp, l_rdata} = {a_ready[HARTS-1:0], a_rsp[HARTS-1:0], a_rdata[HARTS-1:0]};
  if (GCORES != 0) begin : g_gpu
    logic [GCORES-1:0] unused;
    always_comb
      for (int g = 0; g < GCORES; g++) begin
        a_valid[HARTS+g] = g_req_valid[g];
        a_req[HARTS+g]   = '{we: g_req_we[g], atomic: 1'b0, funct5: '0, track: 1'b0, addr: g_req_addr[g][ADDR_W-1:3],
                             wdata: g_req_wdata[g], wstrb: g_req_wstrb[g]};
        g_req_ready[g]   = a_ready[HARTS+g];
        g_rsp_valid[g]   = a_rsp[HARTS+g];
        g_rsp_rdata[g]   = a_rdata[HARTS+g];
        unused[g]        = &{1'b0, g_req_addr[g][63:ADDR_W], g_req_addr[g][2:0]};
      end
  end else begin : g_no_gpu
    logic unused;
    assign unused = &{1'b0, g_req_valid, g_req_we, g_req_addr, g_req_wdata, g_req_wstrb};
    assign {g_req_ready, g_rsp_valid, g_rsp_rdata} = '0;
  end

  s_l2 #(
      .CORES(HARTS), .OTHERS(GCORES), .BANKS(BANKS), .CHANNELS(CHANNELS), .L2_SETS(L2_SETS), .L2_WAYS(L2_WAYS), .L3_SETS(L3_SETS), .L3_WAYS(L3_WAYS)
  ) u_l2 (
      .clk, .rst_n, .req_valid(a_valid), .req_ready(a_ready), .req(a_req), .rsp_valid(a_rsp), .rsp_rdata(a_rdata),
      .prb_valid, .prb_ready, .prb_line,
      .m_req_valid, .m_req_ready, .m_req_we, .m_req_addr, .m_req_wdata, .m_req_wstrb, .m_rsp_valid, .m_rsp_rdata
  );

  // ------------------------------------------------------------------- devices
  // One request at a time, in turns
  logic busy;
  logic [HW-1:0] owner, pick;
  always_comb begin
    pick = '0;
    for (int h = HARTS - 1; h >= 0; h--) if (dev_valid[h]) pick = HW'(h);
    for (int h = HARTS - 1; h >= 0; h--) if (dev_valid[h] && HW'(h) > owner) pick = HW'(h);
    for (int h = 0; h < HARTS; h++) begin
      dev_ready[h] = !busy && p_req_ready && pick == HW'(h);
      dev_rsp[h]   = p_rsp_valid && owner == HW'(h);
    end
  end
  assign p_req_valid = dev_valid != '0 && !busy;
  assign p_req_we    = req[pick].we;
  assign p_req_addr  = {24'b0, req[pick].addr, 3'b000};
  assign p_req_wdata = req[pick].wdata;
  assign p_req_wstrb = req[pick].wstrb;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      busy  <= 1'b0;
      owner <= '0;
    end else if (p_req_valid && p_req_ready) begin
      busy  <= 1'b1;
      owner <= pick;
    end else if (p_rsp_valid) busy <= 1'b0;
  end
endmodule
