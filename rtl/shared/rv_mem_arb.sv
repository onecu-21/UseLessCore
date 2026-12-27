// Shares one memory port between instruction fetch (i) and data (d).
// Data has priority. Responses return in request order, so a small FIFO of
// port numbers is enough to route them.
module rv_mem_arb #(
    parameter int unsigned MAX_INFLIGHT = 8  // power of two
) (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        i_req_valid,
    output logic        i_req_ready,
    input  logic [63:0] i_req_addr,
    output logic        i_rsp_valid,

    input  logic        d_req_valid,
    output logic        d_req_ready,
    input  logic        d_req_we,
    input  logic [63:0] d_req_addr,
    input  logic [63:0] d_req_wdata,
    input  logic [ 7:0] d_req_wstrb,
    output logic        d_rsp_valid,

    output logic        m_req_valid,
    input  logic        m_req_ready,
    output logic        m_req_we,
    output logic [63:0] m_req_addr,
    output logic [63:0] m_req_wdata,
    output logic [ 7:0] m_req_wstrb,
    input  logic        m_rsp_valid
);
  localparam int unsigned PtrW = $clog2(MAX_INFLIGHT);

  logic [MAX_INFLIGHT-1:0] is_data;  // one bit per outstanding request
  logic [PtrW:0] head, tail;
  logic full, fire;

  assign full        = (tail - head) == (PtrW + 1)'(MAX_INFLIGHT);
  assign m_req_valid = (d_req_valid || i_req_valid) && !full;
  assign d_req_ready = m_req_ready && !full;
  assign i_req_ready = m_req_ready && !full && !d_req_valid;
  assign fire        = m_req_valid && m_req_ready;

  assign m_req_we    = d_req_valid && d_req_we;
  assign m_req_addr  = d_req_valid ? d_req_addr : i_req_addr;
  assign m_req_wdata = d_req_wdata;
  assign m_req_wstrb = d_req_wstrb;

  assign d_rsp_valid = m_rsp_valid && is_data[head[PtrW-1:0]];
  assign i_rsp_valid = m_rsp_valid && !is_data[head[PtrW-1:0]];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      head    <= '0;
      tail    <= '0;
      is_data <= '0;
    end else begin
      if (fire) begin
        is_data[tail[PtrW-1:0]] <= d_req_valid;
        tail                    <= tail + 1'b1;
      end
      if (m_rsp_valid) head <= head + 1'b1;
    end
  end
endmodule
