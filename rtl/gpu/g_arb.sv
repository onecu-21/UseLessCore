// Several clients share one port of a cache, round robin. The cache takes a new
// request at the earliest in the cycle in which it answers the last read, so one
// register is enough to know whose answer it is. Writes get no answer.
module g_arb #(
    parameter int unsigned N = 4,        // clients
    parameter int unsigned REQ_W = 32    // address, data and so on
) (
    input  logic                    clk,
    input  logic                    rst_n,
    input  logic [N-1:0]            c_valid,
    output logic [N-1:0]            c_ready,
    input  logic [N-1:0]            c_we,
    input  logic [N-1:0][REQ_W-1:0] c_req,
    output logic [N-1:0]            c_rsp_valid,
    output logic                    m_valid,
    input  logic                    m_ready,
    output logic                    m_we,
    output logic [REQ_W-1:0]        m_req,
    input  logic                    m_rsp_valid
);
  localparam int unsigned IdW = N > 1 ? $clog2(N) : 1;
  logic [IdW-1:0] last, owner, grant;

  always_comb begin
    grant = '0;
    for (int i = N - 1; i >= 0; i--) if (c_valid[i]) grant = IdW'(i);
    for (int i = N - 1; i >= 0; i--) if (c_valid[i] && IdW'(i) > last) grant = IdW'(i);
  end
  always_comb begin
    for (int i = 0; i < N; i++) begin
      c_ready[i]     = m_ready && grant == IdW'(i);
      c_rsp_valid[i] = m_rsp_valid && owner == IdW'(i);
    end
  end
  assign m_valid = c_valid != '0;
  assign m_we    = c_we[grant];
  assign m_req   = c_req[grant];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      last  <= '0;
      owner <= '0;
    end else if (m_valid && m_ready) begin
      last <= grant;
      if (!m_we) owner <= grant;
    end
  end

`ifndef SYNTHESIS
  // No read may start before the answer to the last one, and nobody waits while all
  // the others have more than one turn.
  logic waiting;
  int unsigned missed[N];
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      waiting <= 1'b0;
      for (int i = 0; i < N; i++) missed[i] <= 0;
    end else begin
      if (m_valid && m_ready && !m_we) waiting <= 1'b1;
      else if (m_rsp_valid) waiting <= 1'b0;
      for (int i = 0; i < N; i++) begin
        if (!c_valid[i] || c_ready[i]) missed[i] <= 0;
        else if (m_ready) missed[i] <= missed[i] + 1;
        assert (missed[i] < N);
      end
      assert (!(m_valid && m_ready && !m_we && waiting) || m_rsp_valid);
      assert (!m_rsp_valid || waiting);
    end
  end
`endif
endmodule
