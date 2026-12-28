// P-core decode: DW instructions per cycle. Corrects predictions that can be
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

    input  logic [DW-1:0] in_valid,
    input  finstr_t [DW-1:0] in,
    output logic [$clog2(DW+1)-1:0] pop_n,
    input  logic          out_room,   // space for DW
    output logic [DW-1:0] push,
    output dop_t [DW-1:0] out,

    // Registered: takes effect in the cycle after the instruction is decoded
    output logic          redirect,
    output redirect_t     redirect_to,
    output train_t        train       // direct jumps that fetch did not know
);
  dec_t [DW-1:0] raw, d;
  logic [DW-1:0] call, ret, fix, take, jal;
  logic [DW-1:0][31:0] instr;
  logic [DW-1:0][63:0] seq, direct, fix_pc;

  // a + b == s, without a carry chain
  function automatic logic adds_to(input logic [63:0] a, input logic [63:0] b,
                                   input logic [63:0] s);
    return (a ^ b ^ s) == {(a[62:0] & b[62:0]) | ((a[62:0] | b[62:0]) & ~s[62:0]), 1'b0};
  endfunction

  for (genvar i = 0; i < DW; i++) begin : g_dec
    assign instr[i] = in[i].instr;
    rv_decoder u_dec (.instr(instr[i]), .dec(raw[i]));

    always_comb begin
      d[i] = raw[i];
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
    assign jal[i] = d[i].jal;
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

  // Nothing after a corrected instruction. Returns are always corrected here,
  // so only the first one of a group needs the stack.
  logic go;
  logic [$clog2(DW)-1:0] s;  // the instruction that is corrected
  always_comb begin
    go      = out_room && !redirect && !flush;
    pop_n   = '0;
    s       = '0;
    ret_ptr = in[DW-1].bp.ras;
    for (int i = 0; i < DW; i++) begin
      if (i > 0 && fix[(i+DW-1)%DW]) go = 1'b0;
      go      = go && in_valid[i];
      take[i] = go;
      push[i] = go && !in[i].refetch;
      if (go) pop_n = ($clog2(DW + 1))'(i + 1);
    end
    for (int i = DW - 1; i >= 0; i--) begin
      if (fix[i]) s = ($clog2(DW))'(i);
      if (ret[i]) ret_ptr = in[i].bp.ras;
    end
  end
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) redirect <= 1'b0;
    else redirect <= (take & fix) != '0;
  end
  always_ff @(posedge clk) begin
    redirect_to.pc      <= fix_pc[s];
    redirect_to.restore <= 1'b1;
    redirect_to.ghr     <= d[s].branch ? {ghr_at(in[s].bp) << 1} | ghr_t'(1) : ghr_at(in[s].bp);
    redirect_to.ras     <= call[s] ? in[s].bp.ras + 1'b1 : ret[s] ? in[s].bp.ras - 1'b1 : in[s].bp.ras;
    redirect_to.call    <= call[s];
    redirect_to.link    <= seq[s][63:1];
    redirect_to.nopred  <= in[s].refetch;
    train.valid  <= (take & fix & jal) != '0;
    train.kind   <= call[s] ? BR_CALL : BR_JUMP;
    train.taken  <= 1'b1;
    train.miss   <= 1'b1;
    train.pc     <= in[s].pc[63:1] + 63'(!in[s].rvc);
    train.target <= fix_pc[s][63:1];
    train.bp     <= in[s].bp;
  end
endmodule
