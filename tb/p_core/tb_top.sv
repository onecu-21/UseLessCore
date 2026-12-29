// P-core testbench. +trace=FILE writes one line per completed instruction, in
// program order, for comparison with Spike, and with +irq a line "I" where an
// interrupt is taken. +stats prints cycle and instruction counts.
module tb_top #(
    parameter int unsigned MEM_LATENCY = 1,
    parameter int unsigned MEM_STALL   = 0,
    parameter int unsigned L2_SETS     = 0,
    parameter int unsigned L2_WAYS     = 8,
    parameter int unsigned L3_SETS     = 0,
    parameter int unsigned L3_WAYS     = 16
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [63:0] tohost_addr,
    output logic        tohost_valid,
    output logic [63:0] tohost_data
);
  logic i_req_valid, i_req_ready, i_rsp_valid, w_req_valid, w_req_ready, w_rsp_valid;
  logic d_req_valid, d_req_ready, d_req_we, d_rsp_valid;
  logic [63:0] i_req_addr, w_req_addr, d_req_addr, d_req_wdata, rsp_rdata, mtime;
  logic [7:0] d_req_wstrb;
  logic d_req_atomic, d_req_track, prb_ready;
  logic [4:0] d_req_funct5;
  logic unused;
  assign unused = &{1'b0, d_req_track, prb_ready};
  logic irq_m_soft, irq_m_timer, irq_m_ext, irq_s_ext, irq_random, intr_taken;
  logic [3:0] intr_cause;

  rv_platform #(
      .MEM_LATENCY(MEM_LATENCY), .MEM_STALL(MEM_STALL),
      .L2_SETS(L2_SETS), .L2_WAYS(L2_WAYS), .L3_SETS(L3_SETS), .L3_WAYS(L3_WAYS)
  ) u_platform (
      .clk, .rst_n,
      .i_req_valid, .i_req_ready, .i_req_addr, .i_rsp_valid,
      .w_req_valid, .w_req_ready, .w_req_addr, .w_rsp_valid,
      .d_req_valid, .d_req_ready, .d_req_we, .d_req_addr, .d_req_wdata, .d_req_wstrb, .d_rsp_valid,
      .d_req_atomic, .d_req_funct5,
      .rsp_rdata, .irq_m_soft, .irq_m_timer, .irq_m_ext, .irq_s_ext, .mtime,
      .irq_random, .intr_taken, .intr_cause, .tohost_addr, .tohost_valid, .tohost_data
  );

  p_core u_core (
      .clk, .rst_n, .hart_id('0), .irq_m_soft, .irq_m_timer, .irq_m_ext, .irq_s_ext, .mtime,
      .i_req_valid, .i_req_ready, .i_req_addr, .i_rsp_valid, .i_rsp_rdata(rsp_rdata),
      .w_req_valid, .w_req_ready, .w_req_addr, .w_rsp_valid, .w_rsp_rdata(rsp_rdata),
      .d_req_valid, .d_req_ready, .d_req_we, .d_req_addr, .d_req_wdata, .d_req_wstrb, .d_rsp_valid,
      .d_req_atomic, .d_req_funct5, .d_req_track, .prb_valid(1'b0), .prb_ready, .prb_line('0),
      .d_rsp_rdata(rsp_rdata)
  );
  assign intr_taken = u_core.trap && u_core.exc.intr;
  assign intr_cause = u_core.exc.cause;

  int trace_fd = 0;
  longint cycles = 0, instrs = 0;
  string trace_path;
  initial begin
    if ($value$plusargs("trace=%s", trace_path)) trace_fd = $fopen(trace_path, "w");
  end
  always_ff @(posedge clk) begin
    cycles <= cycles + 1;
    instrs <= instrs + longint'($countones(u_core.c_valid));
    if (rst_n && trace_fd != 0 && irq_random && intr_taken) $fwrite(trace_fd, "I\n");
    for (int i = 0; i < p_pkg::DW; i++) begin
      if (rst_n && trace_fd != 0 && u_core.c_valid[i]) begin
        if (u_core.c_we[i])
          $fwrite(trace_fd, "%h %s%h %s%0d %h\n", u_core.c_ent[i].pc,
                  u_core.c_ent[i].rvc ? "c" : "", u_core.c_ent[i].instr,
                  u_core.c_ent[i].rd_f ? "f" : "x", u_core.c_rd[i][4:0], u_core.prf[u_core.c_pdst[i]]);
        else
          $fwrite(trace_fd, "%h %s%h\n", u_core.c_ent[i].pc, u_core.c_ent[i].rvc ? "c" : "",
                  u_core.c_ent[i].instr);
      end
    end
  end
  final begin
    if (trace_fd != 0) $fclose(trace_fd);
    if ($test$plusargs("stats")) $display("cycles %0d instructions %0d", cycles, instrs);
  end
endmodule
