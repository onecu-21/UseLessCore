// P-core multiply and divide unit, behind integer port 1.
//
// Multiplies are pipelined, one per cycle with three cycles of latency.
// Divides run one at a time. Results leave through port 1's result path:
// next_valid books it two cycles ahead, which keeps single-cycle instructions
// from issuing to port 1 in that cycle and wakes up dependents. A finished
// divide waits until no multiply wants the slot.
module p_muldiv
  import p_pkg::*;
(
    input  logic        clk,
    input  logic        rst_n,
    input  flush_t      flush,
    input  rob_id_t     rob_head,

    input  logic        valid,
    input  iq_tag_t     tag,
    input  logic [2:0]  funct3,
    input  logic        w,
    input  logic [63:0] a,
    input  logic [63:0] b,
    output logic        div_busy,

    output logic        next_valid,
    output preg_t       next_pdst,
    output logic        res_valid,
    output iq_tag_t     res_tag,
    output logic [63:0] res_data
);
  logic mul_in, div_in, div_done, div_grant;
  iq_tag_t div_tag, next_tag, s2_tag;
  logic s2_valid, s2_div;
  logic [63:0] div_data;

  assign mul_in    = valid && !funct3[2];
  assign div_in    = valid && funct3[2];
  // Multiplies have priority. A divide that is already in stage 2 is done.
  assign div_grant = div_done && !(s2_valid && s2_div);

  assign next_valid = mul_in || div_grant;
  assign next_tag   = mul_in ? tag : div_tag;
  assign next_pdst  = next_tag.pdst;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      s2_valid  <= 1'b0;
      res_valid <= 1'b0;
    end else begin
      s2_valid  <= next_valid && !killed(flush, next_tag.rob, rob_head);
      res_valid <= s2_valid && !killed(flush, s2_tag.rob, rob_head);
    end
  end
  always_ff @(posedge clk) begin
    s2_tag  <= next_tag;
    s2_div  <= !mul_in;
    res_tag <= s2_tag;
    if (div_in) div_tag <= tag;
  end

  rv_div #(
      .BITS(2)
  ) u_div (
      .clk, .rst_n,
      .start(div_in && !killed(flush, tag.rob, rob_head)),
      .kill(killed(flush, div_tag.rob, rob_head)),
      .is_signed(!funct3[0]), .rem(funct3[1]), .w, .a, .b,
      .busy(div_busy), .done(div_done), .take(s2_valid && s2_div), .result(div_data)
  );

  // Four 32-bit products, then their sum. The upper halves carry a sign bit.
  logic signed [32:0] ah, bh, al, bl;
  logic signed [65:0] ll, lh, hl, hh;
  logic signed [127:0] product;
  logic s2_high, s2_w;

  assign ah = {a[63] && funct3[1:0] != 2'b11, a[63:32]};
  assign bh = {b[63] && !funct3[1], b[63:32]};
  assign al = {1'b0, a[31:0]};
  assign bl = {1'b0, b[31:0]};
  always_ff @(posedge clk) begin
    ll      <= al * bl;
    lh      <= al * bh;
    hl      <= ah * bl;
    hh      <= ah * bh;
    s2_high <= funct3[1:0] != 2'b00;
    s2_w    <= w;
  end

  assign product = {hh[63:0], ll[63:0]} + ((128'(lh) + 128'(hl)) <<< 32);
  always_ff @(posedge clk) begin
    if (s2_div) res_data <= div_data;
    else if (s2_w) res_data <= {{32{product[31]}}, product[31:0]};
    else res_data <= s2_high ? product[127:64] : product[63:0];
  end

  logic unused;
  assign unused = &{1'b0, ll[65:64], hh[65:64]};
endmodule
