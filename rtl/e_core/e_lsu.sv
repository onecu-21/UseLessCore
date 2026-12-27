// E-core load/store unit. Handles one access at a time and splits an access
// that crosses an 8-byte boundary into two aligned ones.
//
// `valid` and the inputs must stay stable until `done`.
module e_lsu (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        valid,
    input  logic        we,
    input  logic [ 2:0] funct3,
    input  logic [63:0] addr,
    input  logic [63:0] wdata,
    output logic        done,
    output logic [63:0] rdata,
    output logic        err,
    output logic [63:0] err_addr,

    output logic        req_valid,
    input  logic        req_ready,
    output logic        req_we,
    output logic [63:0] req_addr,
    output logic [63:0] req_wdata,
    output logic [ 7:0] req_wstrb,
    input  logic        rsp_valid,
    input  logic [63:0] rsp_rdata,
    input  logic        rsp_err
);
  logic second, waiting;  // which half is active, and whether it was accepted
  logic [63:0] first_data;
  logic [7:0] size_mask;
  logic [15:0] strb;
  logic [127:0] store_data;
  logic [63:0] raw;
  logic [60:0] dword;
  logic crosses;

  always_comb begin
    case (funct3[1:0])
      2'd0: size_mask = 8'h01;
      2'd1: size_mask = 8'h03;
      2'd2: size_mask = 8'h0f;
      default: size_mask = 8'hff;
    endcase
  end

  assign strb       = {8'b0, size_mask} << addr[2:0];
  assign store_data = {64'b0, wdata} << {addr[2:0], 3'b000};
  assign crosses    = strb[15:8] != '0;
  assign dword      = addr[63:3] + 61'(second);

  assign req_valid = valid && !waiting;
  assign req_we    = we;
  assign req_addr  = {dword, 3'b000};
  assign req_wdata = second ? store_data[127:64] : store_data[63:0];
  assign req_wstrb = second ? strb[15:8] : strb[7:0];

  assign err      = rsp_err;
  assign done     = valid && waiting && rsp_valid && (err || second || !crosses);
  assign err_addr = second ? {dword, 3'b000} : addr;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      second     <= 1'b0;
      waiting    <= 1'b0;
      first_data <= '0;
    end else if (req_valid && req_ready) begin
      waiting <= 1'b1;
    end else if (waiting && rsp_valid) begin
      waiting    <= 1'b0;
      second     <= !done;
      first_data <= rsp_rdata;
    end
  end

  // Align the loaded bytes to bit 0, then extend.
  assign raw = 64'((second ? {rsp_rdata, first_data} : {64'b0, rsp_rdata}) >> {addr[2:0], 3'b000});
  always_comb begin
    case (funct3)
      3'd0: rdata = {{56{raw[7]}}, raw[7:0]};
      3'd1: rdata = {{48{raw[15]}}, raw[15:0]};
      3'd2: rdata = {{32{raw[31]}}, raw[31:0]};
      3'd4: rdata = {56'b0, raw[7:0]};
      3'd5: rdata = {48'b0, raw[15:0]};
      3'd6: rdata = {32'b0, raw[31:0]};
      default: rdata = raw;
    endcase
  end
endmodule
