// The devices of the SoC on the port of s_soc: boot ROM, CLINT, PLIC and serial port,
// at the addresses in s_map, and the way to the registers of the GPU. Those have 4 bytes
// each, and an access should have the same size.
//
// A request is answered in the next cycle. Registers that do not exist read as 0, and
// writes to them, or to the ROM, do nothing.
module s_periph
  import rv_pkg::*;
#(
    parameter int unsigned HARTS    = 6,
    parameter int unsigned SOURCES  = 32,     // interrupts of the PLIC, with number 0
    parameter int unsigned TICK     = 1,      // clock cycles for each step of mtime
    parameter logic [15:0] UART_DIV = 16'd1,  // the boot ROM sets this: clock / (16 * baud)
    parameter logic [63:0] DTB_ADDR = s_map::ROM_BASE + 64'h200,  // for the software: the device tree
    parameter logic [63:0] DTB_COPY = 64'h0                       // see s_bootrom
) (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        req_valid,
    input  logic        req_we,
    input  logic [63:0] req_addr,
    input  logic [63:0] req_wdata,
    input  logic [ 7:0] req_strb,  // of reads too
    output logic        rsp_valid,
    output logic [63:0] rsp_rdata,

    input  logic [SOURCES-1:1] ext_irq,  // the numbers UART_IRQ and GPU_IRQ are not used
    input  logic        uart_rx,
    output logic        uart_tx,

    output logic        gpu_we,
    output logic [ 3:0] gpu_addr,
    output logic [31:0] gpu_wdata,
    input  logic [31:0] gpu_rdata,
    input  logic        gpu_irq,

    output logic [HARTS-1:0] irq_m_soft,
    output logic [HARTS-1:0] irq_m_timer,
    output logic [HARTS-1:0] irq_m_ext,
    output logic [HARTS-1:0] irq_s_ext,
    output logic [63:0]      mtime
);
  import s_map::*;
  logic is_rom, is_clint, is_plic, is_uart, is_gpu, uart_irq;
  logic [63:0] rom_data, clint_data, plic_data, uart_data;
  logic [SOURCES-1:1] irq;
  assign is_rom   = req_valid && in_region(req_addr, ROM_BASE, ROM_SIZE);
  assign is_clint = req_valid && in_region(req_addr, CLINT_BASE, CLINT_SIZE);
  assign is_plic  = req_valid && in_region(req_addr, PLIC_BASE, PLIC_SIZE);
  assign is_gpu   = req_valid && in_region(req_addr, GPU_BASE, GPU_SIZE) && req_addr[11:6] == '0;
  assign is_uart  = req_valid && in_region(req_addr, UART_BASE, UART_SIZE) && req_addr[11:3] == '0;

  s_bootrom #(
      .UART_DIV(UART_DIV), .DTB_ADDR(DTB_ADDR), .DTB_COPY(DTB_COPY)
  ) u_rom (
      .addr(req_addr[12:3]), .data(rom_data)
  );
  rv_clint #(
      .HARTS(HARTS), .TICK(TICK)
  ) u_clint (
      .clk, .rst_n, .we(is_clint && req_we), .addr(req_addr[15:3]), .wdata(req_wdata), .wstrb(req_strb),
      .rdata(clint_data), .mtime, .irq_soft(irq_m_soft), .irq_timer(irq_m_timer)
  );
  always_comb begin
    irq           = ext_irq;
    irq[UART_IRQ] = uart_irq;
    irq[GPU_IRQ]  = gpu_irq;
  end
  s_plic #(
      .SOURCES(SOURCES), .HARTS(HARTS)
  ) u_plic (
      .clk, .rst_n, .irq, .valid(is_plic), .we(req_we), .addr(req_addr[21:3]), .wdata(req_wdata), .strb(req_strb),
      .rdata(plic_data), .m_ext(irq_m_ext), .s_ext(irq_s_ext)
  );
  s_uart u_uart (
      .clk, .rst_n, .valid(is_uart), .we(req_we), .wdata(req_wdata), .strb(req_strb), .rdata(uart_data),
      .rx(uart_rx), .tx(uart_tx), .irq(uart_irq)
  );

  assign gpu_we    = is_gpu && req_we;
  assign gpu_addr  = {req_addr[5:3], req_strb[3:0] == '0};
  assign gpu_wdata = gpu_addr[0] ? req_wdata[63:32] : req_wdata[31:0];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) rsp_valid <= 1'b0;
    else rsp_valid <= req_valid;
  end
  always_ff @(posedge clk)
    rsp_rdata <= is_rom ? rom_data : is_clint ? clint_data : is_plic ? plic_data : is_uart ? uart_data
               : is_gpu ? {2{gpu_rdata}} : '0;
endmodule
