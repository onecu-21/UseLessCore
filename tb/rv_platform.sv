// The system around a core in simulation: L2 and L3, memory, a CLINT for timer
// and software interrupts, and random external interrupts with +irq=SEED.
// An external interrupt line falls when the core takes the interrupt.
module rv_platform #(
    parameter int unsigned MEM_LATENCY = 1,
    parameter int unsigned MEM_STALL   = 0,
    parameter int unsigned L2_SETS     = 0,
    parameter int unsigned L2_WAYS     = 8,
    parameter int unsigned L3_SETS     = 0,
    parameter int unsigned L3_WAYS     = 16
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
    input  logic        d_req_atomic,
    input  logic [ 4:0] d_req_funct5,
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
  logic p_req_valid, p_req_we, p_rsp_valid;
  logic [63:0] m_req_addr, m_req_wdata, m_rsp_rdata, p_req_addr, p_req_wdata, p_rsp_rdata, clint_rdata;
  logic [7:0] m_req_wstrb, p_req_wstrb;

  rv_memsys #(
      .L2_SETS(L2_SETS), .L2_WAYS(L2_WAYS), .L3_SETS(L3_SETS), .L3_WAYS(L3_WAYS)
  ) u_memsys (
      .clk, .rst_n,
      .i_req_valid, .i_req_ready, .i_req_addr, .i_rsp_valid,
      .d_req_valid, .d_req_ready, .d_req_we, .d_req_addr, .d_req_wdata, .d_req_wstrb, .d_rsp_valid,
      .d_req_atomic, .d_req_funct5,
      .w_req_valid, .w_req_ready, .w_req_addr, .w_rsp_valid, .rsp_rdata,
      .m_req_valid, .m_req_ready, .m_req_we, .m_req_addr, .m_req_wdata, .m_req_wstrb,
      .m_rsp_valid, .m_rsp_rdata,
      .p_req_valid, .p_req_ready(1'b1), .p_req_we, .p_req_addr, .p_req_wdata, .p_req_wstrb,
      .p_rsp_valid, .p_rsp_rdata
  );

  rv_mem #(
      .LATENCY(MEM_LATENCY), .STALL(MEM_STALL)
  ) u_mem (
      .clk, .rst_n,
      .req_valid(m_req_valid), .req_ready(m_req_ready), .req_we(m_req_we), .req_addr(m_req_addr),
      .req_wdata(m_req_wdata), .req_wstrb(m_req_wstrb),
      .rsp_valid(m_rsp_valid), .rsp_rdata(m_rsp_rdata), .rsp_err(m_rsp_err)
  );

  // The only device: the CLINT
  rv_clint u_clint (
      .clk, .rst_n, .we(p_req_valid && p_req_we), .addr(p_req_addr[15:3]), .wdata(p_req_wdata),
      .wstrb(p_req_wstrb), .rdata(clint_rdata), .mtime, .irq_soft(irq_m_soft), .irq_timer(irq_m_timer)
  );
  always_ff @(posedge clk) begin
    p_rsp_valid <= rst_n && p_req_valid;
    p_rsp_rdata <= clint_rdata;
  end

  logic unused;
  assign unused = &{1'b0, p_req_addr[2:0]};

  // The cores check addresses themselves and must never send a bad one.
  assert property (@(posedge clk) disable iff (!rst_n) !m_rsp_err);
  assert property (@(posedge clk) disable iff (!rst_n) p_req_valid |-> p_req_addr[63:16] == 48'h200);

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

  // Seen above the caches
  assign tohost_valid = d_req_valid && d_req_ready && d_req_we && d_req_addr == tohost_addr;
  always_comb begin
    for (int b = 0; b < 8; b++) tohost_data[8*b+:8] = d_req_wstrb[b] ? d_req_wdata[8*b+:8] : 8'h00;
  end
endmodule
