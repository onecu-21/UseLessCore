// Iterative integer divider for DIV, DIVU, REM, REMU and their W forms.
//
// Restoring division on absolute values, BITS quotient bits per cycle.
// Leading zeros of the dividend are skipped, so small numbers are fast; the
// worst case is 64/BITS + 3 cycles from start to done. The result stays until
// `take`, and a new operation may start in that same cycle. BITS must divide 64.
module rv_div #(
    parameter int unsigned BITS = 1
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        start,      // while not busy, or with take
    input  logic        kill,       // drop the running operation
    input  logic        is_signed,
    input  logic        rem,
    input  logic        w,
    input  logic [63:0] a,
    input  logic [63:0] b,
    output logic        busy,
    output logic        done,
    input  logic        take,
    output logic [63:0] result
);
  typedef enum logic [2:0] {IDLE, PREP, RUN, FIX, DONE} state_e;
  state_e state;

  // quo holds the rest of the dividend above the quotient bits found so far.
  logic [63:0] quo, rmd, dvs, quo_n, rmd_n;
  logic neg, neg_q, neg_r, rem_q, w_q;
  logic [6:0] steps, lz, lz_steps;

  logic [63:0] a_ext, b_ext;
  logic a_neg, b_neg;
  always_comb begin
    a_ext = a;
    b_ext = b;
    if (w) begin
      a_ext = {{32{is_signed && a[31]}}, a[31:0]};
      b_ext = {{32{is_signed && b[31]}}, b[31:0]};
    end
    a_neg = is_signed && a_ext[63];
    b_neg = is_signed && b_ext[63];
  end

  always_comb begin
    lz = 7'd64;
    for (int i = 0; i < 64; i++) if (quo[i]) lz = 7'd63 - 7'(i);
  end
  assign lz_steps = lz / 7'(BITS);

  always_comb begin
    logic [64:0] cur, diff;
    quo_n = quo;
    rmd_n = rmd;
    cur   = '0;
    diff  = '0;
    // rmd < dvs always holds, so bit 64 of the difference is its sign.
    for (int i = 0; i < BITS; i++) begin
      cur   = {rmd_n, quo_n[63]};
      diff  = cur - {1'b0, dvs};
      quo_n = {quo_n[62:0], !diff[64]};
      rmd_n = quo_n[0] ? diff[63:0] : cur[63:0];
    end
  end

  logic [63:0] mag, fixed;
  assign neg   = rem_q ? neg_r : neg_q;
  assign mag   = rem_q ? rmd : quo;
  assign fixed = neg ? -mag : mag;

  assign busy = state != IDLE;
  assign done = state == DONE;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) state <= IDLE;
    else if (start) state <= PREP;
    else if (kill) state <= IDLE;
    else begin
      case (state)
        PREP:    state <= dvs == '0 || quo == '0 ? FIX : RUN;
        RUN:     if (steps == 7'd1) state <= FIX;
        FIX:     state <= DONE;
        DONE:    if (take) state <= IDLE;
        default: ;
      endcase
    end
  end

  always_ff @(posedge clk) begin
    if (start) begin
      quo   <= a_neg ? -a_ext : a_ext;
      dvs   <= b_neg ? -b_ext : b_ext;
      rmd   <= '0;
      neg_q <= (a_neg ^ b_neg) && b_ext != '0;
      neg_r <= a_neg;
      rem_q <= rem;
      w_q   <= w;
    end
    case (state)
      PREP: begin
        steps <= 7'(64 / BITS) - lz_steps;
        quo   <= quo << (lz_steps * 7'(BITS));
        // Division by zero: all ones, and the dividend as the remainder
        if (dvs == '0) begin
          quo <= '1;
          rmd <= quo;
        end
      end
      RUN: begin
        steps <= steps - 7'd1;
        quo   <= quo_n;
        rmd   <= rmd_n;
      end
      FIX:     result <= w_q ? {{32{fixed[31]}}, fixed[31:0]} : fixed;
      default: ;
    endcase
  end

  assert property (@(posedge clk) disable iff (!rst_n) start |-> !busy || (done && take));
endmodule
