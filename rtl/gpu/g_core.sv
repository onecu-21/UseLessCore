// SIMT core: WARPS groups of LANES threads. All threads run ordinary RV32IMF
// code, and each has its own program counter.
//
// Of the threads in a warp, those with the lowest PC run together. Compilers
// put the code after an `if` or a loop behind it, so threads that went separate
// ways wait there for the others and go on together. No special instructions are
// needed. A thread must not wait in a loop for another thread of its warp.
//
// A warp has one instruction in the pipeline at a time, so there are no hazards
// and no forwarding. The pipeline has eight stages: with eight warps ready, an
// instruction starts in every cycle.
//
//   S  choose a warp, read its PCs        D  decode, read the registers
//   P  find the lowest PC                 X  calculate
//   F  ask the instruction cache          Y  check for faults
//   I  wait for the instruction           W  write the registers and PCs
//
// Floating-point operations leave in X for their own pipeline (g_fpu). They write
// their register before the warp can read it, although the warp goes on after W.
//
// Memory accesses and divisions leave the pipeline in W. Their warp runs again
// when they are complete. They write registers in cycles in which W does not;
// these exist, because their warps are not in the pipeline.
module g_core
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
    input  logic [1:0][31:0]        i_rsp_data,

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
    output logic [LANES-1:0]        trace_wr,
    output logic [WarpW-1:0]        trace_wr_warp,
    output logic [4:0]              trace_wr_rd,
    output logic [LANES-1:0][31:0]  trace_wr_data,
    output logic [LANES-1:0]        trace_fwr,     // floating-point registers
    output logic [WarpW-1:0]        trace_fwr_warp,
    output logic [4:0]              trace_fwr_rd,
    output logic [LANES-1:0][31:0]  trace_fwr_data
);
  // ---------------------------------------------------------- state of the warps
  logic [WARPS-1:0][LANES-1:0] alive;
  logic [WARPS-1:0] ready;          // may enter the pipeline
  logic [WARPS-1:0][31:0] gid;      // of lane 0
  logic [31:0] cycle;

  logic w_valid, w_ends, w_rf;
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

  // PCs, without the two low bits. A new warp starts in a cycle without W.
  logic [LANES-1:0][31:2] p_pcs, w_npc;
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
      .DEPTH(WARPS), .WIDTH(LANES * 30), .WE_W(LANES)
  ) u_pcs (
      .clk, .re(s_go), .raddr(s_warp), .rdata(p_pcs),
      .we(pc_we), .waddr(pc_warp), .wdata(w_valid ? w_npc : {LANES{start_pc[31:2]}})
  );

  // -------------------------------------------------------- P: find the lowest PC
  // A tournament: every node holds the lower PC and the lanes that have it.
  logic [LANES-1:0][31:2] n_pc;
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
  logic [31:2] f_pc, i_pc, d_pc;
  logic [LANES-1:0] f_mask, i_mask, d_mask;
  logic [WarpW-1:0] i_warp, d_warp;
  logic d_valid, d_err;
  logic [31:0] d_instr;
  assign i_req_valid = f_valid;
  assign i_req_addr  = {f_pc[31:3], 3'b0};
  assign i_req_err   = f_pc[31:MEM_BITS] != MEM_BASE[31:MEM_BITS];
  assign f_go        = f_valid && i_req_ready;

  // ------------------------------------------------- D: decode, read registers
  dec_t d_dec, x_dec, y_dec, w_dec;
  logic [LANES-1:0][31:0] x_r1, x_r2, rf_wdata;
  logic [LANES-1:0] rf_we;
  logic [WarpW-1:0] rf_warp;
  logic [4:0] rf_rd;
  g_decode u_decode (.instr(d_instr), .dec(d_dec));
  rv_ram #(
      .DEPTH(WARPS * 32), .WIDTH(LANES * 32), .WE_W(LANES)
  ) u_rf1 (
      .clk, .re(d_valid), .raddr({d_warp, d_instr[19:15]}), .rdata(x_r1),
      .we(rf_we), .waddr({rf_warp, rf_rd}), .wdata(rf_wdata)
  );
  rv_ram #(
      .DEPTH(WARPS * 32), .WIDTH(LANES * 32), .WE_W(LANES)
  ) u_rf2 (
      .clk, .re(d_valid), .raddr({d_warp, d_instr[24:20]}), .rdata(x_r2),
      .we(rf_we), .waddr({rf_warp, rf_rd}), .wdata(rf_wdata)
  );

  // Floating-point registers, with a third port for FMADD
  logic [LANES-1:0][31:0] x_f1, x_f2, x_f3, ff_wdata;
  logic [LANES-1:0] ff_we;
  logic [WarpW-1:0] ff_warp;
  logic [4:0] ff_rd;
  rv_ram #(
      .DEPTH(WARPS * 32), .WIDTH(LANES * 32), .WE_W(LANES)
  ) u_ff1 (
      .clk, .re(d_valid), .raddr({d_warp, d_instr[19:15]}), .rdata(x_f1),
      .we(ff_we), .waddr({ff_warp, ff_rd}), .wdata(ff_wdata)
  );
  rv_ram #(
      .DEPTH(WARPS * 32), .WIDTH(LANES * 32), .WE_W(LANES)
  ) u_ff2 (
      .clk, .re(d_valid), .raddr({d_warp, d_instr[24:20]}), .rdata(x_f2),
      .we(ff_we), .waddr({ff_warp, ff_rd}), .wdata(ff_wdata)
  );
  rv_ram #(
      .DEPTH(WARPS * 32), .WIDTH(LANES * 32), .WE_W(LANES)
  ) u_ff3 (
      .clk, .re(d_valid), .raddr({d_warp, d_instr[31:27]}), .rdata(x_f3),
      .we(ff_we), .waddr({ff_warp, ff_rd}), .wdata(ff_wdata)
  );

  // -------------------------------------------------------------- X: calculate
  logic x_valid, x_err;
  logic [WarpW-1:0] x_warp;
  logic [31:2] x_pc, x_next;
  logic [31:0] x_target;
  logic [LANES-1:0] x_mask;
  logic [LANES-1:0][31:0] x_rs1, x_rs2, x_alu, x_product, x_result, x_s1, x_s2, x_int;
  logic [LANES-1:0][31:0] x_npc;
  logic [LANES-1:0] x_cond;
  assign x_next   = x_pc + 1'b1;
  assign x_target = {x_pc, 2'b0} + x_dec.imm;
  for (genvar l = 0; l < LANES; l++) begin : g_lanes
    assign x_rs1[l] = x_dec.rs1_zero ? '0 : x_r1[l];
    assign x_rs2[l] = x_dec.rs2_zero ? '0 : x_r2[l];
    // Operands that may come from the floating-point registers
    assign x_s1[l] = x_dec.rs1_f ? x_f1[l] : x_rs1[l];
    assign x_s2[l] = x_dec.rs2_f ? x_f2[l] : x_rs2[l];
    g_f2x u_f2x (
        .op(x_dec.f2x_op), .f3(x_dec.f3), .is_unsigned(x_dec.fop.is_unsigned), .a(x_f1[l]), .b(x_f2[l]), .result(x_int[l])
    );
    g_lane u_lane (
        .alu(x_dec.alu), .f3(x_dec.f3), .rs1(x_rs1[l]), .rs2(x_rs2[l]),
        .a(x_dec.opa_pc ? {x_pc, 2'b0} : x_rs1[l]), .b(x_dec.opb_imm ? x_dec.imm : x_rs2[l]),
        .result(x_alu[l]), .cond(x_cond[l]), .product(x_product[l])
    );
    always_comb begin
      x_npc[l] = {x_next, 2'b0};
      if (x_dec.jal || (x_dec.branch && x_cond[l])) x_npc[l] = x_target;
      if (x_dec.jalr) x_npc[l] = {x_alu[l][31:1], 1'b0};
      x_result[l] = x_alu[l];
      if (x_dec.jal || x_dec.jalr) x_result[l] = {x_next, 2'b0};
      if (x_dec.f2x) x_result[l] = x_int[l];
      if (x_dec.csr) begin
        case (x_dec.csr_sel)
          CSR_GID:   x_result[l] = {gid[x_warp][31:LaneW], LaneW'(l)};
          CSR_ARG:   x_result[l] = arg;
          CSR_COUNT: x_result[l] = count;
          CSR_HART:  x_result[l] = 32'({x_warp, LaneW'(l)});
          default:   x_result[l] = cycle;
        endcase
      end
    end
  end

  // Floating point. The divider rounds its results here, in cycles without another
  // operation; its warp is not in the pipeline, so they exist.
  typedef struct packed {
    logic             last;   // the warp waits for this
    logic [WarpW-1:0] warp;
    logic [LANES-1:0] mask;
    logic [4:0]       rd;
  } fmeta_t;
  logic x_fpu, v_raw, z_valid, v_valid, v_ready, v_fp;
  logic [2:0] v_rm;
  logic [WarpW-1:0] v_warp;
  logic [LANES-1:0] v_mask, v_special, v_sign;
  logic [4:0] v_rd;
  logic [LANES-1:0][31:0] v_data, z_data;
  logic [LANES-1:0][9:0] v_exp;
  fmeta_t z;
  fop_t raw_op;
  assign x_fpu = x_valid && x_dec.fpu && !x_err;
  assign v_raw = v_valid && v_fp && !x_fpu;
  always_comb begin
    raw_op     = '0;
    raw_op.raw = 1'b1;
    raw_op.rm  = v_rm;
  end
  g_fpu #(
      .LANES(LANES), .META_W($bits(fmeta_t))
  ) u_fpu (
      .clk, .rst_n, .in_valid(x_fpu || v_raw), .in_op(x_fpu ? x_dec.fop : raw_op),
      .in_meta(x_fpu ? {1'b0, x_warp, x_mask, x_dec.rd} : {1'b1, v_warp, v_mask, v_rd}),
      .in_a(x_fpu ? x_s1 : v_data), .in_b(x_f2), .in_c(x_f3),
      .in_special(v_special), .in_sign(v_sign), .in_exp(v_exp),
      .out_valid(z_valid), .out_meta(z), .out_data(z_data)
  );

  // ------------------------------------------------------- Y: check for faults
  logic y_valid, y_err;
  logic [WarpW-1:0] y_warp;
  logic [31:2] y_pc, w_pc;
  logic [LANES-1:0] y_mask, y_bad, w_mask, w_bad;
  logic [LANES-1:0][31:0] y_result, y_product, y_rs1, y_rs2, y_npc, w_result, w_rs1, w_rs2;
  fault_e y_cause, w_cause;
  always_comb begin
    y_cause = FAULT_NONE;
    if (y_err) y_cause = FAULT_FETCH;
    else if (y_dec.illegal) y_cause = FAULT_ILLEGAL;
    else if (y_dec.load) y_cause = FAULT_LOAD;
    else if (y_dec.store) y_cause = FAULT_STORE;
    else if (y_dec.branch || y_dec.jal || y_dec.jalr) y_cause = FAULT_TARGET;
    for (int l = 0; l < LANES; l++) begin
      case (y_cause)
        FAULT_NONE:   y_bad[l] = 1'b0;
        FAULT_TARGET: y_bad[l] = y_npc[l][1];
        FAULT_LOAD, FAULT_STORE:
        y_bad[l] = y_result[l][31:MEM_BITS] != MEM_BASE[31:MEM_BITS]
                || (y_dec.f3[0] && y_result[l][0]) || (y_dec.f3[1] && y_result[l][1:0] != '0);
        default:      y_bad[l] = 1'b1;
      endcase
    end
    y_bad = y_bad & y_mask;
  end

  // ------------------------------------------------------------- W: write back
  logic w_long, l_valid, l_ready, l_last, st_done;
  logic [LANES-1:0] w_good, w_alive, l_mask;
  logic [WarpW-1:0] l_warp, st_warp;
  logic [5:0] l_rd;
  logic [LANES-1:0][31:0] l_data;
  assign w_good  = w_mask & ~w_bad;
  assign w_ends  = w_cause == FAULT_NONE && w_dec.quit;
  assign w_alive = alive[w_warp] & ~w_bad & ~(w_ends ? w_mask : '0);
  assign w_long  = (w_dec.load || w_dec.store || w_dec.div) && w_good != '0;
  assign w_rf    = w_valid && w_dec.rd_we && !w_dec.load && !w_dec.div;

  g_lsu #(
      .WARPS(WARPS), .LANES(LANES)
  ) u_lsu (
      .clk, .rst_n,
      .in_valid(w_valid && w_long && !w_dec.div), .in_warp(w_warp), .in_mask(w_good),
      .in_store(w_dec.store), .in_f3(w_dec.f3), .in_rd({w_dec.rd_f, w_dec.rd}), .in_addr(w_result), .in_data(w_rs2),
      .store_done(st_done), .store_warp(st_warp),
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
      .in_fp(w_dec.rd_f), .in_op(w_dec.f3), .in_sqrt(w_dec.sqrt), .in_a(w_rs1), .in_b(w_rs2),
      .out_valid(v_valid), .out_ready(v_ready), .out_fp(v_fp), .out_rm(v_rm), .out_warp(v_warp), .out_mask(v_mask),
      .out_rd(v_rd), .out_data(v_data), .out_special(v_special), .out_sign(v_sign), .out_exp(v_exp)
  );

  assign l_ready = l_rd[5] ? !z_valid : !w_rf;
  assign v_ready = v_fp ? !x_fpu : !w_rf && !(l_valid && !l_rd[5]);
  always_comb begin
    rf_warp  = v_warp;
    rf_rd    = v_rd;
    rf_wdata = v_data;
    rf_we    = v_valid && !v_fp && v_rd != '0 ? v_mask : '0;
    if (l_valid && !l_rd[5]) begin
      rf_warp  = l_warp;
      rf_rd    = l_rd[4:0];
      rf_wdata = l_data;
      rf_we    = l_rd == '0 ? '0 : l_mask;
    end
    if (w_rf) begin
      rf_warp  = w_warp;
      rf_rd    = w_dec.rd;
      rf_wdata = w_result;
      rf_we    = w_good;
    end
    ff_warp  = l_warp;
    ff_rd    = l_rd[4:0];
    ff_wdata = l_data;
    ff_we    = l_valid && l_rd[5] ? l_mask : '0;
    if (z_valid) begin
      ff_warp  = z.warp;
      ff_rd    = z.rd;
      ff_wdata = z_data;
      ff_we    = z.mask;
    end
  end

  // ---------------------------------------------------------------- registers
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      alive   <= '0;
      ready   <= '0;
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
      if (v_valid && v_ready && !v_fp) ready[v_warp] <= 1'b1;
      if (z_valid && z.last) ready[z.warp] <= 1'b1;
      if (w_valid) begin
        alive[w_warp] <= w_alive;
        if (!w_long && w_alive != '0) ready[w_warp] <= 1'b1;
      end
      if (start) begin
        alive[free_warp] <= start_mask;
        ready[free_warp] <= 1'b1;
      end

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
      d_instr <= i_rsp_data[i_pc[2]];
    end
    if (d_valid) begin
      x_warp <= d_warp;
      x_pc   <= d_pc;
      x_mask <= d_mask;
      x_err  <= d_err;
      x_dec  <= d_dec;
    end
    if (x_valid) begin
      y_warp    <= x_warp;
      y_pc      <= x_pc;
      y_mask    <= x_mask;
      y_err     <= x_err;
      y_dec     <= x_dec;
      y_result  <= x_result;
      y_product <= x_product;
      y_rs1     <= x_s1;
      y_rs2     <= x_s2;
      y_npc     <= x_npc;
    end
    if (y_valid) begin
      w_warp   <= y_warp;
      w_pc     <= y_pc;
      w_mask   <= y_mask;
      w_bad    <= y_bad;
      w_cause  <= y_bad != '0 ? y_cause : FAULT_NONE;
      w_dec    <= y_dec;
      w_result <= y_dec.mul ? y_product : y_result;
      w_rs1    <= y_rs1;
      w_rs2    <= y_rs2;
      for (int l = 0; l < LANES; l++) w_npc[l] <= y_npc[l][31:2];
    end
  end

  assign idle      = alive == '0;
  assign fault     = w_valid ? w_cause : FAULT_NONE;
  assign fault_pc  = {w_pc, 2'b0};
  always_comb begin
    fault_gid = '0;
    for (int l = LANES - 1; l >= 0; l--) if (w_bad[l]) fault_gid = {gid[w_warp][31:LaneW], LaneW'(l)};
  end

  assign trace_valid   = w_valid;
  assign trace_warp    = w_warp;
  assign trace_gid     = gid[w_warp];
  assign trace_pc      = {w_pc, 2'b0};
  assign trace_mask    = w_mask;
  assign trace_fault   = w_bad;
  assign trace_wr      = rf_we;
  assign trace_wr_warp = rf_warp;
  assign trace_wr_rd   = rf_rd;
  assign trace_wr_data = rf_wdata;
  assign trace_fwr      = ff_we;
  assign trace_fwr_warp = ff_warp;
  assign trace_fwr_rd   = ff_rd;
  assign trace_fwr_data = ff_wdata;

  logic unused;
  assign unused = &{1'b0, start_pc[1:0], w_dec, y_npc};

  assert property (@(posedge clk) disable iff (!rst_n) i_rsp_valid |-> i_valid);
  assert property (@(posedge clk) disable iff (!rst_n) p_valid |-> alive[p_warp] != '0);
  assert property (@(posedge clk) disable iff (!rst_n) f_go |-> !i_valid || i_rsp_valid);
endmodule
