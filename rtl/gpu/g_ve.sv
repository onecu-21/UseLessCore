// Vector engine: WARPS groups of LANES threads. Every thread has its own program
// counter, 64 registers and three predicates.
//
// Of the threads in a warp, those with the lowest PC run together. The compiler
// puts the code after an `if` or a loop behind it, so threads that went separate
// ways wait there for the others and go on together. No special instructions are
// needed. A thread must not wait in a loop for another thread of its warp.
//
// A warp has one instruction in the pipeline at a time, so there are no hazards
// and no forwarding. The pipeline has eight stages: with eight warps ready, an
// instruction starts in every cycle.
//
//   S  choose a warp, read its PCs        D  decode, read the registers
//   P  find the lowest PC                 X  calculate, look at the guard
//   F  ask the instruction cache          Y  check for faults
//   I  wait for the instruction           W  write the PCs
//
// All results go from X through g_pipe. It writes the registers before the warp can
// read them, although the warp goes on after W. Memory accesses and divisions leave
// the pipeline in W, and their warp runs again when they are complete. They use
// g_pipe and the write port in cycles without another instruction; these exist,
// because their warps are not in the pipeline.
module g_ve
  import g_pkg::*;
#(
    parameter int unsigned WARPS = 8,   // power of two, at least 2
    parameter int unsigned LANES = 8,   // power of two, 2 to 16
    parameter logic [31:0] MEM_BASE = 32'h8000_0000,  // aligned to the size
    parameter int unsigned MEM_BITS = 23,             // log2 of the size
    localparam int unsigned WarpW = $clog2(WARPS),
    localparam int unsigned LaneW = $clog2(LANES)
) (
    input  logic                    clk,
    input  logic                    rst_n,
    input  logic [31:0]             hart_base,   // number of the first hardware thread

    // New threads: a warp starts when both are high.
    input  logic                    start_valid,
    output logic                    start_ready,
    input  logic [31:0]             start_pc,
    input  logic [31:0]             start_gid,   // of the first lane, a multiple of LANES
    input  logic [LANES-1:0]        start_mask,  // not zero
    input  logic [31:0]             arg,
    input  logic [31:0]             count,
    output logic                    idle,

    output logic                    i_req_valid,
    input  logic                    i_req_ready,
    output logic                    i_req_err,
    output logic [31:0]             i_req_addr,
    input  logic                    i_rsp_valid,
    input  logic                    i_rsp_err,
    input  logic [63:0]             i_rsp_data,

    output logic                    d_req_valid,
    input  logic                    d_req_ready,
    output logic                    d_req_we,
    output logic [31:0]             d_req_addr,
    output logic [63:0]             d_req_wdata,
    output logic [7:0]              d_req_wstrb,
    input  logic                    d_rsp_valid,
    input  logic [15:0][31:0]       d_rsp_line,

    // A fault ends the threads that caused it.
    output fault_e                  fault,
    output logic [31:0]             fault_pc,
    output logic [31:0]             fault_gid,   // of the first of these threads

    // For counters and tests
    output logic                    trace_valid,
    output logic [WarpW-1:0]        trace_warp,
    output logic [31:0]             trace_gid,
    output logic [31:0]             trace_pc,
    output logic [LANES-1:0]        trace_mask,
    output logic [LANES-1:0]        trace_fault,
    output logic [LANES-1:0]        trace_mem,    // lanes whose memory access happens now
    output logic [LANES-1:0]        trace_wr,
    output logic [WarpW-1:0]        trace_wr_warp,
    output logic [5:0]              trace_wr_rd,
    output logic [LANES-1:0][31:0]  trace_wr_data
);
  // ---------------------------------------------------------- state of the warps
  logic [WARPS-1:0][LANES-1:0] alive;
  logic [WARPS-1:0] ready;          // may enter the pipeline
  logic [WARPS-1:0][31:0] gid;      // of lane 0
  logic [WARPS-1:0][LANES-1:0][3:1] preds;
  logic [31:0] cycle;

  logic w_valid;
  logic [WarpW-1:0] w_warp;

  // -------------------------------------------------------------- S: choose a warp
  logic s_go, p_valid, p_go, f_valid, f_go;
  logic [WarpW-1:0] s_warp, s_last, p_warp, f_warp;
  always_comb begin
    logic [WarpW-1:0] w;
    s_warp = '0;
    for (int k = WARPS; k >= 1; k--) begin  // the one after the last choice goes first
      w = s_last + WarpW'(k);
      if (ready[w]) s_warp = w;
    end
  end
  assign s_go = ready != '0 && (!p_valid || p_go);

  // PCs, without the three low bits. A new warp starts in a cycle without W.
  logic [LANES-1:0][31:3] p_pcs, w_npc;
  logic [LANES-1:0] pc_we;
  logic [WarpW-1:0] free_warp, pc_warp;
  logic start;
  always_comb begin
    free_warp   = '0;
    start_ready = 1'b0;
    for (int w = WARPS - 1; w >= 0; w--) begin
      if (alive[w] == '0) begin
        free_warp   = WarpW'(w);
        start_ready = !w_valid;
      end
    end
  end
  assign start   = start_valid && start_ready;
  assign pc_warp = w_valid ? w_warp : free_warp;
  assign pc_we   = w_valid ? trace_mask : {LANES{start}};
  rv_ram #(
      .DEPTH(WARPS), .WIDTH(LANES * 29), .WE_W(LANES)
  ) u_pcs (
      .clk, .re(s_go), .raddr(s_warp), .rdata(p_pcs),
      .we(pc_we), .waddr(pc_warp), .wdata(w_valid ? w_npc : {LANES{start_pc[31:3]}})
  );

  // -------------------------------------------------------- P: find the lowest PC
  // A tournament: every node holds the lower PC and the lanes that have it.
  logic [LANES-1:0][31:3] n_pc;
  logic [LANES-1:0][LANES-1:0] n_mask;
  logic [LANES-1:0] n_any;
  always_comb begin
    logic lt, eq, use_a, use_b;
    for (int l = 0; l < LANES; l++) begin
      n_any[l]  = alive[p_warp][l];
      n_pc[l]   = p_pcs[l];
      n_mask[l] = LANES'(alive[p_warp][l]) << l;
    end
    for (int d = LANES / 2; d >= 1; d = d / 2) begin
      for (int l = 0; l < d; l++) begin
        lt        = n_pc[l] < n_pc[l+d];
        eq        = n_pc[l] == n_pc[l+d];
        use_a     = n_any[l] && (!n_any[l+d] || lt || eq);
        use_b     = n_any[l+d] && (!n_any[l] || !lt);
        n_any[l]  = n_any[l] || n_any[l+d];
        n_pc[l]   = use_a ? n_pc[l] : n_pc[l+d];
        n_mask[l] = (use_a ? n_mask[l] : '0) | (use_b ? n_mask[l+d] : '0);
      end
    end
  end
  assign p_go = p_valid && (!f_valid || f_go);

  // --------------------------------------------------------------- F, I: fetch
  logic i_valid;
  logic [31:3] f_pc, i_pc, d_pc;
  logic [LANES-1:0] f_mask, i_mask, d_mask;
  logic [WarpW-1:0] i_warp, d_warp;
  logic d_valid, d_err;
  logic [63:0] d_instr;
  assign i_req_valid = f_valid;
  assign i_req_addr  = {f_pc, 3'b0};
  assign i_req_err   = f_pc[31:MEM_BITS] != MEM_BASE[31:MEM_BITS];
  assign f_go        = f_valid && i_req_ready;

  // ------------------------------------------------- D: decode, read registers
  dec_t d_dec, x_dec, y_dec, w_dec;
  logic [2:0][LANES-1:0][31:0] x_r;
  logic [LANES-1:0][31:0] rf_wdata;
  logic [LANES-1:0] rf_we;
  logic [WarpW-1:0] rf_warp;
  logic [5:0] rf_rd;
  logic [2:0][5:0] d_rs;
  assign d_rs = {d_instr[37:32], d_instr[26:21], d_instr[20:15]};
  g_decode u_decode (.instr(d_instr), .dec(d_dec));
  for (genvar i = 0; i < 3; i++) begin : g_rf
    rv_ram #(
        .DEPTH(WARPS * 64), .WIDTH(LANES * 32), .WE_W(LANES)
    ) u_rf (
        .clk, .re(d_valid), .raddr({d_warp, d_rs[i]}), .rdata(x_r[i]),
        .we(rf_we), .waddr({rf_warp, rf_rd}), .wdata(rf_wdata)
    );
  end

  // -------------------------------------------------------------- X: calculate
  logic x_valid, x_err;
  logic [WarpW-1:0] x_warp;
  logic [31:3] x_pc, x_next;
  logic [31:0] x_target;
  logic [LANES-1:0] x_mask, x_on, x_flag;
  logic [LANES-1:0][31:0] x_a, x_b, x_c, x_sum, x_alu, x_value;
  assign x_next   = x_pc + 1'b1;
  assign x_target = {x_pc, 3'b0} + x_dec.imm;
  for (genvar l = 0; l < LANES; l++) begin : g_lanes
    logic [3:0] p;
    assign p       = {preds[x_warp][l], 1'b1};
    assign x_on[l] = x_mask[l] && (p[x_dec.guard[1:0]] ^ x_dec.guard[2]);

    // Operands, with their signs changed if the instruction says so
    logic [31:0] b, c;
    assign b      = x_dec.use_imm ? x_dec.imm : x_r[1][l];
    assign c      = x_dec.use_imm ? x_r[1][l] : x_r[2][l];
    assign x_a[l] = {(x_r[0][l][31] && !x_dec.abs[0]) ^ x_dec.neg[0], x_r[0][l][30:0]};
    assign x_b[l] = {(b[31] && !x_dec.abs[1]) ^ x_dec.neg[1], b[30:0]};
    assign x_c[l] = {c[31] ^ x_dec.neg[2], c[30:0]};
    g_lane u_lane (
        .alu(x_dec.alu), .sub(x_dec.sub), .is_unsigned(x_dec.cmp_u), .is_float(x_dec.cmp_f),
        .a(x_a[l]), .b(x_b[l]), .sum(x_sum[l]), .flag(x_flag[l]), .result(x_alu[l])
    );
    always_comb begin
      x_value[l] = x_alu[l];
      if (x_dec.sel) x_value[l] = p[x_dec.sub[1:0]] ^ x_dec.sub[2] ? x_a[l] : x_b[l];
      if (x_dec.movs) begin
        case (sreg_e'(x_dec.sub))
          SR_THREAD: x_value[l] = {gid[x_warp][31:LaneW], LaneW'(l)};
          SR_ARG:    x_value[l] = arg;
          SR_COUNT:  x_value[l] = count;
          SR_HART:   x_value[l] = hart_base + 32'({x_warp, LaneW'(l)});
          default:   x_value[l] = cycle;
        endcase
      end
    end
  end

  // The arithmetic pipeline. The divider sends its results through it.
  typedef struct packed {
    logic             last;   // the warp waits for this
    logic [WarpW-1:0] warp;
    logic [LANES-1:0] mask;
    logic [5:0]       rd;
  } pmeta_t;
  logic x_pipe, v_valid, v_ready, v_fp, z_valid;
  logic [WarpW-1:0] v_warp;
  logic [LANES-1:0] v_mask, v_special, v_sign;
  logic [5:0] v_rd;
  logic [LANES-1:0][31:0] v_data, z_data;
  logic [LANES-1:0][9:0] v_exp;
  pmeta_t z;
  fop_t raw_op;
  always_comb begin
    raw_op     = '0;
    raw_op.raw = 1'b1;
  end
  assign x_pipe  = x_valid && x_dec.pipe && !x_err;
  assign v_ready = !x_pipe;
  g_pipe #(
      .LANES(LANES), .META_W($bits(pmeta_t))
  ) u_pipe (
      .clk, .rst_n, .in_valid(x_pipe || v_valid), .in_op(x_pipe ? x_dec.fop : raw_op),
      .in_meta(x_pipe ? {1'b0, x_warp, x_on, x_dec.rd} : {1'b1, v_warp, v_mask, v_rd}),
      .in_value(x_value), .in_a(x_pipe ? x_a : v_data), .in_b(x_b), .in_c(x_c),
      .in_special(v_fp ? v_special : '1), .in_sign(v_sign), .in_exp(v_exp),
      .out_valid(z_valid), .out_meta(z), .out_data(z_data)
  );

  // ------------------------------------------------------- Y: check for faults
  logic y_valid, y_err;
  logic [WarpW-1:0] y_warp;
  logic [31:3] y_pc, y_next, w_pc;
  logic [31:0] y_target;
  logic [LANES-1:0] y_mask, y_on, y_flag, y_bad, w_mask, w_on, w_bad;
  logic [LANES-1:0][31:0] y_a, y_b, y_sum, w_a, w_b, w_sum;
  fault_e y_cause, w_cause;
  always_comb begin
    y_cause = FAULT_NONE;
    if (y_err) y_cause = FAULT_FETCH;
    else if (y_dec.illegal) y_cause = FAULT_ILLEGAL;
    else if (y_dec.load) y_cause = FAULT_LOAD;
    else if (y_dec.store) y_cause = FAULT_STORE;
    else if (y_dec.br) y_cause = FAULT_TARGET;
    for (int l = 0; l < LANES; l++) begin
      case (y_cause)
        FAULT_NONE:   y_bad[l] = 1'b0;
        FAULT_TARGET: y_bad[l] = y_on[l] && y_target[2:0] != '0;
        FAULT_LOAD, FAULT_STORE:
        y_bad[l] = y_on[l] && (y_sum[l][31:MEM_BITS] != MEM_BASE[31:MEM_BITS]
                               || (y_dec.sub[0] && y_sum[l][0]) || (y_dec.sub[1] && y_sum[l][1:0] != '0));
        default:      y_bad[l] = y_mask[l];  // no matter what the guard says
      endcase
    end
  end

  // ------------------------------------------------------------- W: write back
  logic w_long, l_valid, l_ready, l_last, st_done;
  logic [LANES-1:0] w_good, w_alive, l_mask;
  logic [WarpW-1:0] l_warp, st_warp;
  logic [5:0] l_rd;
  logic [LANES-1:0][31:0] l_data;
  assign w_good  = w_on & ~w_bad;
  assign w_alive = alive[w_warp] & ~w_bad & ~(w_dec.quit ? w_good : '0);
  assign w_long  = (w_dec.load || w_dec.store || w_dec.div) && w_good != '0;

  g_lsu #(
      .WARPS(WARPS), .LANES(LANES)
  ) u_lsu (
      .clk, .rst_n,
      .in_valid(w_valid && w_long && !w_dec.div), .in_warp(w_warp), .in_mask(w_good),
      .in_store(w_dec.store), .in_f3(w_dec.sub), .in_rd(w_dec.rd), .in_addr(w_sum), .in_data(w_b),
      .store_done(st_done), .store_warp(st_warp), .trace_mem,
      .out_valid(l_valid), .out_ready(l_ready), .out_warp(l_warp), .out_mask(l_mask), .out_rd(l_rd),
      .out_last(l_last), .out_data(l_data),
      .req_valid(d_req_valid), .req_ready(d_req_ready), .req_we(d_req_we), .req_addr(d_req_addr),
      .req_wdata(d_req_wdata), .req_wstrb(d_req_wstrb), .rsp_valid(d_rsp_valid), .rsp_line(d_rsp_line)
  );
  g_div #(
      .WARPS(WARPS), .LANES(LANES)
  ) u_div (
      .clk, .rst_n,
      .in_valid(w_valid && w_long && w_dec.div), .in_warp(w_warp), .in_mask(w_good), .in_rd(w_dec.rd),
      .in_fp(w_dec.fdiv), .in_op(w_dec.sub[1:0]), .in_sqrt(w_dec.sqrt), .in_a(w_a), .in_b(w_b),
      .out_valid(v_valid), .out_ready(v_ready), .out_fp(v_fp), .out_warp(v_warp), .out_mask(v_mask),
      .out_rd(v_rd), .out_data(v_data), .out_special(v_special), .out_sign(v_sign), .out_exp(v_exp)
  );

  assign l_ready  = !z_valid;
  assign rf_warp  = z_valid ? z.warp : l_warp;
  assign rf_rd    = z_valid ? z.rd : l_rd;
  assign rf_wdata = z_valid ? z_data : l_data;
  assign rf_we    = z_valid ? z.mask : l_valid ? l_mask : '0;

  // ---------------------------------------------------------------- registers
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      alive   <= '0;
      ready   <= '0;
      preds   <= '0;
      cycle   <= '0;
      s_last  <= '0;
      p_valid <= 1'b0;
      f_valid <= 1'b0;
      i_valid <= 1'b0;
      d_valid <= 1'b0;
      x_valid <= 1'b0;
      y_valid <= 1'b0;
      w_valid <= 1'b0;
    end else begin
      cycle <= cycle + 1'b1;
      if (s_go) begin
        s_last        <= s_warp;
        ready[s_warp] <= 1'b0;
      end
      if (st_done) ready[st_warp] <= 1'b1;
      if (l_valid && l_ready && l_last) ready[l_warp] <= 1'b1;
      if (z_valid && z.last) ready[z.warp] <= 1'b1;
      if (w_valid) begin
        alive[w_warp] <= w_alive;
        if (!w_long && w_alive != '0) ready[w_warp] <= 1'b1;
      end
      if (start) begin
        alive[free_warp] <= start_mask;
        ready[free_warp] <= 1'b1;
        preds[free_warp] <= '0;
      end
      if (y_valid && y_dec.pred_we && !y_err)
        for (int l = 0; l < LANES; l++) if (y_on[l]) preds[y_warp][l][y_dec.rd[1:0]] <= y_flag[l];

      if (s_go) p_valid <= 1'b1;
      else if (p_go) p_valid <= 1'b0;
      if (p_go) f_valid <= 1'b1;
      else if (f_go) f_valid <= 1'b0;
      if (f_go) i_valid <= 1'b1;
      else if (i_rsp_valid) i_valid <= 1'b0;
      d_valid <= i_rsp_valid;
      x_valid <= d_valid;
      y_valid <= x_valid;
      w_valid <= y_valid;
    end
  end

  always_ff @(posedge clk) begin
    if (start) gid[free_warp] <= start_gid;
    if (s_go) p_warp <= s_warp;
    if (p_go) begin
      f_warp <= p_warp;
      f_pc   <= n_pc[0];
      f_mask <= n_mask[0];
    end
    if (f_go) begin
      i_warp <= f_warp;
      i_pc   <= f_pc;
      i_mask <= f_mask;
    end
    if (i_rsp_valid) begin
      d_warp  <= i_warp;
      d_pc    <= i_pc;
      d_mask  <= i_mask;
      d_err   <= i_rsp_err;
      d_instr <= i_rsp_data;
    end
    if (d_valid) begin
      x_warp <= d_warp;
      x_pc   <= d_pc;
      x_mask <= d_mask;
      x_err  <= d_err;
      x_dec  <= d_dec;
    end
    if (x_valid) begin
      y_warp   <= x_warp;
      y_pc     <= x_pc;
      y_next   <= x_next;
      y_target <= x_target;
      y_mask   <= x_mask;
      y_on     <= x_on;
      y_flag   <= x_flag;
      y_err    <= x_err;
      y_dec    <= x_dec;
      y_a      <= x_a;
      y_b      <= x_dec.store ? x_c : x_b;
      y_sum    <= x_sum;
    end
    if (y_valid) begin
      w_warp  <= y_warp;
      w_pc    <= y_pc;
      w_mask  <= y_mask;
      w_on    <= y_on;
      w_bad   <= y_bad;
      w_cause <= y_bad != '0 ? y_cause : FAULT_NONE;
      w_dec   <= y_dec;
      w_a     <= y_a;
      w_b     <= y_b;
      w_sum   <= y_sum;
      for (int l = 0; l < LANES; l++) w_npc[l] <= y_dec.br && y_on[l] ? y_target[31:3] : y_next;
    end
  end

  assign idle      = alive == '0;
  assign fault     = w_valid ? w_cause : FAULT_NONE;
  assign fault_pc  = {w_pc, 3'b0};
  always_comb begin
    fault_gid = '0;
    for (int l = LANES - 1; l >= 0; l--) if (w_bad[l]) fault_gid = {gid[w_warp][31:LaneW], LaneW'(l)};
  end

  assign trace_valid   = w_valid;
  assign trace_warp    = w_warp;
  assign trace_gid     = gid[w_warp];
  assign trace_pc      = {w_pc, 3'b0};
  assign trace_mask    = w_mask;
  assign trace_fault   = w_bad;
  assign trace_wr      = rf_we;
  assign trace_wr_warp = rf_warp;
  assign trace_wr_rd   = rf_rd;
  assign trace_wr_data = rf_wdata;

  logic unused;
  assign unused = &{1'b0, start_pc[2:0], x_dec, y_dec, w_dec};

  assert property (@(posedge clk) disable iff (!rst_n) i_rsp_valid |-> i_valid);
  assert property (@(posedge clk) disable iff (!rst_n) p_valid |-> alive[p_warp] != '0);
  assert property (@(posedge clk) disable iff (!rst_n) f_go |-> !i_valid || i_rsp_valid);
  // The registers are written before the warp reads them again.
  assert property (@(posedge clk) disable iff (!rst_n) d_valid && z_valid |-> z.warp != d_warp);
endmodule
