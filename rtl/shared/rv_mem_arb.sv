// Shares one memory port between instruction fetch (i), data (d) and the page
// table walker (w). The walker goes first, then data. Responses return in request order, so a small FIFO of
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
    input  logic        d_req_atomic,  // LR, or with d_req_we an AMO or SC
    input  logic [ 4:0] d_req_funct5,
    input  logic        d_req_track,   // the core wants probes for this line
    output logic        d_rsp_valid,

    input  logic        w_req_valid,
    output logic        w_req_ready,
    input  logic [63:0] w_req_addr,
    output logic        w_rsp_valid,

    output logic        m_req_valid,
    input  logic        m_req_ready,
    output logic        m_req_we,
    output logic [63:0] m_req_addr,
    output logic [63:0] m_req_wdata,
    output logic [ 7:0] m_req_wstrb,
    output logic        m_req_atomic,
    output logic [ 4:0] m_req_funct5,
    output logic        m_req_track,
    input  logic        m_rsp_valid
);
  localparam int unsigned PtrW = $clog2(MAX_INFLIGHT);

  typedef enum logic [1:0] {PORT_I, PORT_D, PORT_W} port_e;
  port_e owner[MAX_INFLIGHT];  // of every outstanding request
  port_e grant, front;
  logic [PtrW:0] head, tail;
  logic full, fire;

  assign full        = (tail - head) == (PtrW + 1)'(MAX_INFLIGHT);
  assign m_req_valid = (w_req_valid || d_req_valid || i_req_valid) && !full;
  assign grant       = w_req_valid ? PORT_W : d_req_valid ? PORT_D : PORT_I;
  assign w_req_ready = m_req_ready && !full;
  assign d_req_ready = m_req_ready && !full && grant == PORT_D;
  assign i_req_ready = m_req_ready && !full && grant == PORT_I;
  assign fire        = m_req_valid && m_req_ready;

  assign m_req_we    = grant == PORT_D && d_req_we;
  assign m_req_addr  = w_req_valid ? w_req_addr : d_req_valid ? d_req_addr : i_req_addr;
  assign m_req_wdata = d_req_wdata;
  assign m_req_wstrb = d_req_wstrb;
  assign m_req_atomic = grant == PORT_D && d_req_atomic;
  assign m_req_funct5 = d_req_funct5;
  assign m_req_track  = grant == PORT_D && d_req_track;

  assign front       = owner[head[PtrW-1:0]];
  assign w_rsp_valid = m_rsp_valid && front == PORT_W;
  assign d_rsp_valid = m_rsp_valid && front == PORT_D;
  assign i_rsp_valid = m_rsp_valid && front == PORT_I;

  always_ff @(posedge clk) if (fire) owner[tail[PtrW-1:0]] <= grant;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      head    <= '0;
      tail    <= '0;
    end else begin
      if (fire) tail <= tail + 1'b1;
      if (m_rsp_valid) head <= head + 1'b1;
    end
  end
endmodule
