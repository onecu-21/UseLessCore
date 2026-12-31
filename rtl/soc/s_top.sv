// S1 Henosis: two P-cores, four E-cores and a GPU of eight cores on one memory (s_soc),
// with their devices, a serial port, and an AXI4 port to the main memory. All harts start in
// the boot ROM.
module s_top
  import rv_pkg::*;
#(
    parameter int unsigned PCORES   = 2,
    parameter int unsigned ECORES   = 4,
    parameter int unsigned GCORES   = 8,   // 0: no GPU
    parameter int unsigned BANKS    = 8,
    parameter int unsigned CHANNELS = 1,   // of the memory: power of two, not more than banks
    parameter int unsigned L2_SETS  = 128,
    parameter int unsigned L2_WAYS  = 8,
    parameter int unsigned L3_SETS  = 256,
    parameter int unsigned L3_WAYS  = 16,
    parameter logic [63:0] RESET_PC = s_map::ROM_BASE,
    parameter logic [63:0] RAM_BASE = 64'h8000_0000,
    parameter logic [63:0] RAM_SIZE = 64'h400_0000,  // at least the memory in the device tree
    parameter int unsigned SOURCES  = 32,
    parameter int unsigned TICK     = 1,
    parameter logic [15:0] UART_DIV = 16'd1,
    parameter logic [63:0] DTB_ADDR = s_map::ROM_BASE + 64'h200,  // that one describes the default sizes
    parameter logic [63:0] DTB_COPY = 64'h8200_0000,  // the boot ROM copies it to here
    localparam int unsigned ADDR_W  = s_pkg::ADDR_W
) (
    input  logic clk,
    input  logic rst_n,

    input  logic               uart_rx,
    output logic               uart_tx,
    input  logic [SOURCES-1:1] ext_irq,
    output logic               mem_error,  // the memory has reported an error; stays set

    // For each channel of the memory: AXI4, 64 bits, one ID, whole lines only. Line n is on
    // channel n % CHANNELS.
    output logic [CHANNELS-1:0]              aw_valid,
    input  logic [CHANNELS-1:0]              aw_ready,
    output logic [CHANNELS-1:0][ADDR_W-1:0]  aw_addr,
    output logic [CHANNELS-1:0][7:0]         aw_len,
    output logic [CHANNELS-1:0][2:0]         aw_size,
    output logic [CHANNELS-1:0][1:0]         aw_burst,
    output logic [CHANNELS-1:0]              w_valid,
    input  logic [CHANNELS-1:0]              w_ready,
    output logic [CHANNELS-1:0][63:0]        w_data,
    output logic [CHANNELS-1:0][ 7:0]        w_strb,
    output logic [CHANNELS-1:0]              w_last,
    input  logic [CHANNELS-1:0]              b_valid,
    output logic [CHANNELS-1:0]              b_ready,
    input  logic [CHANNELS-1:0][1:0]         b_resp,
    output logic [CHANNELS-1:0]              ar_valid,
    input  logic [CHANNELS-1:0]              ar_ready,
    output logic [CHANNELS-1:0][ADDR_W-1:0]  ar_addr,
    output logic [CHANNELS-1:0][7:0]         ar_len,
    output logic [CHANNELS-1:0][2:0]         ar_size,
    output logic [CHANNELS-1:0][1:0]         ar_burst,
    input  logic [CHANNELS-1:0]              r_valid,
    output logic [CHANNELS-1:0]              r_ready,
    input  logic [CHANNELS-1:0][63:0]        r_data,
    input  logic [CHANNELS-1:0][1:0]         r_resp,
    input  logic [CHANNELS-1:0]              r_last
);
  localparam int unsigned HARTS = PCORES + ECORES;
  localparam int unsigned GP    = GCORES != 0 ? GCORES : 1;
  logic [HARTS-1:0] irq_m_soft, irq_m_timer, irq_m_ext, irq_s_ext;
  logic [63:0] mtime;
  logic [CHANNELS-1:0] m_req_valid, m_req_ready, m_req_we, m_rsp_valid, errors;
  logic [CHANNELS-1:0][63:0] m_req_addr, m_req_wdata, m_rsp_rdata;
  logic [CHANNELS-1:0][7:0] m_req_wstrb;
  logic p_req_valid, p_req_we, p_rsp_valid;
  logic [63:0] p_req_addr, p_req_wdata, p_rsp_rdata;
  logic [7:0] p_req_wstrb;

  logic [GP-1:0] g_req_valid, g_req_ready, g_req_we, g_rsp_valid;
  logic [GP-1:0][63:0] g_req_addr, g_req_wdata, g_rsp_rdata;
  logic [GP-1:0][7:0] g_req_wstrb;
  logic gpu_we, gpu_irq;
  logic [3:0] gpu_addr;
  logic [31:0] gpu_wdata, gpu_rdata;

  s_soc #(
      .PCORES(PCORES), .ECORES(ECORES), .GCORES(GCORES), .BANKS(BANKS), .CHANNELS(CHANNELS), .L2_SETS(L2_SETS), .L2_WAYS(L2_WAYS), .L3_SETS(L3_SETS),
      .L3_WAYS(L3_WAYS), .RESET_PC(RESET_PC), .RAM_BASE(RAM_BASE), .RAM_SIZE(RAM_SIZE), .ROM_BASE(s_map::ROM_BASE),
      .ROM_SIZE(s_map::ROM_SIZE), .IO_BASE(s_map::DEV_BASE), .IO_SIZE(s_map::DEV_SIZE)
  ) u_soc (
      .clk, .rst_n, .irq_m_soft, .irq_m_timer, .irq_m_ext, .irq_s_ext, .mtime,
      .g_req_valid, .g_req_ready, .g_req_we, .g_req_addr, .g_req_wdata, .g_req_wstrb, .g_rsp_valid, .g_rsp_rdata,
      .m_req_valid, .m_req_ready, .m_req_we, .m_req_addr, .m_req_wdata, .m_req_wstrb, .m_rsp_valid, .m_rsp_rdata,
      .p_req_valid, .p_req_ready(1'b1), .p_req_we, .p_req_addr, .p_req_wdata, .p_req_wstrb, .p_rsp_valid, .p_rsp_rdata
  );
  s_periph #(
      .HARTS(HARTS), .SOURCES(SOURCES), .TICK(TICK), .UART_DIV(UART_DIV), .DTB_ADDR(DTB_ADDR), .DTB_COPY(DTB_COPY)
  ) u_periph (
      .clk, .rst_n, .req_valid(p_req_valid), .req_we(p_req_we), .req_addr(p_req_addr), .req_wdata(p_req_wdata),
      .req_strb(p_req_wstrb), .rsp_valid(p_rsp_valid), .rsp_rdata(p_rsp_rdata), .ext_irq, .uart_rx, .uart_tx,
      .gpu_we, .gpu_addr, .gpu_wdata, .gpu_rdata, .gpu_irq, .irq_m_soft, .irq_m_timer, .irq_m_ext, .irq_s_ext, .mtime
  );

  if (GCORES != 0) begin : g_gpu
    localparam int unsigned VES = GCORES * 4;
    logic busy, unused;
    logic [VES-1:0] trace_valid;
    logic [VES-1:0][2:0] trace_warp, trace_wr_warp;
    logic [VES-1:0][31:0] trace_gid, trace_pc;
    logic [VES-1:0][7:0] trace_mask, trace_fault, trace_mem, trace_wr;
    logic [VES-1:0][5:0] trace_wr_rd;
    logic [VES-1:0][7:0][31:0] trace_wr_data;
    g_top #(
        .CORES(GCORES), .MEM_BASE(RAM_BASE[31:0]), .MEM_BITS($clog2(RAM_SIZE))
    ) u_gpu (
        .clk, .rst_n, .h_we(gpu_we), .h_addr(gpu_addr), .h_wdata(gpu_wdata), .h_rdata(gpu_rdata), .busy, .irq(gpu_irq),
        .m_req_valid(g_req_valid), .m_req_ready(g_req_ready), .m_req_we(g_req_we), .m_req_addr(g_req_addr),
        .m_req_wdata(g_req_wdata), .m_req_wstrb(g_req_wstrb), .m_rsp_valid(g_rsp_valid), .m_rsp_rdata(g_rsp_rdata),
        .trace_valid, .trace_warp, .trace_gid, .trace_pc, .trace_mask, .trace_fault, .trace_mem,
        .trace_wr, .trace_wr_warp, .trace_wr_rd, .trace_wr_data
    );
    assign unused = &{1'b0, busy, trace_valid, trace_warp, trace_gid, trace_pc, trace_mask, trace_fault, trace_mem,
                      trace_wr, trace_wr_warp, trace_wr_rd, trace_wr_data};
  end else begin : g_no_gpu
    logic unused;
    assign unused = &{1'b0, gpu_we, gpu_addr, gpu_wdata, g_req_ready, g_rsp_valid, g_rsp_rdata};
    assign {gpu_rdata, gpu_irq, g_req_valid, g_req_we, g_req_addr, g_req_wdata, g_req_wstrb} = '0;
  end
  for (genvar c = 0; c < CHANNELS; c++) begin : g_channel
    s_axi #(
        .ADDR_W(ADDR_W)
    ) u_axi (
        .clk, .rst_n, .req_valid(m_req_valid[c]), .req_ready(m_req_ready[c]), .req_we(m_req_we[c]), .req_addr(m_req_addr[c]),
        .req_wdata(m_req_wdata[c]), .req_wstrb(m_req_wstrb[c]), .rsp_valid(m_rsp_valid[c]), .rsp_rdata(m_rsp_rdata[c]),
        .error(errors[c]),
        .aw_valid(aw_valid[c]), .aw_ready(aw_ready[c]), .aw_addr(aw_addr[c]), .aw_len(aw_len[c]), .aw_size(aw_size[c]),
        .aw_burst(aw_burst[c]), .w_valid(w_valid[c]), .w_ready(w_ready[c]), .w_data(w_data[c]), .w_strb(w_strb[c]),
        .w_last(w_last[c]), .b_valid(b_valid[c]), .b_ready(b_ready[c]), .b_resp(b_resp[c]), .ar_valid(ar_valid[c]),
        .ar_ready(ar_ready[c]), .ar_addr(ar_addr[c]), .ar_len(ar_len[c]), .ar_size(ar_size[c]), .ar_burst(ar_burst[c]),
        .r_valid(r_valid[c]), .r_ready(r_ready[c]), .r_data(r_data[c]), .r_resp(r_resp[c]), .r_last(r_last[c])
    );
  end
  assign mem_error = errors != '0;
endmodule
