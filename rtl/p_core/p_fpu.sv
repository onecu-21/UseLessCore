// P-core floating-point unit, behind its own issue port.
//
// Pipelined operations take five cycles, one can start in every cycle.
// Divisions and square roots run one at a time beside them; their result uses a
// free slot at the end of the pipeline. next_valid announces a result two
// cycles ahead, just in time for the bypass.
module p_fpu
  import rv_fp_pkg::fflags_t;
  import p_pkg::*;
#(
    parameter bit DIV = 1'b1  // divides and takes square roots
) (
    input  logic        clk,
    input  logic        rst_n,
    input  flush_t      flush,
    input  rob_id_t     rob_head,

    input  logic        valid,
    input  iq_tag_t     tag,
    input  fp_op_t      op,
    input  logic [63:0] a,
    input  logic [63:0] b,
    input  logic [63:0] c,
    output logic        div_busy,

    output logic        next_valid,
    output preg_t       next_pdst,
    output logic        res_valid,
    output iq_tag_t     res_tag,
    output logic [63:0] res_data,
    output fflags_t     res_flags
);
  logic [5:1] v, is_div;
  iq_tag_t t[1:5];
  iq_tag_t div_tag, next_tag;
  logic div_start, div_done, div_grant;
  logic [63:0] pipe_data, div_data;
  fflags_t pipe_flags, div_flags;

  assign div_start  = valid && tag.div && !killed(flush, tag.rob, rob_head);
  // One result in stage 4 or 5 is the one that waits here.
  assign div_grant  = div_done && !v[3] && !(v[4] && is_div[4]) && !(v[5] && is_div[5]);
  assign next_tag   = v[3] ? t[3] : div_tag;
  assign next_valid = (v[3] || div_grant) && next_tag.rd_we;
  assign next_pdst  = next_tag.pdst;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) v <= '0;
    else begin
      v[1] <= valid && !tag.div && !killed(flush, tag.rob, rob_head);
      v[2] <= v[1] && !killed(flush, t[1].rob, rob_head);
      v[3] <= v[2] && !killed(flush, t[2].rob, rob_head);
      v[4] <= (v[3] || div_grant) && !killed(flush, next_tag.rob, rob_head);
      v[5] <= v[4] && !killed(flush, t[4].rob, rob_head);
    end
  end
  always_ff @(posedge clk) begin
    t[1]   <= tag;
    t[2]   <= t[1];
    t[3]   <= t[2];
    t[4]   <= next_tag;
    t[5]   <= t[4];
    is_div <= {is_div[4], !v[3], 3'b0};
    if (div_start) div_tag <= tag;
  end

  logic need_prod, skip, odd;
  logic [52:0] man_a, man_b;
  rv_fpu u_fpu (
      .clk, .hold(1'b0), .prod_in('0), .need_prod, .man_a, .man_b, .skip, .odd, .instr(op.instr), .rm(op.rm), .a, .b, .c, .result(pipe_data), .flags(pipe_flags)
  );
  if (DIV) begin : g_div
    rv_fdiv u_fdiv (
        .clk, .rst_n, .start(div_start), .kill(killed(flush, div_tag.rob, rob_head)),
        .is_sqrt(op.instr[30]), .d(op.instr[25]), .rm(op.rm), .a, .b,
        .busy(div_busy), .done(div_done), .take(v[5] && is_div[5]),
        .result(div_data), .flags(div_flags)
    );
  end else begin : g_no_div
    assign div_busy  = 1'b0;
    assign div_done  = 1'b0;
    assign div_data  = '0;
    assign div_flags = '0;
    assert property (@(posedge clk) disable iff (!rst_n) !div_start);
  end

  assign res_valid = v[5];
  assign res_tag   = t[5];
  assign res_data  = is_div[5] ? div_data : pipe_data;
  assign res_flags = is_div[5] ? div_flags : pipe_flags;

  logic unused;
  assign unused = &{1'b0, is_div[3:1], need_prod, skip, odd, man_a, man_b};
endmodule
