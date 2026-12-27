// E-core: single-issue, in-order, five stages.
//
//   F  e_fetch: sequential fetch into a FIFO (predict not taken)
//   D  decode and register read
//   X  ALU, branch resolution, address generation
//   M  memory access, multiply, divide, CSR access, traps: the commit point
//   W  register write
//
// An instruction leaves M only when it is certain to complete or to trap, so
// nothing younger than a trapping instruction ever changes state.
module e_core
  import rv_pkg::*;
#(
    parameter logic [63:0] RESET_PC = 64'h8000_0000,
    parameter logic [63:0] HART_ID  = 64'd0
) (
    input  logic        clk,
    input  logic        rst_n,

    output logic        i_req_valid,
    input  logic        i_req_ready,
    output logic [63:0] i_req_addr,
    input  logic        i_rsp_valid,
    input  logic [63:0] i_rsp_rdata,
    input  logic        i_rsp_err,

    output logic        d_req_valid,
    input  logic        d_req_ready,
    output logic        d_req_we,
    output logic [63:0] d_req_addr,
    output logic [63:0] d_req_wdata,
    output logic [ 7:0] d_req_wstrb,
    input  logic        d_rsp_valid,
    input  logic [63:0] d_rsp_rdata,
    input  logic        d_rsp_err,

    // One completed instruction per cycle, for verification
    output logic        trace_valid,
    output logic [63:0] trace_pc,
    output logic [31:0] trace_instr,
    output logic        trace_rd_we,
    output logic [63:0] trace_rd_data
);
  // ------------------------------------------------------------ pipeline state
  logic x_valid, m_valid, w_valid;

  logic [63:0] x_pc, x_rs1_q, x_rs2_q;
  logic [31:0] x_instr;
  logic x_fetch_err;
  dec_t x_dec;

  logic [63:0] m_pc, m_result, m_wdata, m_tval;
  logic [31:0] m_instr;
  logic m_exc;
  logic [3:0] m_cause;
  dec_t m_dec;

  logic [4:0] w_rd;
  logic [63:0] w_data;

  logic x_fire, d_fire, m_done, x_redirect, m_redirect, redirect;
  logic [63:0] x_target, m_target;

  // -------------------------------------------------------------------- fetch
  logic f_valid, f_err;
  logic [63:0] f_pc;
  logic [31:0] f_instr;

  assign redirect = m_redirect || x_redirect;

  e_fetch #(
      .RESET_PC(RESET_PC)
  ) u_fetch (
      .clk, .rst_n, .redirect,
      .redirect_pc(m_redirect ? m_target : x_target),
      .req_valid(i_req_valid), .req_ready(i_req_ready), .req_addr(i_req_addr),
      .rsp_valid(i_rsp_valid), .rsp_rdata(i_rsp_rdata), .rsp_err(i_rsp_err),
      .out_valid(f_valid), .out_ready(d_fire), .out_pc(f_pc), .out_instr(f_instr), .out_err(f_err)
  );

  // ------------------------------------------------------------------- decode
  dec_t d_dec;
  logic [63:0] regs[32];
  logic [63:0] d_rs1, d_rs2;

  rv_decoder u_dec (.instr(f_instr), .dec(d_dec));

  // The register being written this cycle is bypassed to the read ports.
  function automatic logic [63:0] read_reg(input logic [4:0] r, input logic [63:0] stored,
                                           input logic wv, input logic [4:0] wr,
                                           input logic [63:0] wd);
    if (r == 5'd0) return '0;
    if (wv && wr == r) return wd;
    return stored;
  endfunction

  assign d_rs1  = read_reg(f_instr[19:15], regs[f_instr[19:15]], w_valid, w_rd, w_data);
  assign d_rs2  = read_reg(f_instr[24:20], regs[f_instr[24:20]], w_valid, w_rd, w_data);
  assign d_fire = f_valid && (!x_valid || x_fire) && !redirect;

  always_ff @(posedge clk) if (w_valid) regs[w_rd] <= w_data;

  // ------------------------------------------------------------------ execute
  logic x_m_hit1, x_m_hit2, m_result_ready, x_hazard, x_taken, x_exc;
  logic [63:0] x_rs1_w, x_rs2_w, x_rs1, x_rs2, x_opa, x_opb, x_alu, x_tval;
  logic [4:0] x_r1, x_r2;
  logic [3:0] x_cause;
  logic [63:0] x_sum;

  assign x_r1 = x_instr[19:15];
  assign x_r2 = x_instr[24:20];

  // Forwarding: the newest writer wins, so M is checked before W. Load, CSR,
  // multiply and divide results are only available from W, so their users wait one stage behind.
  assign x_m_hit1       = m_valid && m_dec.rd_we && x_dec.use_rs1 && m_instr[11:7] == x_r1;
  assign x_m_hit2       = m_valid && m_dec.rd_we && x_dec.use_rs2 && m_instr[11:7] == x_r2;
  assign m_result_ready = !m_dec.load && !m_dec.csr && !m_dec.mul && !m_dec.div;
  assign x_hazard       = (x_m_hit1 || x_m_hit2) && !m_result_ready;
  assign x_rs1_w        = w_valid && w_rd == x_r1 ? w_data : x_rs1_q;
  assign x_rs2_w        = w_valid && w_rd == x_r2 ? w_data : x_rs2_q;
  assign x_rs1          = x_m_hit1 ? m_result : x_rs1_w;
  assign x_rs2          = x_m_hit2 ? m_result : x_rs2_w;

  always_comb begin
    case (x_dec.opa_sel)
      OPA_PC:   x_opa = x_pc;
      OPA_ZERO: x_opa = '0;
      default:  x_opa = x_rs1;
    endcase
  end
  assign x_opb = x_dec.opb_imm ? x_dec.imm : x_rs2;

  rv_alu u_alu (.op(x_dec.alu_op), .w(x_dec.alu_w), .a(x_opa), .b(x_opb), .result(x_alu));

  always_comb begin
    case (x_instr[14:13])
      2'b00:   x_taken = x_rs1 == x_rs2;
      2'b10:   x_taken = $signed(x_rs1) < $signed(x_rs2);
      default: x_taken = x_rs1 < x_rs2;
    endcase
    x_taken = (x_dec.branch && (x_taken ^ x_instr[12])) || x_dec.jal || x_dec.jalr;
  end
  assign x_sum    = (x_dec.jalr ? x_rs1 : x_pc) + x_dec.imm;
  assign x_target = {x_sum[63:1], x_sum[0] && !x_dec.jalr};

  always_comb begin
    x_exc   = 1'b1;
    x_cause = CAUSE_ILLEGAL;
    x_tval  = '0;
    if (x_fetch_err) begin
      x_cause = CAUSE_FETCH_ACCESS;
      x_tval  = x_pc;
    end else if (x_dec.illegal) begin
      x_tval = {32'b0, x_instr};
    end else if (x_dec.ecall) begin
      x_cause = CAUSE_ECALL_M;
    end else if (x_dec.ebreak) begin
      x_cause = CAUSE_BREAKPOINT;
      x_tval  = x_pc;
    end else if (x_taken && x_target[1]) begin
      x_cause = CAUSE_FETCH_MISALIGNED;
      x_tval  = x_target;
    end else begin
      x_exc = 1'b0;
    end
  end

  assign x_fire     = x_valid && !x_hazard && (!m_valid || m_done) && !m_redirect;
  assign x_redirect = x_fire && x_taken && !x_exc;

  // ------------------------------------------------------------------- memory
  logic m_is_mem, lsu_done, lsu_err, csr_illegal, m_trap, m_commit;
  logic [63:0] lsu_rdata, lsu_err_addr, csr_rdata, trap_vector, epc, trap_tval, m_data;
  logic [3:0] trap_cause;

  assign m_is_mem = m_valid && !m_exc && (m_dec.load || m_dec.store);

  e_lsu u_lsu (
      .clk, .rst_n,
      .valid(m_is_mem), .we(m_dec.store), .funct3(m_instr[14:12]), .addr(m_result), .wdata(m_wdata),
      .done(lsu_done), .rdata(lsu_rdata), .err(lsu_err), .err_addr(lsu_err_addr),
      .req_valid(d_req_valid), .req_ready(d_req_ready), .req_we(d_req_we), .req_addr(d_req_addr),
      .req_wdata(d_req_wdata), .req_wstrb(d_req_wstrb),
      .rsp_valid(d_rsp_valid), .rsp_rdata(d_rsp_rdata), .rsp_err(d_rsp_err)
  );

  // Multiply and divide start on the way into M and cannot be cancelled there.
  logic mul_done, div_busy, div_done;
  logic [63:0] mul_result, div_result;

  e_mul u_mul (
      .clk, .rst_n,
      .start(x_fire && x_dec.mul), .op(x_instr[13:12]), .w(x_dec.alu_w), .a(x_rs1), .b(x_rs2),
      .done(mul_done), .result(mul_result)
  );
  rv_div #(
      .BITS(1)
  ) u_div (
      .clk, .rst_n, .kill(1'b0),
      .start(x_fire && x_dec.div), .is_signed(!x_instr[12]), .rem(x_instr[13]), .w(x_dec.alu_w),
      .a(x_rs1), .b(x_rs2),
      .busy(div_busy), .done(div_done), .take(1'b1), .result(div_result)
  );

  always_comb begin
    m_done = m_valid;
    if (m_is_mem) m_done = lsu_done;
    if (m_dec.mul) m_done = m_valid && mul_done;
    if (m_dec.div) m_done = m_valid && div_done;
  end

  always_comb begin
    m_trap     = m_done;
    trap_cause = m_cause;
    trap_tval  = m_tval;
    if (m_exc) begin
    end else if (m_dec.csr && csr_illegal) begin
      trap_cause = CAUSE_ILLEGAL;
      trap_tval  = {32'b0, m_instr};
    end else if (m_is_mem && lsu_err) begin
      trap_cause = m_dec.store ? CAUSE_STORE_ACCESS : CAUSE_LOAD_ACCESS;
      trap_tval  = lsu_err_addr;
    end else begin
      m_trap = 1'b0;
    end
  end
  assign m_commit = m_done && !m_trap;

  rv_csr #(
      .HART_ID(HART_ID)
  ) u_csr (
      .clk, .rst_n,
      .csr_valid(m_commit && m_dec.csr), .csr_addr(m_instr[31:20]), .csr_op(m_instr[13:12]),
      .csr_no_write(m_instr[13] && m_instr[19:15] == 5'd0), .csr_wdata(m_wdata),
      .csr_rdata, .csr_illegal,
      .trap_valid(m_trap), .trap_cause, .trap_pc(m_pc), .trap_tval,
      .mret(m_commit && m_dec.mret), .retire({1'b0, m_commit}), .trap_vector, .epc
  );

  // FENCE.I refetches everything after it. Earlier stores already finished.
  assign m_redirect = m_trap || (m_commit && (m_dec.mret || m_dec.fence_i));
  always_comb begin
    if (m_trap) m_target = trap_vector;
    else if (m_dec.mret) m_target = epc;
    else m_target = m_pc + 64'd4;
  end

  always_comb begin
    m_data = m_result;
    if (m_dec.load) m_data = lsu_rdata;
    if (m_dec.csr) m_data = csr_rdata;
    if (m_dec.mul) m_data = mul_result;
    if (m_dec.div) m_data = div_result;
  end

  // ------------------------------------------------------- pipeline registers
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      x_valid <= 1'b0;
      m_valid <= 1'b0;
      w_valid <= 1'b0;
    end else begin
      if (m_redirect) x_valid <= 1'b0;
      else if (d_fire) x_valid <= 1'b1;
      else if (x_fire) x_valid <= 1'b0;

      if (x_fire) m_valid <= 1'b1;
      else if (m_done) m_valid <= 1'b0;

      w_valid <= m_commit && m_dec.rd_we;
    end
  end

  always_ff @(posedge clk) begin
    if (d_fire) begin
      x_pc        <= f_pc;
      x_instr     <= f_instr;
      x_fetch_err <= f_err;
      x_dec       <= f_err ? '0 : d_dec;
      x_rs1_q     <= d_rs1;
      x_rs2_q     <= d_rs2;
    end else begin
      // A waiting instruction keeps values that pass through W only once.
      x_rs1_q <= x_rs1_w;
      x_rs2_q <= x_rs2_w;
    end

    if (x_fire) begin
      m_pc     <= x_pc;
      m_instr  <= x_instr;
      m_dec    <= x_dec;
      m_exc    <= x_exc;
      m_cause  <= x_cause;
      m_tval   <= x_tval;
      m_result <= x_dec.jal || x_dec.jalr ? x_pc + 64'd4 : x_alu;
      if (x_dec.csr) m_wdata <= x_instr[14] ? {59'b0, x_r1} : x_rs1;
      else m_wdata <= x_rs2;
    end

    w_rd   <= m_instr[11:7];
    w_data <= m_data;
  end

  // Fields of the decoded instruction that only earlier stages need.
  logic unused;
  assign unused = &{1'b0, m_dec, div_busy};

  // -------------------------------------------------------------------- trace
  assign trace_valid   = m_commit;
  assign trace_pc      = m_pc;
  assign trace_instr   = m_instr;
  assign trace_rd_we   = m_dec.rd_we;
  assign trace_rd_data = m_data;
endmodule
