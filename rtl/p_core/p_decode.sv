// P-core decode: two instructions per cycle. Corrects predictions that can be
// checked without register values, and returns that fetch did not know.
module p_decode
  import rv_pkg::*;
  import p_pkg::*;
(
    input  logic          clk,
    input  logic          rst_n,
    input  logic          flush,      // from the back end
    output ras_ptr_t      ret_ptr,    // entry of the return address stack
    input  logic [63:1]   ret_addr,

    input  logic [1:0]    in_valid,
    input  finstr_t [1:0] in,
    output logic [1:0]    pop_n,
    input  logic          out_room,   // space for two
    output logic [1:0]    push_n,
    output dop_t [1:0]    out,

    // Registered: takes effect in the cycle after the instruction is decoded
    output logic          redirect,
    output redirect_t     redirect_to,
    output train_t        train       // direct jumps that fetch did not know
);
  dec_t [1:0] raw, d;
  logic [1:0] call, ret, fix, take;
  logic [1:0][31:0] instr;
  logic [1:0][63:0] seq, direct, fix_pc;
  logic take0, take1;

  // a + b == s, without a carry chain
  function automatic logic adds_to(input logic [63:0] a, input logic [63:0] b,
                                   input logic [63:0] s);
    return (a ^ b ^ s) == {(a[62:0] & b[62:0]) | ((a[62:0] | b[62:0]) & ~s[62:0]), 1'b0};
  endfunction

  for (genvar i = 0; i < 2; i++) begin : g_dec
    assign instr[i] = in[i].instr;
    rv_decoder u_dec (.instr(instr[i]), .dec(raw[i]));

    always_comb begin
      d[i] = raw[i];
      if (in[i].bad) begin
        d[i]         = '0;
        d[i].illegal = 1'b1;
      end
      if (in[i].err || in[i].refetch) d[i] = '0;
      seq[i]    = in[i].pc + (in[i].rvc ? 64'd2 : 64'd4);
      direct[i] = in[i].pc + d[i].imm;
      call[i]   = d[i].jal && jump_kind(instr[i]) == BR_CALL;

      // The next pc that fetch should have used, as far as decode can tell.
      // An unpredicted jump always restarts fetch, even if it goes to the next
      // instruction.
      if (in[i].refetch) begin
        fix_pc[i] = in[i].pc;
        fix[i]    = 1'b1;
      end else if (d[i].jal || (d[i].branch && in[i].pred_taken)) begin
        fix_pc[i] = {direct[i][63:1], 1'b0};
        fix[i]    = !in[i].pred_taken || !adds_to(in[i].pc, d[i].imm, in[i].pred_target);
      end else if (ret[i]) begin
        fix_pc[i] = {ret_addr, 1'b0};
        fix[i]    = 1'b1;
      end else if (d[i].jalr) begin
        fix_pc[i] = in[i].pred_taken ? in[i].pred_target : seq[i];
        fix[i]    = 1'b0;
      end else begin
        fix_pc[i] = seq[i];
        fix[i]    = in[i].pred_taken;
      end
    end
    assign ret[i] = raw[i].jalr && jump_kind(instr[i]) == BR_RET && !in[i].pred_taken
                 && !in[i].err && !in[i].refetch;
    always_comb begin
      out[i].u.pc         = in[i].pc;
      out[i].u.instr      = instr[i];
      out[i].u.rvc        = in[i].rvc;
      out[i].u.raw        = in[i].raw;
      out[i].u.fetch_err  = in[i].err;
      out[i].u.err_second = in[i].err_second;
      out[i].u.page_fault = in[i].page_fault;
      out[i].u.dec        = d[i];
      out[i].u.pred_next  = fix_pc[i];
      out[i].bp           = in[i].bp;
    end
  end

  // Nothing after a corrected instruction, and one lookup in the stack
  assign take0   = in_valid[0] && out_room && !redirect && !flush;
  assign take1   = take0 && in_valid[1] && !fix[0] && ret != 2'b11;
  assign take    = {take1, take0};
  assign pop_n   = 2'(take[0]) + 2'(take[1]);
  assign push_n  = 2'(take[0] && !in[0].refetch) + 2'(take[1] && !in[1].refetch);
  assign ret_ptr = ret[0] ? in[0].bp.ras : in[1].bp.ras;

  logic s;  // the instruction that is corrected
  assign s = !(take[0] && fix[0]);
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) redirect <= 1'b0;
    else redirect <= (take[0] && fix[0]) || (take[1] && fix[1]);
  end
  always_ff @(posedge clk) begin
    redirect_to.pc      <= fix_pc[s];
    redirect_to.restore <= 1'b1;
    redirect_to.ghr     <= d[s].branch ? {ghr_at(in[s].bp) << 1} | ghr_t'(1) : ghr_at(in[s].bp);
    redirect_to.ras     <= call[s] ? in[s].bp.ras + 1'b1 : ret[s] ? in[s].bp.ras - 1'b1 : in[s].bp.ras;
    redirect_to.call    <= call[s];
    redirect_to.link    <= seq[s][63:1];
    redirect_to.nopred  <= in[s].refetch;
    train.valid  <= (take[0] && fix[0] && d[0].jal) || (take[1] && fix[1] && !fix[0] && d[1].jal);
    train.kind   <= call[s] ? BR_CALL : BR_JUMP;
    train.taken  <= 1'b1;
    train.miss   <= 1'b1;
    train.pc     <= in[s].pc[63:1] + 63'(!in[s].rvc);
    train.target <= fix_pc[s][63:1];
    train.bp     <= in[s].bp;
  end
endmodule
