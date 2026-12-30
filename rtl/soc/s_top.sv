// S1 Henosis: two P-cores and four E-cores on one coherent memory (s_soc), with
// their devices, a serial port, and an AXI4 port to the main memory. All harts start in
// the boot ROM.
module s_top
  import rv_pkg::*;
#(
    parameter int unsigned PCORES   = 2,
    parameter int unsigned ECORES   = 4,
    parameter int unsigned BANKS    = 8,
    parameter int unsigned L2_SETS  = 128,
    parameter int unsigned L2_WAYS  = 8,
    parameter int unsigned L3_SETS  = 256,
    parameter int unsigned L3_WAYS  = 16,
    parameter logic [63:0] RESET_PC = s_map::ROM_BASE,
    parameter logic [63:0] RAM_BASE = 64'h8000_0000,
    parameter logic [63:0] RAM_SIZE = 64'h20_0000,
    parameter int unsigned SOURCES  = 32,
    parameter int unsigned TICK     = 1,
    parameter logic [15:0] UART_DIV = 16'd1,
    localparam int unsigned ADDR_W  = s_pkg::ADDR_W
) (
    input  logic clk,
    input  logic rst_n,

    input  logic               uart_rx,
    output logic               uart_tx,
    input  logic [SOURCES-1:1] ext_irq,
    output logic               mem_error,  // the memory has reported an error; stays set

    // AXI4, 64 bits, one ID, whole lines only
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
  localparam int unsigned HARTS = PCORES + ECORES;
  logic [HARTS-1:0] irq_m_soft, irq_m_timer, irq_m_ext, irq_s_ext;
  logic [63:0] mtime;
  logic m_req_valid, m_req_ready, m_req_we, m_rsp_valid, p_req_valid, p_req_we, p_rsp_valid;
  logic [63:0] m_req_addr, m_req_wdata, m_rsp_rdata, p_req_addr, p_req_wdata, p_rsp_rdata;
  logic [7:0] m_req_wstrb, p_req_wstrb;

  s_soc #(
      .PCORES(PCORES), .ECORES(ECORES), .BANKS(BANKS), .L2_SETS(L2_SETS), .L2_WAYS(L2_WAYS), .L3_SETS(L3_SETS),
      .L3_WAYS(L3_WAYS), .RESET_PC(RESET_PC), .RAM_BASE(RAM_BASE), .RAM_SIZE(RAM_SIZE), .ROM_BASE(s_map::ROM_BASE),
      .ROM_SIZE(s_map::ROM_SIZE), .IO_BASE(s_map::DEV_BASE), .IO_SIZE(s_map::DEV_SIZE)
  ) u_soc (
      .clk, .rst_n, .irq_m_soft, .irq_m_timer, .irq_m_ext, .irq_s_ext, .mtime,
      .m_req_valid, .m_req_ready, .m_req_we, .m_req_addr, .m_req_wdata, .m_req_wstrb, .m_rsp_valid, .m_rsp_rdata,
      .p_req_valid, .p_req_ready(1'b1), .p_req_we, .p_req_addr, .p_req_wdata, .p_req_wstrb, .p_rsp_valid, .p_rsp_rdata
  );
  s_periph #(
      .HARTS(HARTS), .SOURCES(SOURCES), .TICK(TICK), .UART_DIV(UART_DIV)
  ) u_periph (
      .clk, .rst_n, .req_valid(p_req_valid), .req_we(p_req_we), .req_addr(p_req_addr), .req_wdata(p_req_wdata),
      .req_strb(p_req_wstrb), .rsp_valid(p_rsp_valid), .rsp_rdata(p_rsp_rdata), .ext_irq, .uart_rx, .uart_tx,
      .irq_m_soft, .irq_m_timer, .irq_m_ext, .irq_s_ext, .mtime
  );
  s_axi #(
      .ADDR_W(ADDR_W)
  ) u_axi (
      .clk, .rst_n, .req_valid(m_req_valid), .req_ready(m_req_ready), .req_we(m_req_we), .req_addr(m_req_addr),
      .req_wdata(m_req_wdata), .req_wstrb(m_req_wstrb), .rsp_valid(m_rsp_valid), .rsp_rdata(m_rsp_rdata), .error(mem_error),
      .aw_valid, .aw_ready, .aw_addr, .aw_len, .aw_size, .aw_burst, .w_valid, .w_ready, .w_data, .w_strb, .w_last,
      .b_valid, .b_ready, .b_resp, .ar_valid, .ar_ready, .ar_addr, .ar_len, .ar_size, .ar_burst,
      .r_valid, .r_ready, .r_data, .r_resp, .r_last
  );
endmodule
