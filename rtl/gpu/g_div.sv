// Integer division for a whole warp, one bit per cycle. Operations wait in a
// queue with one place for every warp, so it can never be full.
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
    input  logic [1:0]              in_op,     // DIV, DIVU, REM, REMU
    input  logic [LANES-1:0][31:0]  in_a,
    input  logic [LANES-1:0][31:0]  in_b,
    output logic                    out_valid,
    input  logic                    out_ready,
    output logic [WarpW-1:0]        out_warp,
    output logic [LANES-1:0]        out_mask,
    output logic [4:0]              out_rd,
    output logic [LANES-1:0][31:0]  out_data
);
  typedef struct packed {
    logic [WarpW-1:0] warp;
    logic [LANES-1:0] mask;
    logic [4:0]       rd;
    logic [1:0]       op;
  } meta_t;
  typedef enum logic [2:0] {IDLE, READ, START, STEP, DONE} state_e;

  meta_t queue[WARPS];
  meta_t cur;
  state_e state;
  logic [WarpW:0] head, tail;
  logic [4:0] count;
  logic [LANES-1:0][31:0] a, b;

  rv_ram #(
      .DEPTH(WARPS), .WIDTH(LANES * 64)
  ) u_operands (
      .clk, .re(state == READ), .raddr(head[WarpW-1:0]), .rdata({a, b}),
      .we(in_valid), .waddr(tail[WarpW-1:0]), .wdata({in_a, in_b})
  );
  always_ff @(posedge clk) if (in_valid) queue[tail[WarpW-1:0]] <= {in_warp, in_mask, in_rd, in_op};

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
          state <= STEP;
          count <= '0;
        end
        STEP: begin
          count <= count + 1'b1;
          if (count == 5'd31) state <= DONE;
        end
        default: if (out_ready) state <= IDLE;
      endcase
    end
  end
  always_ff @(posedge clk) if (state == READ) cur <= queue[head[WarpW-1:0]];

  // The magnitudes are divided. A divisor of zero gives a quotient of all ones
  // and leaves the dividend as the remainder, so only the sign needs care.
  for (genvar l = 0; l < LANES; l++) begin : g_lane
    logic [31:0] quo, rem, dvs, q_out, r_out;
    logic [32:0] shifted, diff;
    logic neg_a, neg_b, neg_q, neg_r;
    assign neg_a   = !cur.op[0] && a[l][31];
    assign neg_b   = !cur.op[0] && b[l][31];
    assign shifted = {rem, quo[31]};
    assign diff    = shifted - {1'b0, dvs};
    always_ff @(posedge clk) begin
      if (state == START) begin
        quo   <= neg_a ? -a[l] : a[l];
        dvs   <= neg_b ? -b[l] : b[l];
        rem   <= '0;
        neg_q <= (neg_a ^ neg_b) && b[l] != '0;
        neg_r <= neg_a;
      end else if (state == STEP) begin
        quo <= {quo[30:0], !diff[32]};
        rem <= diff[32] ? shifted[31:0] : diff[31:0];
      end
    end
    assign q_out       = neg_q ? -quo : quo;
    assign r_out       = neg_r ? -rem : rem;
    assign out_data[l] = cur.op[1] ? r_out : q_out;
  end

  assign out_valid = state == DONE;
  assign out_warp  = cur.warp;
  assign out_mask  = cur.mask;
  assign out_rd    = cur.rd;
endmodule
