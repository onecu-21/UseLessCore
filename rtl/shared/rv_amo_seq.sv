// Atomic operations for a core that has the memory for itself. An AMO becomes a
// read and a write. An LR is a read, and an SC a write that always succeeds:
// the core keeps the reservation and does not send an SC without one.
//
// Requests and responses are in order on both sides. An AMO or SC waits until all
// earlier requests are answered, and holds back the later ones until it is done.
// The request of an AMO has to stay from its read to its write, while `hold` is set.
module rv_amo_seq #(
    parameter int unsigned OPEN = 32  // requests on their way at most, power of two
) (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        req_valid,
    output logic        req_ready,
    input  logic        req_we,
    input  logic        req_atomic,
    input  logic [ 4:0] req_funct5,
    input  logic [63:0] req_wdata,  // the address goes past this module
    input  logic [ 7:0] req_wstrb,
    output logic        hold,
    output logic        rsp_valid,
    output logic [63:0] rsp_rdata,

    output logic        m_req_valid,
    input  logic        m_req_ready,
    output logic        m_req_we,
    output logic [63:0] m_req_wdata,
    input  logic        m_rsp_valid,
    input  logic [63:0] m_rsp_rdata
);
  typedef enum logic [2:0] {PASS, WAIT_OLD, WRITE, WAIT_SC, WAIT_WRITE} state_e;
  state_e state;
  logic [$clog2(OPEN):0] open;
  logic special, is_sc, fire;
  logic [63:0] old, a, b, result;

  assign is_sc   = req_funct5 == 5'b00011;
  assign special = req_valid && req_atomic && req_we;
  assign fire    = m_req_valid && m_req_ready;

  // In PASS, an AMO sends its read and an SC its write. The request is taken with
  // the write.
  assign m_req_valid = state == PASS ? req_valid && (!special || open == '0) : state == WRITE;
  assign m_req_we    = state == WRITE || (req_we && !(special && !is_sc));
  assign req_ready   = state == PASS ? m_req_ready && (!special || (open == '0 && is_sc)) : state == WRITE && m_req_ready;
  assign hold        = state == WAIT_OLD || state == WRITE;
  assign rsp_valid   = m_rsp_valid && state != WAIT_OLD;
  assign rsp_rdata   = state == WAIT_SC ? '0 : state == WAIT_WRITE ? old : m_rsp_rdata;

  always_comb begin
    a = old;
    b = req_wdata;
    if (req_wstrb == 8'hf0) begin
      a = {{32{old[63]}}, old[63:32]};
      b = {{32{req_wdata[63]}}, req_wdata[63:32]};
    end else if (req_wstrb == 8'h0f) begin
      a = {{32{old[31]}}, old[31:0]};
      b = {{32{req_wdata[31]}}, req_wdata[31:0]};
    end
  end
  rv_amo_alu u_amo (.funct5(req_funct5), .mem(a), .rs2(b), .result);
  assign m_req_wdata = state != WRITE ? req_wdata : req_wstrb == 8'hf0 ? {result[31:0], 32'b0} : result;

  always_ff @(posedge clk) if (state == WAIT_OLD) old <= m_rsp_rdata;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state <= PASS;
      open  <= '0;
    end else begin
      open <= open + ($clog2(OPEN) + 1)'(fire) - ($clog2(OPEN) + 1)'(m_rsp_valid);
      case (state)
        PASS:     if (special && fire) state <= is_sc ? WAIT_SC : WAIT_OLD;
        WAIT_OLD: if (m_rsp_valid) state <= WRITE;
        WRITE:    if (m_req_ready) state <= WAIT_WRITE;
        default:  if (m_rsp_valid) state <= PASS;
      endcase
    end
  end

  assert property (@(posedge clk) disable iff (!rst_n) hold |-> special && !is_sc && $stable(req_wdata));
endmodule
