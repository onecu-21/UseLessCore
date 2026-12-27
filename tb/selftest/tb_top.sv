// Harness self-test. There is no CPU here: a small state machine reads the
// first instruction word through the memory port, then writes a chosen value to
// tohost. It proves that program loading, tohost and timeouts are reported
// correctly before any real core depends on them.
module tb_top (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [63:0] tohost_addr,
    output logic        tohost_valid,
    output logic [63:0] tohost_data
);
  typedef enum logic [1:0] {READ, WAIT, WRITE, IDLE} state_e;
  state_e state;

  logic req_valid, req_ready, req_we, rsp_valid, rsp_err;
  logic [63:0] req_addr, req_wdata, rsp_rdata;
  logic [63:0] value, expect_word;

  initial begin
    if (!$value$plusargs("value=%h", value)) value = 64'd1;
    if (!$value$plusargs("expect=%h", expect_word)) expect_word = '0;
  end

  assign req_valid = state == READ || state == WRITE;
  assign req_we    = state == WRITE;
  assign req_addr  = state == WRITE ? tohost_addr : 64'h8000_0000;
  assign req_wdata = value;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) state <= READ;
    else
      unique case (state)
        READ:  if (req_ready) state <= WAIT;
        // A wrong first word means the loader is broken: stay silent, time out.
        WAIT:  if (rsp_valid) state <= (!rsp_err && rsp_rdata == expect_word && value != 0) ? WRITE : IDLE;
        WRITE: if (req_ready) state <= IDLE;
        IDLE:  state <= IDLE;
      endcase
  end

  rv_mem u_mem (
      .clk, .rst_n, .req_valid, .req_ready, .req_we, .req_addr, .req_wdata,
      .req_wstrb(8'hff), .rsp_valid, .rsp_rdata, .rsp_err
  );

  assign tohost_valid = req_valid && req_ready && req_we && req_addr == tohost_addr;
  assign tohost_data  = req_wdata;
endmodule
