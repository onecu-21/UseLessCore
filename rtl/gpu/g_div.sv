// Integer division, floating-point division and square root for a whole warp,
// one bit per cycle with the same subtractor. Operations wait in a queue with one
// place for every warp, so it can never be full.
//
// Floating-point results are not rounded yet: see in_raw in g_fpu.
module g_div #(
    parameter int unsigned WARPS = 8,
    parameter int unsigned LANES = 8,
    localparam int unsigned WarpW = $clog2(WARPS)
) (
    input  logic                    clk,
    input  logic                    rst_n,
    input  logic                    in_valid,
    input  logic [WarpW-1:0]        in_warp,
    input  logic [LANES-1:0]        in_mask,
    input  logic [4:0]              in_rd,
    input  logic                    in_fp,
    input  logic [2:0]              in_op,     // DIV, DIVU, REM, REMU, or the rounding mode
    input  logic                    in_sqrt,
    input  logic [LANES-1:0][31:0]  in_a,
    input  logic [LANES-1:0][31:0]  in_b,
    output logic                    out_valid,
    input  logic                    out_ready,
    output logic                    out_fp,
    output logic [2:0]              out_rm,
    output logic [WarpW-1:0]        out_warp,
    output logic [LANES-1:0]        out_mask,
    output logic [4:0]              out_rd,
    output logic [LANES-1:0][31:0]  out_data,
    output logic [LANES-1:0]        out_special,
    output logic [LANES-1:0]        out_sign,
    output logic [LANES-1:0][9:0]   out_exp
);
  typedef struct packed {
    logic [WarpW-1:0] warp;
    logic [LANES-1:0] mask;
    logic [4:0]       rd;
    logic             fp;
    logic [2:0]       op;
    logic             sqrt;
  } meta_t;
  typedef enum logic [2:0] {IDLE, READ, START, SETUP, STEP, FIX, DENORM, DONE} state_e;

  meta_t queue[WARPS];
  meta_t cur;
  state_e state;
  logic [WarpW:0] head, tail;
  logic [4:0] count;
  logic [LANES-1:0] tiny;  // the exponent is still too low
  logic [LANES-1:0][31:0] a, b;

  rv_ram #(
      .DEPTH(WARPS), .WIDTH(LANES * 64)
  ) u_operands (
      .clk, .re(state == READ), .raddr(head[WarpW-1:0]), .rdata({a, b}),
      .we(in_valid), .waddr(tail[WarpW-1:0]), .wdata({in_a, in_b})
  );
  always_ff @(posedge clk)
    if (in_valid) queue[tail[WarpW-1:0]] <= {in_warp, in_mask, in_rd, in_fp, in_op, in_sqrt};

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state <= IDLE;
      head  <= '0;
      tail  <= '0;
      count <= '0;
    end else begin
      if (in_valid) tail <= tail + 1'b1;
      case (state)
        IDLE: if (head != tail) state <= READ;
        READ: begin
          state <= START;
          head  <= head + 1'b1;
        end
        START: begin
          state <= cur.fp ? SETUP : STEP;
          count <= '0;
        end
        SETUP: state <= STEP;
        STEP: begin
          count <= count + 1'b1;
          if (count == (cur.fp ? 5'd27 : 5'd31)) state <= cur.fp ? FIX : DONE;
        end
        FIX: state <= DENORM;
        DENORM: if ((tiny & cur.mask) == '0) state <= DONE;
        default: if (out_ready) state <= IDLE;
      endcase
    end
  end
  always_ff @(posedge clk) if (state == READ) cur <= queue[head[WarpW-1:0]];

  for (genvar l = 0; l < LANES; l++) begin : g_lane
    logic [31:0] quo, rem, dvs, q_out, r_out;
    logic [32:0] shifted, diff;
    logic neg_a, neg_b, neg_q, neg_r;

    // Integers: the magnitudes are divided. A divisor of zero gives a quotient of
    // all ones and leaves the dividend as the remainder, so only the sign needs care.
    assign neg_a = !cur.op[0] && a[l][31];
    assign neg_b = !cur.op[0] && b[l][31];

    // Floating point: both mantissas get a one at the top.
    logic nan_a, nan_b, inf_a, inf_b, zero_a, zero_b, special, sign;
    logic [4:0] za, zb;
    logic [23:0] ma, mb;
    logic signed [9:0] ea, eb, exp;
    logic [31:0] value;
    logic [24:0] radicand;
    always_comb begin
      ma = {a[l][30:23] != '0, a[l][22:0]};
      mb = {b[l][30:23] != '0, b[l][22:0]};
      za = '0;
      zb = '0;
      for (int i = 0; i < 24; i++) begin
        if (ma[i]) za = 5'(23 - i);
        if (mb[i]) zb = 5'(23 - i);
      end
      ea     = 10'(a[l][30:23]) + 10'(a[l][30:23] == '0) - 10'(za);
      eb     = 10'(b[l][30:23]) + 10'(b[l][30:23] == '0) - 10'(zb);
      nan_a  = a[l][30:23] == '1 && a[l][22:0] != '0;
      nan_b  = b[l][30:23] == '1 && b[l][22:0] != '0;
      inf_a  = a[l][30:0] == 31'h7f80_0000;
      inf_b  = b[l][30:0] == 31'h7f80_0000;
      zero_a = a[l][30:0] == '0;
      zero_b = b[l][30:0] == '0;
      sign   = !cur.sqrt && (a[l][31] ^ b[l][31]);
      special = 1'b1;
      value   = 32'h7fc0_0000;
      if (cur.sqrt) begin
        if (zero_a || (inf_a && !a[l][31])) value = a[l];
        else if (!nan_a && !a[l][31]) special = 1'b0;
      end else if (nan_a || nan_b || (inf_a && inf_b) || (zero_a && zero_b)) begin
      end else if (inf_a || zero_b) value = {sign, 31'h7f80_0000};
      else if (zero_a || inf_b) value = {sign, 31'b0};
      else special = 1'b0;
      radicand = exp[0] ? {1'b0, quo[23:0]} : {quo[23:0], 1'b0};  // of the root, below 4
    end

    // The step: compare the remainder with the divisor, or with twice the root
    assign shifted  = cur.sqrt && cur.fp ? {rem[30:0], quo[31:30]} : {rem, quo[31]};
    assign diff     = shifted - (cur.sqrt && cur.fp ? {1'b0, dvs[29:0], 2'b01} : {1'b0, dvs});
    assign tiny[l] = exp < 10'sd1 && !out_special[l];
    always_ff @(posedge clk) begin
      case (state)
        START:
        if (cur.fp) begin
          out_special[l] <= special;
          out_sign[l]    <= sign;
          rem            <= value;  // stays until SETUP
          quo            <= 32'(ma << za);
          dvs            <= 32'(mb << zb);
          exp            <= cur.sqrt ? ea : ea - eb + 10'sd127;
          neg_q          <= 1'b0;
          neg_r          <= 1'b0;
        end else begin
          quo   <= neg_a ? -a[l] : a[l];
          dvs   <= neg_b ? -b[l] : b[l];
          rem   <= '0;
          neg_q <= (neg_a ^ neg_b) && b[l] != '0;
          neg_r <= neg_a;
        end
        SETUP:
        if (out_special[l]) dvs <= rem;  // the value waits in the divisor
        else if (cur.sqrt) begin
          rem <= '0;
          quo <= {radicand, 7'b0};
          dvs <= '0;
          exp <= (exp + 10'sd127) >>> 1;
        end else begin
          rem <= 32'(quo[23:1]);
          quo <= {quo[0], 31'b0};
        end
        STEP: begin
          rem <= diff[32] ? shifted[31:0] : diff[31:0];
          quo <= cur.sqrt && cur.fp ? quo << 2 : {quo[30:0], !diff[32]};
          if (cur.sqrt && cur.fp && !out_special[l]) dvs <= {dvs[30:0], !diff[32]};
        end
        FIX: begin
          if (out_special[l]) quo <= dvs;
          else quo <= {3'b0, cur.sqrt ? dvs[27:0] : quo[27:0], rem != '0};
        end
        DENORM:
        if (tiny[l]) begin  // too tiny for a normal number
          quo <= exp < -10'sd28 ? 32'd1 : {1'b0, quo[31:2], quo[1] || quo[0]};
          exp <= exp < -10'sd28 ? 10'sd1 : exp + 10'sd1;
        end
        default: ;
      endcase
    end
    assign q_out       = neg_q ? -quo : quo;
    assign r_out       = neg_r ? -rem : rem;
    assign out_data[l] = cur.op[1] && !cur.fp ? r_out : q_out;
    assign out_exp[l]  = exp;
  end

  assign out_valid = state == DONE;
  assign out_fp    = cur.fp;
  assign out_rm    = cur.op;
  assign out_warp  = cur.warp;
  assign out_mask  = cur.mask;
  assign out_rd    = cur.rd;
endmodule
