// Testbench of the SoC: the cores with their shared memory, a simulated main memory,
// and a CLINT for all harts.
//
//   +trace=FILE    the completed instructions of hart 0, for comparison with Spike
//   +traces=FILE   those of every hart, in FILE.0, FILE.1 and so on
//   +writes=FILE   every write that takes effect in the L2, in this order:
//                  address, new bytes, strobes
//   +stats         cycles, and instructions of each hart
//   +stats2        also events that say something about the coherence
module tb_top #(
    parameter int unsigned PCORES      = 2,
    parameter int unsigned ECORES      = 4,
    parameter int unsigned BANKS       = 8,
    parameter int unsigned L2_SETS     = 128,
    parameter int unsigned L2_WAYS     = 8,
    parameter int unsigned L3_SETS     = 256,
    parameter int unsigned L3_WAYS     = 16,
    parameter int unsigned MEM_LATENCY = 80,
    parameter int unsigned MEM_STALL   = 0
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [63:0] tohost_addr,
    output logic        tohost_valid,
    output logic [63:0] tohost_data
);
  localparam int unsigned HARTS = PCORES + ECORES;

  logic m_req_valid, m_req_ready, m_req_we, m_rsp_valid, m_rsp_err, p_req_valid, p_req_we, p_rsp_valid;
  logic [63:0] m_req_addr, m_req_wdata, m_rsp_rdata, p_req_addr, p_req_wdata, p_rsp_rdata, clint_rdata, mtime;
  logic [7:0] m_req_wstrb, p_req_wstrb;
  logic [HARTS-1:0] irq_m_soft, irq_m_timer;

  s_soc #(
      .PCORES(PCORES), .ECORES(ECORES), .BANKS(BANKS), .L2_SETS(L2_SETS), .L2_WAYS(L2_WAYS), .L3_SETS(L3_SETS), .L3_WAYS(L3_WAYS)
  ) u_soc (
      .clk, .rst_n, .irq_m_soft, .irq_m_timer, .irq_m_ext('0), .irq_s_ext('0), .mtime,
      .m_req_valid, .m_req_ready, .m_req_we, .m_req_addr, .m_req_wdata, .m_req_wstrb, .m_rsp_valid, .m_rsp_rdata,
      .p_req_valid, .p_req_ready(1'b1), .p_req_we, .p_req_addr, .p_req_wdata, .p_req_wstrb, .p_rsp_valid, .p_rsp_rdata
  );
  rv_mem #(
      .LATENCY(MEM_LATENCY), .STALL(MEM_STALL)
  ) u_mem (
      .clk, .rst_n, .req_valid(m_req_valid), .req_ready(m_req_ready), .req_we(m_req_we), .req_addr(m_req_addr),
      .req_wdata(m_req_wdata), .req_wstrb(m_req_wstrb), .rsp_valid(m_rsp_valid), .rsp_rdata(m_rsp_rdata), .rsp_err(m_rsp_err)
  );
  rv_clint #(
      .HARTS(HARTS)
  ) u_clint (
      .clk, .rst_n, .we(p_req_valid && p_req_we), .addr(p_req_addr[15:3]), .wdata(p_req_wdata),
      .wstrb(p_req_wstrb), .rdata(clint_rdata), .mtime, .irq_soft(irq_m_soft), .irq_timer(irq_m_timer)
  );
  always_ff @(posedge clk) begin
    p_rsp_valid <= rst_n && p_req_valid;
    p_rsp_rdata <= clint_rdata;
  end
  logic unused;
  assign unused = &{1'b0, p_req_addr[2:0]};
  assert property (@(posedge clk) disable iff (!rst_n) !m_rsp_err);
  assert property (@(posedge clk) disable iff (!rst_n) p_req_valid |-> p_req_addr[63:16] == 48'h200);

  // Any hart may end the program or print. It should be only one at a time.
  always_comb begin
    tohost_valid = 1'b0;
    tohost_data  = '0;
    for (int h = 0; h < HARTS; h++)
      if (u_soc.d_req_valid[h] && u_soc.d_req_ready[h] && u_soc.d_req_we[h] && !u_soc.d_req_atomic[h]
          && u_soc.d_req_addr[h] == tohost_addr) begin
        tohost_valid = 1'b1;
        for (int b = 0; b < 8; b++) tohost_data[8*b+:8] = u_soc.d_req_wstrb[h][b] ? u_soc.d_req_wdata[h][8*b+:8] : 8'h00;
      end
  end

  // -------------------------------------------------------------------- traces
  longint cycles = 0;
  longint instrs[HARTS];
  int trace_fd[HARTS];
  int write_fd = 0;
  string path;
  initial begin
    for (int h = 0; h < HARTS; h++) begin
      instrs[h]   = 0;
      trace_fd[h] = 0;
    end
    if ($value$plusargs("traces=%s", path)) for (int h = 0; h < HARTS; h++) trace_fd[h] = $fopen($sformatf("%s.%0d", path, h), "w");
    if ($value$plusargs("trace=%s", path)) trace_fd[0] = $fopen(path, "w");
    if ($value$plusargs("writes=%s", path)) write_fd = $fopen(path, "w");
  end
  always_ff @(posedge clk) cycles <= cycles + 1;

  longint n_probe[HARTS], n_replay[HARTS], n_spoiled[HARTS];
  initial
    for (int h = 0; h < HARTS; h++) begin
      n_probe[h]   = 0;
      n_replay[h]  = 0;
      n_spoiled[h] = 0;
    end

  for (genvar h = 0; h < PCORES; h++) begin : g_p
    always_ff @(posedge clk) begin
      instrs[h] <= instrs[h] + longint'($countones(u_soc.g_p[h].u_core.c_valid));
      for (int i = 0; i < p_pkg::DW; i++)
        if (rst_n && trace_fd[h] != 0 && u_soc.g_p[h].u_core.c_valid[i]) begin
          if (u_soc.g_p[h].u_core.c_we[i])
            $fwrite(trace_fd[h], "%h %s%h %s%0d %h\n", u_soc.g_p[h].u_core.c_ent[i].pc,
                    u_soc.g_p[h].u_core.c_ent[i].rvc ? "c" : "", u_soc.g_p[h].u_core.c_ent[i].instr,
                    u_soc.g_p[h].u_core.c_ent[i].rd_f ? "f" : "x", u_soc.g_p[h].u_core.c_rd[i][4:0],
                    u_soc.g_p[h].u_core.prf[u_soc.g_p[h].u_core.c_pdst[i]]);
          else
            $fwrite(trace_fd[h], "%h %s%h\n", u_soc.g_p[h].u_core.c_ent[i].pc,
                    u_soc.g_p[h].u_core.c_ent[i].rvc ? "c" : "", u_soc.g_p[h].u_core.c_ent[i].instr);
        end
      if (rst_n) begin
        n_probe[h]   <= n_probe[h] + 64'(u_soc.prb_valid[h] && u_soc.prb_ready[h]);
        n_replay[h]  <= n_replay[h] + 64'(u_soc.g_p[h].u_core.replay && u_soc.g_p[h].u_core.exc.cause[0]);
        n_spoiled[h] <= n_spoiled[h] + 64'(u_soc.g_p[h].u_core.u_dcache.p_match != '0);
      end
    end
  end
  for (genvar e = 0; e < ECORES; e++) begin : g_e
    localparam int unsigned H = PCORES + e;
    string line;
    always_ff @(posedge clk) begin
      instrs[H] <= instrs[H] + longint'(u_soc.g_e[e].trace_valid);
      // The line of an instruction that writes a register is complete only later.
      if (rst_n && trace_fd[H] != 0 && u_soc.g_e[e].trace_wr) $fwrite(trace_fd[H], "%s %h\n", line, u_soc.g_e[e].trace_wr_data);
      if (rst_n && trace_fd[H] != 0 && u_soc.g_e[e].trace_valid) begin
        if (u_soc.g_e[e].trace_rd_we)
          line <= $sformatf("%h %s%h %s%0d", u_soc.g_e[e].trace_pc, u_soc.g_e[e].trace_rvc ? "c" : "",
                            u_soc.g_e[e].trace_instr, u_soc.g_e[e].trace_rd_f ? "f" : "x", u_soc.g_e[e].trace_instr[11:7]);
        else
          $fwrite(trace_fd[H], "%h %s%h\n", u_soc.g_e[e].trace_pc, u_soc.g_e[e].trace_rvc ? "c" : "", u_soc.g_e[e].trace_instr);
      end
      if (rst_n) begin
        n_probe[H]   <= n_probe[H] + 64'(u_soc.prb_valid[H] && u_soc.prb_ready[H]);
        n_spoiled[H] <= n_spoiled[H] + 64'(u_soc.g_e[e].u_core.u_dcache.p_mine);
      end
    end
  end

  // Writes in the order in which they take effect. Two banks never have the same address.
  for (genvar b = 0; b < BANKS; b++) begin : g_w
    always_ff @(posedge clk)
      if (rst_n && write_fd != 0 && u_soc.u_l2.g_bank[b].u_l2.s1_valid && u_soc.u_l2.g_bank[b].u_l2.s1_we
          && u_soc.u_l2.g_bank[b].u_l2.s1_go && !u_soc.u_l2.g_bank[b].u_l2.sc_fail)
        $fwrite(write_fd, "%h %h %h\n",
                (40'({u_soc.u_l2.g_bank[b].u_l2.s1_line, 6'b0}) << $clog2(BANKS)) | 40'(b * 64) | 40'({u_soc.u_l2.g_bank[b].u_l2.s1_word, 3'b000}),
                u_soc.u_l2.g_bank[b].u_l2.s1_atomic && !u_soc.u_l2.g_bank[b].u_l2.s1_sc ? u_soc.u_l2.g_bank[b].u_l2.at_new
                                                                                      : u_soc.u_l2.g_bank[b].u_l2.s1_wdata,
                u_soc.u_l2.g_bank[b].u_l2.s1_wstrb);
  end

  final begin
    for (int h = 0; h < HARTS; h++) if (trace_fd[h] != 0) $fclose(trace_fd[h]);
    if (write_fd != 0) $fclose(write_fd);
    if ($test$plusargs("stats")) begin
      $write("cycles %0d instructions", cycles);
      for (int h = 0; h < HARTS; h++) $write(" %0d", instrs[h]);
      $write("\n");
    end
    if ($test$plusargs("stats2"))
      for (int h = 0; h < HARTS; h++)
        $display("hart %0d: %0d probes, %0d for a line on its way, %0d replays", h, n_probe[h], n_spoiled[h], n_replay[h]);
  end
endmodule
