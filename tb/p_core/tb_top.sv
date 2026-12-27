// P-core testbench: core with caches, arbiter and memory. +trace=FILE writes
// one line per completed instruction, in program order, for comparison with
// Spike. +stats prints cycle and instruction counts.
module tb_top #(
    parameter int unsigned MEM_LATENCY = 1,
    parameter int unsigned MEM_STALL   = 0
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [63:0] tohost_addr,
    output logic        tohost_valid,
    output logic [63:0] tohost_data
);
  logic i_req_valid, i_req_ready, i_rsp_valid;
  logic d_req_valid, d_req_ready, d_req_we, d_rsp_valid;
  logic [63:0] i_req_addr, d_req_addr, d_req_wdata;
  logic [7:0] d_req_wstrb;
  logic m_req_valid, m_req_ready, m_req_we, m_rsp_valid, m_rsp_err;
  logic [63:0] m_req_addr, m_req_wdata, m_rsp_rdata;
  logic [7:0] m_req_wstrb;

  p_core u_core (
      .clk, .rst_n,
      .i_req_valid, .i_req_ready, .i_req_addr, .i_rsp_valid, .i_rsp_rdata(m_rsp_rdata),
      .d_req_valid, .d_req_ready, .d_req_we, .d_req_addr, .d_req_wdata, .d_req_wstrb, .d_rsp_valid,
      .d_rsp_rdata(m_rsp_rdata)
  );

  rv_mem_arb u_arb (
      .clk, .rst_n,
      .i_req_valid, .i_req_ready, .i_req_addr, .i_rsp_valid,
      .d_req_valid, .d_req_ready, .d_req_we, .d_req_addr, .d_req_wdata, .d_req_wstrb, .d_rsp_valid,
      .m_req_valid, .m_req_ready, .m_req_we, .m_req_addr, .m_req_wdata, .m_req_wstrb, .m_rsp_valid
  );

  rv_mem #(
      .LATENCY(MEM_LATENCY), .STALL(MEM_STALL)
  ) u_mem (
      .clk, .rst_n,
      .req_valid(m_req_valid), .req_ready(m_req_ready), .req_we(m_req_we), .req_addr(m_req_addr),
      .req_wdata(m_req_wdata), .req_wstrb(m_req_wstrb),
      .rsp_valid(m_rsp_valid), .rsp_rdata(m_rsp_rdata), .rsp_err(m_rsp_err)
  );

  // The core checks addresses itself and must never send a bad one.
  assert property (@(posedge clk) !m_rsp_err);

  assign tohost_valid = m_req_valid && m_req_ready && m_req_we && m_req_addr == tohost_addr;
  always_comb begin
    for (int b = 0; b < 8; b++) tohost_data[8*b+:8] = m_req_wstrb[b] ? m_req_wdata[8*b+:8] : 8'h00;
  end

  int trace_fd = 0;
  longint cycles = 0, instrs = 0;
  string trace_path;
  initial begin
    if ($value$plusargs("trace=%s", trace_path)) trace_fd = $fopen(trace_path, "w");
  end
  always_ff @(posedge clk) begin
    cycles <= cycles + 1;
    instrs <= instrs + longint'(u_core.c_valid[0]) + longint'(u_core.c_valid[1]);
    for (int i = 0; i < 2; i++) begin
      if (trace_fd != 0 && u_core.c_valid[i]) begin
        if (u_core.c_we[i])
          $fwrite(trace_fd, "%h %h %0d %h\n", u_core.c_ent[i].pc, u_core.c_ent[i].instr,
                  u_core.c_rd[i], u_core.prf[u_core.c_pdst[i]]);
        else $fwrite(trace_fd, "%h %h\n", u_core.c_ent[i].pc, u_core.c_ent[i].instr);
      end
    end
  end
  final begin
    if (trace_fd != 0) $fclose(trace_fd);
    if ($test$plusargs("stats")) $display("cycles %0d instructions %0d", cycles, instrs);
  end
endmodule
