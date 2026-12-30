// The GPU: cores and the registers for the host.
//
// The host writes the address of the code, an argument and the number of
// threads, then starts them. Threads get the numbers 0 to COUNT-1 and run in
// groups of LANES, as warps become free. The caches are emptied at every start,
// so the threads see what the host wrote before. When `busy` falls, all results
// are in the memory.
//
// Each core has a memory port of its own. Threads go to the cores in blocks of
// CHUNK: a core that has started all of its block gets the next one. Neighbours
// often work on neighbouring data, so they should share a cache. If there are too few
// threads to give every core such a block, the blocks are smaller.
//
//   word 0  write: start, unless busy    read: bit 0 busy, bits 3:1 first fault
//        1  PC      2  ARG      3  COUNT
//        4  cycles of the last run        5  instructions, counted once per warp
//        6  instructions, counted once per thread
//        7  PC of the first fault         8  thread of the first fault
//        9  size: engines, warps, lanes, cores, one byte each from the bottom
//       10  bit 0: interrupt when a run ends; bit 1: a run has ended, write 1 to clear
//       11  the cores that get threads, one bit each; not 0. After a reset all of them
module g_top
  import g_pkg::*;
#(
    parameter int unsigned CORES = 1,
    parameter int unsigned ENGINES = 4,  // of each core
    parameter int unsigned WARPS = 8,
    parameter int unsigned LANES = 8,
    parameter int unsigned DCACHE_WAYS = 8,
    parameter int unsigned CHUNK = 64,   // threads, LANES times a power of two
    parameter logic [31:0] MEM_BASE = 32'h8000_0000,
    parameter int unsigned MEM_BITS = 23,  // everything else is a fault
    localparam int unsigned WarpW = $clog2(WARPS),
    localparam int unsigned VES   = CORES * ENGINES
) (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        h_we,
    input  logic [3:0]  h_addr,
    input  logic [31:0] h_wdata,
    output logic [31:0] h_rdata,
    output logic        busy,
    output logic        irq,

    output logic [CORES-1:0]       m_req_valid,
    input  logic [CORES-1:0]       m_req_ready,
    output logic [CORES-1:0]       m_req_we,
    output logic [CORES-1:0][63:0] m_req_addr,
    output logic [CORES-1:0][63:0] m_req_wdata,
    output logic [CORES-1:0][ 7:0] m_req_wstrb,
    input  logic [CORES-1:0]       m_rsp_valid,
    input  logic [CORES-1:0][63:0] m_rsp_rdata,

    output logic [VES-1:0]                  trace_valid,
    output logic [VES-1:0][WarpW-1:0]       trace_warp,
    output logic [VES-1:0][31:0]            trace_gid,
    output logic [VES-1:0][31:0]            trace_pc,
    output logic [VES-1:0][LANES-1:0]       trace_mask,
    output logic [VES-1:0][LANES-1:0]       trace_fault,
    output logic [VES-1:0][LANES-1:0]       trace_mem,
    output logic [VES-1:0][LANES-1:0]       trace_wr,
    output logic [VES-1:0][WarpW-1:0]       trace_wr_warp,
    output logic [VES-1:0][5:0]             trace_wr_rd,
    output logic [VES-1:0][LANES-1:0][31:0] trace_wr_data
);
  localparam int unsigned CW = CORES > 1 ? $clog2(CORES) : 1;

  logic start;
  logic [31:0] pc, arg, count, cycles, instrs, thread_instrs, first_pc, first_gid;
  fault_e first_fault;
  logic irq_on, ended;
  logic [CORES-1:0] enable;
  assign start = h_we && h_addr == 4'd0 && !busy;
  assign irq   = irq_on && ended;

  // ---------------------------------------------------------- blocks of threads
  // One core gets a block in each cycle; the cores take turns.
  logic [31:0] next, left;  // threads that no core has yet
  logic [31:0] block, fitting;
  logic [CORES-1:0] want, working;
  logic [CW-1:0] last, chosen;
  logic give;
  always_comb begin
    chosen = '0;
    for (int c = CORES - 1; c >= 0; c--) if (want[c]) chosen = CW'(c);
    for (int c = CORES - 1; c >= 0; c--) if (want[c] && CW'(c) > last) chosen = CW'(c);
  end
  always_comb begin
    fitting = 32'(LANES);
    for (int unsigned n = 2 * LANES; n <= CHUNK; n = 2 * n) if (count >= 32'(n * CORES)) fitting = 32'(n);
  end
  assign give = busy && left != '0 && want != '0;

  // -------------------------------------------------------------------- cores
  // What the cores report waits in a register, for they are far apart.
  localparam int unsigned IW = $clog2(ENGINES + 1);
  localparam int unsigned TW = $clog2(ENGINES * LANES + 1);
  logic [CORES-1:0][IW-1:0] warps_q;
  logic [CORES-1:0][TW-1:0] threads_q;
  fault_e [CORES-1:0] fault_q;
  logic [CORES-1:0][31:0] fault_pc_q, fault_gid_q;

  for (genvar c = 0; c < CORES; c++) begin : g_c
    logic [31:0] c_next, c_left, fault_pc, fault_gid;
    logic [LANES-1:0] mask;
    logic ready, take, idle, mine;
    logic [IW-1:0] warps_now;
    logic [TW-1:0] threads_now;
    fault_e fault;
    assign take    = c_left != '0 && ready;
    assign want[c] = enable[c] && (c_left == '0 || (take && c_left <= 32'(LANES)));
    assign mine    = give && chosen == CW'(c);
    always_comb begin
      for (int l = 0; l < LANES; l++) mask[l] = 32'(l) < c_left;
      warps_now   = '0;
      threads_now = '0;
      for (int e = 0; e < ENGINES; e++) begin
        warps_now = warps_now + IW'(trace_valid[c*ENGINES+e]);
        for (int l = 0; l < LANES; l++)
          threads_now = threads_now + TW'(trace_valid[c*ENGINES+e] && trace_mask[c*ENGINES+e][l]);
      end
    end
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        c_left       <= '0;
        working[c]   <= 1'b0;
        warps_q[c]   <= '0;
        threads_q[c] <= '0;
        fault_q[c]   <= FAULT_NONE;
      end else begin
        if (mine) c_left <= left < block ? left : block;
        else if (take) c_left <= c_left > 32'(LANES) ? c_left - 32'(LANES) : '0;
        working[c]   <= mine || c_left != '0 || !idle;
        warps_q[c]   <= warps_now;
        threads_q[c] <= threads_now;
        fault_q[c]   <= fault;
      end
    end
    always_ff @(posedge clk) begin
      if (mine) c_next <= next;
      else if (take) c_next <= c_next + 32'(LANES);
      fault_pc_q[c]  <= fault_pc;
      fault_gid_q[c] <= fault_gid;
    end

    g_core #(
        .ENGINES(ENGINES), .WARPS(WARPS), .LANES(LANES), .DCACHE_WAYS(DCACHE_WAYS), .MEM_BASE(MEM_BASE), .MEM_BITS(MEM_BITS)
    ) u_core (
        .clk, .rst_n, .clear(start), .hart_base(32'(c * ENGINES * WARPS * LANES)),
        .start_valid(c_left != '0), .start_ready(ready), .start_pc(pc), .start_gid(c_next),
        .start_mask(mask), .arg, .count, .idle, .fault, .fault_pc, .fault_gid,
        .m_req_valid(m_req_valid[c]), .m_req_ready(m_req_ready[c]), .m_req_we(m_req_we[c]), .m_req_addr(m_req_addr[c]),
        .m_req_wdata(m_req_wdata[c]), .m_req_wstrb(m_req_wstrb[c]), .m_rsp_valid(m_rsp_valid[c]), .m_rsp_rdata(m_rsp_rdata[c]),
        .trace_valid(trace_valid[c*ENGINES+:ENGINES]), .trace_warp(trace_warp[c*ENGINES+:ENGINES]),
        .trace_gid(trace_gid[c*ENGINES+:ENGINES]), .trace_pc(trace_pc[c*ENGINES+:ENGINES]),
        .trace_mask(trace_mask[c*ENGINES+:ENGINES]), .trace_fault(trace_fault[c*ENGINES+:ENGINES]),
        .trace_mem(trace_mem[c*ENGINES+:ENGINES]), .trace_wr(trace_wr[c*ENGINES+:ENGINES]),
        .trace_wr_warp(trace_wr_warp[c*ENGINES+:ENGINES]), .trace_wr_rd(trace_wr_rd[c*ENGINES+:ENGINES]),
        .trace_wr_data(trace_wr_data[c*ENGINES+:ENGINES])
    );
  end

  // ---------------------------------------------------------------- registers
  logic [31:0] warps_all, threads_all;
  logic any_fault;
  logic [CW-1:0] fault_c;  // if several cores have a fault in the same cycle, the first one counts
  always_comb begin
    warps_all   = '0;
    threads_all = '0;
    any_fault   = 1'b0;
    fault_c     = '0;
    for (int c = CORES - 1; c >= 0; c--) begin
      warps_all   = warps_all + 32'(warps_q[c]);
      threads_all = threads_all + 32'(threads_q[c]);
      if (fault_q[c] != FAULT_NONE) begin
        any_fault = 1'b1;
        fault_c   = CW'(c);
      end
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
      4'd9:    h_rdata = {8'(CORES), 8'(LANES), 8'(WARPS), 8'(ENGINES)};
      4'd10:   h_rdata = {30'b0, ended, irq_on};
      4'd11:   h_rdata = 32'(enable);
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
      block         <= '0;
      last          <= '0;
      cycles        <= '0;
      instrs        <= '0;
      thread_instrs <= '0;
      first_fault   <= FAULT_NONE;
      first_pc      <= '0;
      first_gid     <= '0;
      irq_on        <= 1'b0;
      enable        <= '1;
      ended         <= 1'b0;
    end else begin
      if (h_we && h_addr == 4'd10) begin
        irq_on <= h_wdata[0];
        if (h_wdata[1]) ended <= 1'b0;
      end
      if (start) begin
        busy          <= 1'b1;
        next          <= '0;
        left          <= count;
        block         <= fitting;
        cycles        <= '0;
        instrs        <= '0;
        thread_instrs <= '0;
        first_fault   <= FAULT_NONE;
      end else if (busy) begin
        cycles        <= cycles + 1'b1;
        instrs        <= instrs + warps_all;
        thread_instrs <= thread_instrs + threads_all;
        if (give) begin
          next <= next + block;
          left <= left > block ? left - block : '0;
          last <= chosen;
        end
        if (any_fault && first_fault == FAULT_NONE) begin
          first_fault <= fault_q[fault_c];
          first_pc    <= fault_pc_q[fault_c];
          first_gid   <= fault_gid_q[fault_c];
        end
        if (left == '0 && working == '0) begin
          busy  <= 1'b0;
          ended <= 1'b1;
        end
      end else if (h_we) begin
        case (h_addr)
          4'd1:    pc <= h_wdata;
          4'd2:    arg <= h_wdata;
          4'd3:    count <= h_wdata;
          4'd11:   if (h_wdata[CORES-1:0] != '0) enable <= h_wdata[CORES-1:0];
          default: ;
        endcase
      end
    end
  end

  assert property (@(posedge clk) disable iff (!rst_n) start |-> working == '0);
endmodule
