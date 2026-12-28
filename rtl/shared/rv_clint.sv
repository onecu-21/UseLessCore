// Core-local interruptor for one hart, with the usual register map:
//   0x0000 msip   0x4000 mtimecmp   0xbff8 mtime
// Requests are single-cycle; read data is combinational.
module rv_clint #(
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
    output logic        irq_soft,
    output logic        irq_timer
);
  localparam logic [15:3] MSIP     = 13'(16'h0000 >> 3);
  localparam logic [15:3] MTIMECMP = 13'(16'h4000 >> 3);
  localparam logic [15:3] MTIME    = 13'(16'hbff8 >> 3);

  logic msip;
  logic [63:0] mtimecmp;
  logic [31:0] tick;

  function automatic logic [63:0] merge(input logic [63:0] old, input logic [63:0] data,
                                        input logic [7:0] strb);
    for (int b = 0; b < 8; b++) merge[8*b+:8] = strb[b] ? data[8*b+:8] : old[8*b+:8];
  endfunction

  always_comb begin
    case (addr)
      MSIP:     rdata = {63'b0, msip};
      MTIMECMP: rdata = mtimecmp;
      MTIME:    rdata = mtime;
      default:  rdata = '0;
    endcase
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      msip      <= 1'b0;
      mtimecmp  <= '1;
      mtime     <= '0;
      tick      <= '0;
      irq_timer <= 1'b0;
    end else begin
      irq_timer <= mtime >= mtimecmp;
      tick      <= tick == 32'(TICK - 1) ? '0 : tick + 32'd1;
      if (tick == 32'(TICK - 1)) mtime <= mtime + 64'd1;
      if (we && addr == MSIP && wstrb[0]) msip <= wdata[0];
      if (we && addr == MTIMECMP) mtimecmp <= merge(mtimecmp, wdata, wstrb);
      if (we && addr == MTIME) mtime <= merge(mtime, wdata, wstrb);
    end
  end
  assign irq_soft = msip;
endmodule
