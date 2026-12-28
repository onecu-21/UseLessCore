// P-core decode: two instructions per cycle. Corrects predictions that can be
// checked without register values, and predicts returns with an address stack.
module p_decode
  import rv_pkg::*;
  import p_pkg::*;
(
    input  logic          clk,
    input  logic          rst_n,
    input  logic          flush,      // from the back end
    input  ras_ptr_t      flush_ras,
    input  logic          flush_ras_valid,

    input  logic [1:0]    in_valid,
    input  finstr_t [1:0] in,
    output logic [1:0]    pop_n,
    input  logic          out_room,   // space for two
    output logic [1:0]    push_n,
    output uop_t [1:0]    out,

    // Registered: takes effect in the cycle after the instruction is decoded
    output logic          redirect,
    output logic [63:0]   redirect_pc,
    output ghr_t          redirect_ghr,
    output logic          redirect_nopred,
    output train_t        train       // direct jumps that fetch did not know
);
  dec_t [1:0] raw, d;
  logic [1:0] call, ret, fix, take, c_bad;
  logic [1:0][31:0] c_instr, instr;
  logic [1:0][63:0] seq, direct, fix_pc;
  logic [63:0] ras[RAS_DEPTH];
  ras_ptr_t ras_ptr, ras_next;
  logic sel, take0, take1;

  function automatic logic is_link(input logic [4:0] r);
    return r == 5'd1 || r == 5'd5;
  endfunction

  for (genvar i = 0; i < 2; i++) begin : g_dec
    rv_cexp #(.EXT_D(1'b1)) u_cexp (
        .c(in[i].instr[15:0]), .instr(c_instr[i]), .illegal(c_bad[i]));
    assign instr[i] = in[i].rvc ? c_instr[i] : in[i].instr;
    rv_decoder #(
        .EXT_A(1'b1), .EXT_F(1'b1), .EXT_S(1'b1)
    ) u_dec (.instr(instr[i]), .dec(raw[i]));

    always_comb begin
      d[i] = raw[i];
      if (in[i].rvc && c_bad[i]) begin
        d[i]         = '0;
        d[i].illegal = 1'b1;
      end
      if (in[i].err || in[i].refetch) d[i] = '0;
      seq[i]    = in[i].pc + (in[i].rvc ? 64'd2 : 64'd4);
      direct[i] = in[i].pc + d[i].imm;
      call[i]   = (d[i].jal || d[i].jalr) && is_link(instr[i][11:7]);
      ret[i]    = d[i].jalr && !call[i] && is_link(instr[i][19:15]);

      // The next pc that fetch should have used, as far as decode can tell.
      fix_pc[i] = in[i].pred_taken ? in[i].pred_target : seq[i];
      if (d[i].jal || (d[i].branch && in[i].pred_taken)) fix_pc[i] = {direct[i][63:1], 1'b0};
      else if (ret[i]) fix_pc[i] = ras[ras_ptr];
      else if (!d[i].jalr) fix_pc[i] = seq[i];
      fix[i] = fix_pc[i] != (in[i].pred_taken ? in[i].pred_target : seq[i]);
      if (in[i].refetch) begin
        fix_pc[i] = in[i].pc;
        fix[i]    = 1'b1;
      end
    end
    always_comb begin
      out[i].pc        = in[i].pc;
      out[i].instr     = instr[i];
      out[i].rvc       = in[i].rvc;
      out[i].raw       = in[i].instr[15:0];
      out[i].fetch_err = in[i].err;
      out[i].err_second = in[i].err_second;
      out[i].page_fault = in[i].page_fault;
      out[i].dec       = d[i];
      out[i].pred_next = fix_pc[i];
      out[i].ghr       = in[i].ghr;
      out[i].ctr       = in[i].ctr;
      out[i].ras_ptr   = i == 0 && sel ? ras_ptr : ras_next;
    end
  end

  // One stack operation per cycle, and nothing after a corrected instruction.
  assign take0   = in_valid[0] && out_room && !redirect && !flush;
  assign take1   = take0 && in_valid[1] && !fix[0]
                && !((call[0] || ret[0]) && (call[1] || ret[1]));
  assign take    = {take1, take0};
  assign pop_n   = 2'(take[0]) + 2'(take[1]);
  assign push_n  = 2'(take[0] && !in[0].refetch) + 2'(take[1] && !in[1].refetch);
  assign sel     = take[1] && !(call[0] || ret[0]) && (call[1] || ret[1]);

  // ras_ptr points at the top entry.
  always_comb begin
    ras_next = ras_ptr;
    if (take[0] && call[0] || sel && call[1]) ras_next = ras_ptr + 1'b1;
    if (take[0] && ret[0] || sel && ret[1]) ras_next = ras_ptr - 1'b1;
  end

  always_ff @(posedge clk) begin
    if (take[0] && call[0] || sel && call[1]) ras[ras_next] <= seq[sel];
  end

  logic fix_sel;
  assign fix_sel = !(take[0] && fix[0]);
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      redirect <= 1'b0;
      ras_ptr  <= '0;
    end else begin
      redirect <= (take[0] && fix[0]) || (take[1] && fix[1]);
      if (flush) begin
        if (flush_ras_valid) ras_ptr <= flush_ras;
      end else ras_ptr <= ras_next;
    end
  end
  always_ff @(posedge clk) begin
    redirect_pc  <= fix_pc[fix_sel];
    redirect_ghr <= d[fix_sel].branch ? {in[fix_sel].ghr[GHR_W-2:0], 1'b1} : in[fix_sel].ghr;
    redirect_nopred <= in[fix_sel].refetch;
    train        <= '0;
    train.valid  <= (take[0] && fix[0] && d[0].jal) || (take[1] && fix[1] && !fix[0] && d[1].jal);
    train.taken  <= 1'b1;
    train.pc     <= in[fix_sel].pc[63:1] + 63'(!in[fix_sel].rvc);
    train.target <= fix_pc[fix_sel][63:1];
  end
endmodule
