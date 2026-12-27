// Generic RAM with one synchronous read port and one write port. A read of the
// address being written returns the old data. In a chip this maps to a macro.
module rv_ram #(
    parameter int unsigned DEPTH = 512,
    parameter int unsigned WIDTH = 64,
    parameter int unsigned WE_W  = 1  // write enables, each covering WIDTH/WE_W bits
) (
    input  logic                     clk,
    input  logic                     re,
    input  logic [$clog2(DEPTH)-1:0] raddr,
    output logic [        WIDTH-1:0] rdata,
    input  logic [         WE_W-1:0] we,
    input  logic [$clog2(DEPTH)-1:0] waddr,
    input  logic [        WIDTH-1:0] wdata
);
  localparam int unsigned ChunkW = WIDTH / WE_W;
  logic [WIDTH-1:0] mem[DEPTH];

  always_ff @(posedge clk) begin
    if (re) rdata <= mem[raddr];
    for (int i = 0; i < WE_W; i++)
      if (we[i]) mem[waddr][i*ChunkW+:ChunkW] <= wdata[i*ChunkW+:ChunkW];
  end
endmodule
