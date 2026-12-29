// The GPU: a core and the registers for the host.
//
// The host writes the address of the code, an argument and the number of
// threads, then starts them. Threads get the numbers 0 to COUNT-1 and run in
// groups of LANES, as warps become free. The caches are emptied at every start,
// so the threads see what the host wrote before. When `busy` falls, all results
// are in the memory.
//
//   word 0  write: start, unless busy    read: bit 0 busy, bits 3:1 first fault
//        1  PC      2  ARG      3  COUNT
//        4  cycles of the last run        5  instructions, counted once per warp
//        6  instructions, counted once per thread
//        7  PC of the first fault         8  thread of the first fault
//        9  size: engines, warps, lanes, one byte each from the bottom
module g_top
  import g_pkg::*;
#(
    parameter int unsigned ENGINES = 4,
    parameter int unsigned WARPS = 8,
    parameter int unsigned LANES = 8,
    parameter int unsigned DCACHE_WAYS = 8,
    localparam int unsigned WarpW = $clog2(WARPS)
) (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        h_we,
    input  logic [3:0]  h_addr,
    input  logic [31:0] h_wdata,
    output logic [31:0] h_rdata,
    output logic        busy,

    output logic        m_req_valid,
    input  logic        m_req_ready,
    output logic        m_req_we,
    output logic [63:0] m_req_addr,
    output logic [63:0] m_req_wdata,
    output logic [ 7:0] m_req_wstrb,
    input  logic        m_rsp_valid,
    input  logic [63:0] m_rsp_rdata,

    output logic [ENGINES-1:0]                  trace_valid,
    output logic [ENGINES-1:0][WarpW-1:0]       trace_warp,
    output logic [ENGINES-1:0][31:0]            trace_gid,
    output logic [ENGINES-1:0][31:0]            trace_pc,
    output logic [ENGINES-1:0][LANES-1:0]       trace_mask,
    output logic [ENGINES-1:0][LANES-1:0]       trace_fault,
    output logic [ENGINES-1:0][LANES-1:0]       trace_mem,
    output logic [ENGINES-1:0][LANES-1:0]       trace_wr,
    output logic [ENGINES-1:0][WarpW-1:0]       trace_wr_warp,
    output logic [ENGINES-1:0][5:0]             trace_wr_rd,
    output logic [ENGINES-1:0][LANES-1:0][31:0] trace_wr_data
);
  logic start, idle, disp_valid, disp_ready;
  logic [31:0] pc, arg, count, cycles, instrs, thread_instrs, fault_pc, first_pc, fault_gid, first_gid;
  logic [31:0] next, left, warps_now, threads_now;
  logic [LANES-1:0] disp_mask;
  fault_e fault, first_fault;

  assign start      = h_we && h_addr == 4'd0 && !busy;
  assign disp_valid = busy && left != '0;
  always_comb begin
    for (int l = 0; l < LANES; l++) disp_mask[l] = 32'(l) < left;
    warps_now   = '0;
    threads_now = '0;
    for (int e = 0; e < ENGINES; e++) begin
      warps_now = warps_now + 32'(trace_valid[e]);
      for (int l = 0; l < LANES; l++) threads_now = threads_now + 32'(trace_valid[e] && trace_mask[e][l]);
    end
    case (h_addr)
      4'd0:    h_rdata = {28'b0, first_fault, busy};
      4'd1:    h_rdata = pc;
      4'd2:    h_rdata = arg;
      4'd3:    h_rdata = count;
      4'd4:    h_rdata = cycles;
      4'd5:    h_rdata = instrs;
      4'd6:    h_rdata = thread_instrs;
      4'd7:    h_rdata = first_pc;
      4'd8:    h_rdata = first_gid;
      4'd9:    h_rdata = {8'b0, 8'(LANES), 8'(WARPS), 8'(ENGINES)};
      default: h_rdata = '0;
    endcase
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      busy          <= 1'b0;
      pc            <= '0;
      arg           <= '0;
      count         <= '0;
      next          <= '0;
      left          <= '0;
      cycles        <= '0;
      instrs        <= '0;
      thread_instrs <= '0;
      first_fault   <= FAULT_NONE;
      first_pc      <= '0;
      first_gid     <= '0;
    end else if (start) begin
      busy          <= 1'b1;
      next          <= '0;
      left          <= count;
      cycles        <= '0;
      instrs        <= '0;
      thread_instrs <= '0;
      first_fault   <= FAULT_NONE;
    end else if (busy) begin
      cycles        <= cycles + 1'b1;
      instrs        <= instrs + warps_now;
      thread_instrs <= thread_instrs + threads_now;
      if (disp_valid && disp_ready) begin
        next <= next + 32'(LANES);
        left <= left > 32'(LANES) ? left - 32'(LANES) : '0;
      end
      if (fault != FAULT_NONE && first_fault == FAULT_NONE) begin
        first_fault <= fault;
        first_pc    <= fault_pc;
        first_gid   <= fault_gid;
      end
      if (left == '0 && idle) busy <= 1'b0;
    end else if (h_we) begin
      case (h_addr)
        4'd1:    pc <= h_wdata;
        4'd2:    arg <= h_wdata;
        4'd3:    count <= h_wdata;
        default: ;
      endcase
    end
  end

  g_core #(
      .ENGINES(ENGINES), .WARPS(WARPS), .LANES(LANES), .DCACHE_WAYS(DCACHE_WAYS)
  ) u_core (
      .clk, .rst_n, .clear(start),
      .start_valid(disp_valid), .start_ready(disp_ready), .start_pc(pc), .start_gid(next),
      .start_mask(disp_mask), .arg, .count, .idle, .fault, .fault_pc, .fault_gid,
      .m_req_valid, .m_req_ready, .m_req_we, .m_req_addr, .m_req_wdata, .m_req_wstrb, .m_rsp_valid, .m_rsp_rdata,
      .trace_valid, .trace_warp, .trace_gid, .trace_pc, .trace_mask, .trace_fault, .trace_mem,
      .trace_wr, .trace_wr_warp, .trace_wr_rd, .trace_wr_data
  );
endmodule
