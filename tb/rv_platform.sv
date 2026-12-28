// The system around a core in simulation: arbiter, memory, a CLINT for timer
// and software interrupts, and random external interrupts with +irq=SEED.
// An external interrupt line falls when the core takes the interrupt.
module rv_platform #(
    parameter int unsigned MEM_LATENCY = 1,
    parameter int unsigned MEM_STALL   = 0
) (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        i_req_valid,
    output logic        i_req_ready,
    input  logic [63:0] i_req_addr,
    output logic        i_rsp_valid,

    input  logic        w_req_valid,
    output logic        w_req_ready,
    input  logic [63:0] w_req_addr,
    output logic        w_rsp_valid,

    input  logic        d_req_valid,
    output logic        d_req_ready,
    input  logic        d_req_we,
    input  logic [63:0] d_req_addr,
    input  logic [63:0] d_req_wdata,
    input  logic [ 7:0] d_req_wstrb,
    output logic        d_rsp_valid,

    output logic [63:0] rsp_rdata,  // for all three

    output logic        irq_m_soft,
    output logic        irq_m_timer,
    output logic        irq_m_ext,
    output logic        irq_s_ext,
    output logic [63:0] mtime,
    output logic        irq_random,  // external interrupts are on
    input  logic        intr_taken,
    input  logic [ 3:0] intr_cause,

    input  logic [63:0] tohost_addr,
    output logic        tohost_valid,
    output logic [63:0] tohost_data
);
  logic m_req_valid, m_req_ready, m_req_we, m_rsp_valid, m_rsp_err;
  logic [63:0] m_req_addr, m_req_wdata, mem_rdata;
  logic [7:0] m_req_wstrb;

  rv_mem_arb #(
      .MAX_INFLIGHT(32)
  ) u_arb (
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
  logic clint_sel;
  logic [63:0] clint_rdata;
  logic [MEM_LATENCY-1:0] clint_pipe;
  logic [MEM_LATENCY-1:0][63:0] clint_data;
  assign clint_sel = m_req_addr[63:16] == 48'h200;
  rv_clint u_clint (
      .clk, .rst_n, .we(clint_sel && m_req_valid && m_req_ready && m_req_we),
      .addr(m_req_addr[15:3]), .wdata(m_req_wdata), .wstrb(m_req_wstrb), .rdata(clint_rdata),
      .mtime, .irq_soft(irq_m_soft), .irq_timer(irq_m_timer)
  );
  always_ff @(posedge clk) begin
    clint_pipe <= MEM_LATENCY'({clint_pipe, clint_sel && m_req_valid && m_req_ready});
    clint_data <= (64 * MEM_LATENCY)'({clint_data, clint_rdata});
  end
  assign rsp_rdata = clint_pipe[MEM_LATENCY-1] ? clint_data[MEM_LATENCY-1] : mem_rdata;

  // The cores check addresses themselves and must never send a bad one.
  assert property (@(posedge clk) disable iff (!rst_n) m_rsp_err |-> clint_pipe[MEM_LATENCY-1]);

  // Random external interrupts, on average about every 100 cycles
  int irq_seed = 0;
  logic [31:0] lfsr;
  initial if (!$value$plusargs("irq=%d", irq_seed)) irq_seed = 0;
  assign irq_random = irq_seed != 0;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      lfsr      <= 32'(irq_seed);
      irq_m_ext <= 1'b0;
      irq_s_ext <= 1'b0;
    end else begin
      lfsr <= {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
      if (intr_taken && intr_cause == 4'd11) irq_m_ext <= 1'b0;
      else if (irq_random && lfsr[6:0] == 7'h2a) irq_m_ext <= 1'b1;
      if (intr_taken && intr_cause == 4'd9) irq_s_ext <= 1'b0;
      else if (irq_random && lfsr[12:6] == 7'h2a) irq_s_ext <= 1'b1;
    end
  end

  assign tohost_valid = m_req_valid && m_req_ready && m_req_we && m_req_addr == tohost_addr;
  always_comb begin
    for (int b = 0; b < 8; b++) tohost_data[8*b+:8] = m_req_wstrb[b] ? m_req_wdata[8*b+:8] : 8'h00;
  end
endmodule
