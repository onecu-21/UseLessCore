// Simulation memory shared by all testbenches: one 64-bit valid/ready port.
//
// A request is accepted when req_valid && req_ready. Every accepted request,
// read or write, gets exactly one response LATENCY cycles later. Requests must
// be naturally aligned to 8 bytes; req_wstrb selects the bytes to write.
// Accesses outside the memory return rsp_err instead of data.
module rv_mem #(
    parameter logic [63:0] BASE       = 64'h8000_0000,
    parameter int unsigned SIZE_WORDS = 1 << 18,  // 2 MiB
    parameter int unsigned LATENCY    = 1,
    parameter int unsigned STALL      = 0  // refuse requests at random, in bursts
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        req_valid,
    output logic        req_ready,
    input  logic        req_we,
    input  logic [63:0] req_addr,
    input  logic [63:0] req_wdata,
    input  logic [ 7:0] req_wstrb,
    output logic        rsp_valid,
    output logic [63:0] rsp_rdata,
    output logic        rsp_err
);
  localparam int unsigned IdxW = $clog2(SIZE_WORDS);

  // The C++ side loads programs directly into this array before reset ends.
  logic [63:0] mem[SIZE_WORDS]  /* verilator public_flat_rw */;

  typedef struct packed {
    logic        valid;
    logic        err;
    logic [63:0] rdata;
  } rsp_t;
  rsp_t pipe[LATENCY];

  logic [63:0] offset;
  logic [IdxW-1:0] idx;
  logic in_range, fire;

  assign offset    = req_addr - BASE;
  assign idx       = offset[3+:IdxW];
  assign in_range  = offset < 64'(SIZE_WORDS) * 64'd8;

  // Pseudo-random, so that runs are repeatable. Ready about half of the time.
  logic [31:0] lfsr;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) lfsr <= 32'h1;
    else lfsr <= {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
  end
  assign req_ready = rst_n && !(STALL != 0 && (lfsr[2:0] == '0 || lfsr[12:11] == '0 || lfsr[20]));
  assign fire      = req_valid && req_ready;

  always_ff @(posedge clk) begin
    if (fire && req_we && in_range) begin
      for (int b = 0; b < 8; b++) if (req_wstrb[b]) mem[idx][8*b+:8] <= req_wdata[8*b+:8];
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int i = 0; i < int'(LATENCY); i++) pipe[i] <= '0;
    end else begin
      pipe[0] <= '{valid: fire, err: fire && !in_range, rdata: in_range ? mem[idx] : '0};
      for (int i = 1; i < int'(LATENCY); i++) pipe[i] <= pipe[i-1];
    end
  end

  assign rsp_valid = pipe[LATENCY-1].valid;
  assign rsp_err   = pipe[LATENCY-1].err;
  assign rsp_rdata = pipe[LATENCY-1].rdata;

`ifndef SYNTHESIS
  assert property (@(posedge clk) fire |-> req_addr[2:0] == '0)
  else $error("unaligned memory request %h", req_addr);
`endif
endmodule
