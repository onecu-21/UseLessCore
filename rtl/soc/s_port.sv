// Between a core and the rest of the SoC. The three ports of the core share one
// port to the L2, and one to the devices, which are at the addresses below the
// memory.
//
// A request to the other side waits until all earlier ones are answered. That
// keeps the responses in order, and a write to a device comes after all earlier
// writes to memory have taken effect.
module s_port
  import s_pkg::*;
#(
    parameter logic [63:0] MEM_BASE = 64'h8000_0000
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
    input  logic        d_req_track,
    output logic        d_rsp_valid,

    output logic [63:0] rsp_rdata,  // for all three

    // To the L2, and to devices. `req` is for both.
    output logic        m_req_valid,
    input  logic        m_req_ready,
    output logic        p_req_valid,
    input  logic        p_req_ready,
    output req_t        req,
    input  logic        m_rsp_valid,
    input  logic [63:0] m_rsp_rdata,
    input  logic        p_rsp_valid,
    input  logic [63:0] p_rsp_rdata
);
  localparam int unsigned Inflight = 32;  // power of two

  logic a_valid, a_ready, a_we, a_rsp, a_atomic, a_dev, go, side;
  logic [63:0] a_addr;
  logic [$clog2(Inflight):0] open;
  rv_mem_arb #(
      .MAX_INFLIGHT(Inflight)
  ) u_arb (
      .clk, .rst_n,
      .i_req_valid, .i_req_ready, .i_req_addr, .i_rsp_valid,
      .d_req_valid, .d_req_ready, .d_req_we, .d_req_addr, .d_req_wdata, .d_req_wstrb,
      .d_req_atomic, .d_req_funct5, .d_req_track, .d_rsp_valid,
      .w_req_valid, .w_req_ready, .w_req_addr, .w_rsp_valid,
      .m_req_valid(a_valid), .m_req_ready(a_ready), .m_req_we(a_we), .m_req_addr(a_addr),
      .m_req_wdata(req.wdata), .m_req_wstrb(req.wstrb), .m_req_atomic(a_atomic), .m_req_funct5(req.funct5),
      .m_req_track(req.track), .m_rsp_valid(a_rsp)
  );
  assign req.we     = a_we;
  assign req.atomic = a_atomic && a_we;  // an LR is a read that is tracked
  assign req.addr   = a_addr[ADDR_W-1:3];

  assign a_dev       = a_addr < MEM_BASE;
  assign go          = open == '0 || side == a_dev;  // side: where the open requests are
  assign m_req_valid = a_valid && go && !a_dev;
  assign p_req_valid = a_valid && go && a_dev;
  assign a_ready     = go && (a_dev ? p_req_ready : m_req_ready);
  assign a_rsp       = m_rsp_valid || p_rsp_valid;
  assign rsp_rdata   = side ? p_rsp_rdata : m_rsp_rdata;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      side <= 1'b0;
      open <= '0;
    end else begin
      open <= open + ($clog2(Inflight) + 1)'(a_valid && a_ready) - ($clog2(Inflight) + 1)'(a_rsp);
      if (a_valid && a_ready) side <= a_dev;
    end
  end

  // Every answer comes from the side where the open requests are.
  assert property (@(posedge clk) disable iff (!rst_n) m_rsp_valid |-> !side);
  assert property (@(posedge clk) disable iff (!rst_n) p_rsp_valid |-> side);
  assert property (@(posedge clk) disable iff (!rst_n) a_valid |-> a_addr[63:ADDR_W] == '0 && a_addr[2:0] == '0);
endmodule
