// P-core testbench: core with caches, arbiter, memory and a CLINT for timer
// and software interrupts. +irq=SEED also raises external interrupts at random
// times; each line falls when its interrupt is taken. +trace=FILE writes
// one line per completed instruction, in program order, for comparison with
// Spike, and with +irq a line "I" where an interrupt is taken. +stats prints
// cycle and instruction counts.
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
  logic w_req_valid, w_req_ready, w_rsp_valid;
  logic [63:0] w_req_addr;
  logic i_req_valid, i_req_ready, i_rsp_valid;
  logic d_req_valid, d_req_ready, d_req_we, d_rsp_valid;
  logic [63:0] i_req_addr, d_req_addr, d_req_wdata;
  logic [7:0] d_req_wstrb;
  logic m_req_valid, m_req_ready, m_req_we, m_rsp_valid, m_rsp_err;
  logic [63:0] m_req_addr, m_req_wdata, m_rsp_rdata;
  logic [7:0] m_req_wstrb;

  logic clint_sel, irq_soft, irq_timer, irq_m_ext, irq_s_ext;
  logic [63:0] mtime, clint_rdata, mem_rdata;
  logic [MEM_LATENCY-1:0] clint_pipe;
  logic [MEM_LATENCY-1:0][63:0] clint_data;

  p_core u_core (
      .clk, .rst_n,
      .w_req_valid, .w_req_ready, .w_req_addr, .w_rsp_valid, .w_rsp_rdata(m_rsp_rdata),
      .irq_m_soft(irq_soft), .irq_m_timer(irq_timer), .irq_m_ext, .irq_s_ext, .mtime,
      .i_req_valid, .i_req_ready, .i_req_addr, .i_rsp_valid, .i_rsp_rdata(m_rsp_rdata),
      .d_req_valid, .d_req_ready, .d_req_we, .d_req_addr, .d_req_wdata, .d_req_wstrb, .d_rsp_valid,
      .d_rsp_rdata(m_rsp_rdata)
  );

  rv_mem_arb u_arb (
      .clk, .rst_n,
      .i_req_valid, .i_req_ready, .i_req_addr, .i_rsp_valid,
      .d_req_valid, .d_req_ready, .d_req_we, .d_req_addr, .d_req_wdata, .d_req_wstrb, .d_rsp_valid,
      .w_req_valid, .w_req_ready, .w_req_addr, .w_rsp_valid,
      .m_req_valid, .m_req_ready, .m_req_we, .m_req_addr, .m_req_wdata, .m_req_wstrb, .m_rsp_valid
  );

  rv_mem #(
      .LATENCY(MEM_LATENCY), .STALL(MEM_STALL)
  ) u_mem (
      .clk, .rst_n,
      .req_valid(m_req_valid), .req_ready(m_req_ready), .req_we(m_req_we), .req_addr(m_req_addr),
      .req_wdata(m_req_wdata), .req_wstrb(m_req_wstrb),
      .rsp_valid(m_rsp_valid), .rsp_rdata(mem_rdata), .rsp_err(m_rsp_err)
  );

  // The CLINT answers together with the memory, which ignores its addresses.
  assign clint_sel = m_req_addr[63:16] == 48'h200;
  rv_clint u_clint (
      .clk, .rst_n, .we(clint_sel && m_req_valid && m_req_ready && m_req_we),
      .addr(m_req_addr[15:3]), .wdata(m_req_wdata), .wstrb(m_req_wstrb), .rdata(clint_rdata),
      .mtime, .irq_soft, .irq_timer
  );
  always_ff @(posedge clk) begin
    clint_pipe <= MEM_LATENCY'({clint_pipe, clint_sel && m_req_valid && m_req_ready});
    clint_data <= (64 * MEM_LATENCY)'({clint_data, clint_rdata});
  end
  assign m_rsp_rdata = clint_pipe[MEM_LATENCY-1] ? clint_data[MEM_LATENCY-1] : mem_rdata;

  // The core checks addresses itself and must never send a bad one.
  assert property (@(posedge clk) disable iff (!rst_n) m_rsp_err |-> clint_pipe[MEM_LATENCY-1]);

  // Random external interrupts, on average about every 100 cycles
  int irq_seed = 0;
  logic [31:0] lfsr;
  initial if (!$value$plusargs("irq=%d", irq_seed)) irq_seed = 0;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      lfsr      <= 32'(irq_seed);
      irq_m_ext <= 1'b0;
      irq_s_ext <= 1'b0;
    end else begin
      lfsr <= {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
      if (u_core.trap && u_core.exc.intr && u_core.exc.cause == 4'd11) irq_m_ext <= 1'b0;
      else if (irq_seed != 0 && lfsr[6:0] == 7'h2a) irq_m_ext <= 1'b1;
      if (u_core.trap && u_core.exc.intr && u_core.exc.cause == 4'd9) irq_s_ext <= 1'b0;
      else if (irq_seed != 0 && lfsr[12:6] == 7'h2a) irq_s_ext <= 1'b1;
    end
  end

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
    if (trace_fd != 0 && irq_seed != 0 && u_core.trap && u_core.exc.intr) $fwrite(trace_fd, "I\n");
    for (int i = 0; i < 2; i++) begin
      if (trace_fd != 0 && u_core.c_valid[i]) begin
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
