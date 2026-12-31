// Where the devices are: as in the virt machine of QEMU, so that its firmware and
// systems find them.
//
//   0x0001_0000  boot ROM   64 KiB, the content repeats after 8 KiB
//   0x0200_0000  CLINT      64 KiB
//   0x0c00_0000  PLIC       4 MiB
//   0x1000_0000  serial     4 KiB, interrupt 10
//   0x1800_0000  GPU        4 KiB, interrupt 9; QEMU has nothing here
//   0x8000_0000  memory
package s_map;
  import rv_pkg::*;
  localparam logic [63:0] ROM_BASE   = 64'h0001_0000, ROM_SIZE   = 64'h1_0000;
  localparam logic [63:0] CLINT_BASE = 64'h0200_0000, CLINT_SIZE = 64'h1_0000;
  localparam logic [63:0] PLIC_BASE  = 64'h0c00_0000, PLIC_SIZE  = 64'h40_0000;
  localparam logic [63:0] UART_BASE  = 64'h1000_0000, UART_SIZE  = 64'h1000;
  localparam logic [63:0] GPU_BASE   = 64'h1800_0000, GPU_SIZE   = 64'h1000;
  localparam regions_t DEV_BASE = {ROM_BASE, CLINT_BASE, PLIC_BASE, UART_BASE, GPU_BASE};
  localparam regions_t DEV_SIZE = {ROM_SIZE, CLINT_SIZE, PLIC_SIZE, UART_SIZE, GPU_SIZE};
  localparam int unsigned UART_IRQ = 10;
  localparam int unsigned GPU_IRQ  = 9;
endpackage
