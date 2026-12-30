// Core-local interruptor, with the usual register map:
//   0x0000 msip, 4 bytes for each hart   0x4000 mtimecmp, 8 bytes   0xbff8 mtime
// Requests are single-cycle; read data is combinational.
module rv_clint #(
    parameter int unsigned HARTS = 1,
    parameter int unsigned TICK = 1  // clock cycles per mtime step
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        we,
    input  logic [15:3] addr,
    input  logic [63:0] wdata,
    input  logic [ 7:0] wstrb,
    output logic [63:0] rdata,
    output logic [63:0] mtime,
    output logic [HARTS-1:0] irq_soft,
    output logic [HARTS-1:0] irq_timer
);
  localparam logic [15:3] MSIP     = 13'(16'h0000 >> 3);
  localparam logic [15:3] MTIMECMP = 13'(16'h4000 >> 3);
  localparam logic [15:3] MTIME    = 13'(16'hbff8 >> 3);

  logic [HARTS-1:0] msip;
  logic [HARTS-1:0][63:0] mtimecmp;
  logic [31:0] tick;

  function automatic logic [63:0] merge(input logic [63:0] old, input logic [63:0] data,
                                        input logic [7:0] strb);
    for (int b = 0; b < 8; b++) merge[8*b+:8] = strb[b] ? data[8*b+:8] : old[8*b+:8];
  endfunction

  always_comb begin
    rdata = addr == MTIME ? mtime : '0;
    for (int h = 0; h < HARTS; h++) begin
      if (addr == MSIP + 13'(h / 2)) rdata[32*(h%2)] = msip[h];
      if (addr == MTIMECMP + 13'(h)) rdata = mtimecmp[h];
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      msip      <= '0;
      mtimecmp  <= '1;
      mtime     <= '0;
      tick      <= '0;
      irq_timer <= '0;
    end else begin
      for (int h = 0; h < HARTS; h++) begin
        irq_timer[h] <= mtime >= mtimecmp[h];
        if (we && addr == MSIP + 13'(h / 2) && wstrb[4*(h%2)]) msip[h] <= wdata[32*(h%2)];
        if (we && addr == MTIMECMP + 13'(h)) mtimecmp[h] <= merge(mtimecmp[h], wdata, wstrb);
      end
      tick      <= tick == 32'(TICK - 1) ? '0 : tick + 32'd1;
      if (tick == 32'(TICK - 1)) mtime <= mtime + 64'd1;
      if (we && addr == MTIME) mtime <= merge(mtime, wdata, wstrb);
    end
  end
  assign irq_soft = msip;
endmodule
