// The GPU: one SIMT core, its caches, and the registers for the host.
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
module g_top
  import g_pkg::*;
#(
    parameter int unsigned WARPS = 8,
    parameter int unsigned LANES = 8,
    parameter int unsigned ICACHE_WAYS = 2,  // of 4 KiB
    parameter int unsigned DCACHE_WAYS = 4,
    parameter logic [31:0] MEM_BASE = 32'h8000_0000,
    parameter int unsigned MEM_BITS = 23,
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

    output logic                    trace_valid,
    output logic [WarpW-1:0]        trace_warp,
    output logic [31:0]             trace_gid,
    output logic [31:0]             trace_pc,
    output logic [LANES-1:0]        trace_mask,
    output logic [LANES-1:0]        trace_fault,
    output logic [LANES-1:0]        trace_wr,
    output logic [WarpW-1:0]        trace_wr_warp,
    output logic [4:0]              trace_wr_rd,
    output logic [LANES-1:0][31:0]  trace_wr_data,
    output logic [LANES-1:0]        trace_fwr,
    output logic [WarpW-1:0]        trace_fwr_warp,
    output logic [4:0]              trace_fwr_rd,
    output logic [LANES-1:0][31:0]  trace_fwr_data
);
  // --------------------------------------------------------------------- host
  logic start, idle, wr_idle, disp_valid, disp_ready;
  logic [31:0] pc, arg, count, cycles, instrs, thread_instrs, fault_pc, first_pc, fault_gid, first_gid;
  logic [31:0] next, left, active;
  logic [LANES-1:0] disp_mask;
  fault_e fault, first_fault;

  assign start      = h_we && h_addr == 4'd0 && !busy;
  assign disp_valid = busy && left != '0;
  always_comb begin
    for (int l = 0; l < LANES; l++) disp_mask[l] = 32'(l) < left;
    active = '0;
    for (int l = 0; l < LANES; l++) active = active + 32'(trace_mask[l]);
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
      cycles <= cycles + 1'b1;
      if (disp_valid && disp_ready) begin
        next <= next + 32'(LANES);
        left <= left > 32'(LANES) ? left - 32'(LANES) : '0;
      end
      if (trace_valid) begin
        instrs        <= instrs + 1'b1;
        thread_instrs <= thread_instrs + active;
      end
      if (fault != FAULT_NONE && first_fault == FAULT_NONE) begin
        first_fault <= fault;
        first_pc    <= fault_pc;
        first_gid   <= fault_gid;
      end
      if (left == '0 && idle && wr_idle) busy <= 1'b0;
    end else if (h_we) begin
      case (h_addr)
        4'd1:    pc <= h_wdata;
        4'd2:    arg <= h_wdata;
        4'd3:    count <= h_wdata;
        default: ;
      endcase
    end
  end

  // --------------------------------------------------------------------- core
  logic i_valid, i_ready, i_err, i_rsp, i_rsp_err, d_valid, d_ready, d_we, d_rsp;
  logic [31:0] i_addr, d_addr;
  logic [63:0] i_data, d_wdata;
  logic [7:0] d_wstrb;
  logic [7:0][63:0] d_line;
  g_core #(
      .WARPS(WARPS), .LANES(LANES), .MEM_BASE(MEM_BASE), .MEM_BITS(MEM_BITS)
  ) u_core (
      .clk, .rst_n,
      .start_valid(disp_valid), .start_ready(disp_ready), .start_pc(pc), .start_gid(next),
      .start_mask(disp_mask), .arg, .count, .idle,
      .i_req_valid(i_valid), .i_req_ready(i_ready), .i_req_err(i_err), .i_req_addr(i_addr),
      .i_rsp_valid(i_rsp), .i_rsp_err, .i_rsp_data(i_data),
      .d_req_valid(d_valid), .d_req_ready(d_ready), .d_req_we(d_we), .d_req_addr(d_addr),
      .d_req_wdata(d_wdata), .d_req_wstrb(d_wstrb), .d_rsp_valid(d_rsp), .d_rsp_line(d_line),
      .fault, .fault_pc, .fault_gid,
      .trace_valid, .trace_warp, .trace_gid, .trace_pc, .trace_mask, .trace_fault,
      .trace_wr, .trace_wr_warp, .trace_wr_rd, .trace_wr_data,
      .trace_fwr, .trace_fwr_warp, .trace_fwr_rd, .trace_fwr_data
  );

  // ------------------------------------------------------------------- caches
  logic ic_idle, ic_we, dc_err, ic_m_valid, ic_m_ready, ic_m_rsp, dc_m_valid, dc_m_ready, dc_m_we, dc_m_rsp;
  logic [63:0] ic_m_addr, ic_m_wdata, dc_m_addr, dc_m_wdata;
  logic [7:0] ic_m_wstrb, dc_m_wstrb;
  rv_cache #(
      .WAYS(ICACHE_WAYS)
  ) u_icache (
      .clk, .rst_n, .inval(start), .wr_idle(ic_idle),
      .req_valid(i_valid), .req_ready(i_ready), .req_we(1'b0), .req_unc(1'b0), .req_err(i_err),
      .req_addr({32'b0, i_addr}), .req_wdata('0), .req_wstrb('0),
      .rsp_valid(i_rsp), .rsp_rdata(i_data), .rsp_err(i_rsp_err),
      .m_req_valid(ic_m_valid), .m_req_ready(ic_m_ready), .m_req_we(ic_we), .m_req_addr(ic_m_addr),
      .m_req_wdata(ic_m_wdata), .m_req_wstrb(ic_m_wstrb), .m_rsp_valid(ic_m_rsp), .m_rsp_rdata
  );
  rv_cache #(
      .WAYS(DCACHE_WAYS), .WORDS(8)
  ) u_dcache (
      .clk, .rst_n, .inval(start), .wr_idle,
      .req_valid(d_valid), .req_ready(d_ready), .req_we(d_we), .req_unc(1'b0), .req_err(1'b0),
      .req_addr({32'b0, d_addr}), .req_wdata(d_wdata), .req_wstrb(d_wstrb),
      .rsp_valid(d_rsp), .rsp_rdata(d_line), .rsp_err(dc_err),
      .m_req_valid(dc_m_valid), .m_req_ready(dc_m_ready), .m_req_we(dc_m_we), .m_req_addr(dc_m_addr),
      .m_req_wdata(dc_m_wdata), .m_req_wstrb(dc_m_wstrb), .m_rsp_valid(dc_m_rsp), .m_rsp_rdata
  );
  logic w_ready, w_rsp;
  rv_mem_arb u_arb (
      .clk, .rst_n,
      .i_req_valid(ic_m_valid), .i_req_ready(ic_m_ready), .i_req_addr(ic_m_addr), .i_rsp_valid(ic_m_rsp),
      .d_req_valid(dc_m_valid), .d_req_ready(dc_m_ready), .d_req_we(dc_m_we), .d_req_addr(dc_m_addr),
      .d_req_wdata(dc_m_wdata), .d_req_wstrb(dc_m_wstrb), .d_rsp_valid(dc_m_rsp),
      .w_req_valid(1'b0), .w_req_ready(w_ready), .w_req_addr('0), .w_rsp_valid(w_rsp),
      .m_req_valid, .m_req_ready, .m_req_we, .m_req_addr, .m_req_wdata, .m_req_wstrb, .m_rsp_valid
  );

  logic unused;
  assign unused = &{1'b0, ic_idle, ic_we, ic_m_wdata, ic_m_wstrb, dc_err, w_ready, w_rsp};
endmodule
