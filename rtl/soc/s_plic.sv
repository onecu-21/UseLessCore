// Platform-level interrupt controller, with the register map of the RISC-V PLIC
// specification:
//   0x000000 + 4*source    priority, 0 is never
//   0x001000               pending, one bit for each source
//   0x002000 + 0x80*ctx    enable
//   0x200000 + 0x1000*ctx  threshold, and 4 bytes behind it claim (read) / complete (write)
// Context 2*h is M mode of hart h, 2*h+1 its S mode. Source 0 does not exist.
//
// Interrupts are levels. A source that was claimed is not pending again before it is
// completed. Requests are single-cycle, with the bytes that are wanted also for reads,
// because a read of the claim register has an effect. Read data is combinational.
module s_plic #(
    parameter int unsigned SOURCES  = 32,  // with source 0, at most 32
    parameter int unsigned HARTS    = 1,
    parameter int unsigned PRIO_W   = 3,
    localparam int unsigned CTX     = 2 * HARTS
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [SOURCES-1:1] irq,

    input  logic        valid,
    input  logic        we,
    input  logic [21:3] addr,
    input  logic [63:0] wdata,
    input  logic [ 7:0] strb,
    output logic [63:0] rdata,

    output logic [HARTS-1:0] m_ext,
    output logic [HARTS-1:0] s_ext
);
  localparam int unsigned SW = $clog2(SOURCES);

  logic [SOURCES-1:0][PRIO_W-1:0] prio;
  logic [SOURCES-1:0] pending, busy;  // busy: claimed, not completed
  logic [CTX-1:0][SOURCES-1:0] enable;
  logic [CTX-1:0][PRIO_W-1:0] threshold;

  // The best source of every context: the highest priority, then the lowest number.
  // It is worked out in the cycle before it is used; a claim takes what is still there.
  typedef struct packed {
    logic [PRIO_W-1:0] prio;
    logic [SW-1:0]     id;
  } best_t;
  best_t [CTX-1:0] best, best_q;
  logic [CTX-1:0] raise;
  always_comb begin
    best_t [SOURCES-1:0] n;
    for (int c = 0; c < CTX; c++) begin
      for (int s = 0; s < SOURCES; s++) n[s] = '{pending[s] && enable[c][s] ? prio[s] : '0, SW'(s)};
      for (int l = SOURCES / 2; l > 0; l = l / 2)
        for (int i = 0; i < l; i++) n[i] = n[2*i+1].prio > n[2*i].prio ? n[2*i+1] : n[2*i];
      best[c]  = n[0];
      raise[c] = n[0].prio > threshold[c];
    end
  end

  // ---------------------------------------------------------------- registers
  localparam int unsigned CW = CTX > 1 ? $clog2(CTX) : 1;
  logic is_prio, is_pend, is_en, is_ctx, claim, complete;
  logic [CW-1:0] en_c, ctx_c;
  logic [SW-1:0] taken, done;
  assign is_prio  = addr[21:12] == 10'h000 && 32'(addr[11:3]) < SOURCES / 2;
  assign is_pend  = addr[21:3] == 19'(22'h1000 >> 3);
  assign is_en    = addr[21:13] == 9'h001 && addr[6:3] == '0 && 32'(addr[12:7]) < CTX;
  assign is_ctx   = addr[21] && addr[11:3] == '0 && 32'(addr[20:12]) < CTX;
  assign en_c     = CW'(addr[12:7]);
  assign ctx_c    = CW'(addr[20:12]);
  // Another context may have claimed the source since `best_q`.
  assign taken    = best_q[ctx_c].prio != '0 && pending[best_q[ctx_c].id] ? best_q[ctx_c].id : '0;
  assign claim    = valid && !we && is_ctx && strb[7:4] != '0;
  assign complete = valid && we && is_ctx && strb[4];
  assign done     = wdata[32+:SW];

  always_comb begin
    rdata = '0;
    if (is_prio)
      for (int k = 0; k < 2; k++) rdata[32*k+:32] = 32'(prio[{addr[3+:SW-1], 1'(k)}]);
    if (is_pend) rdata[31:0] = 32'(pending);
    if (is_en) rdata[31:0] = 32'(enable[en_c]);
    if (is_ctx) rdata = {32'(taken), 32'(threshold[ctx_c])};
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      prio      <= '0;
      pending   <= '0;
      busy      <= '0;
      enable    <= '0;
      threshold <= '0;
      best_q    <= '0;
      m_ext     <= '0;
      s_ext     <= '0;
    end else begin
      best_q <= best;
      for (int h = 0; h < HARTS; h++) begin
        m_ext[h] <= raise[2*h];
        s_ext[h] <= raise[2*h+1];
      end
      for (int s = 1; s < SOURCES; s++) begin
        if (irq[s] && !busy[s]) begin
          pending[s] <= 1'b1;
          busy[s]    <= 1'b1;  // from now on the level does not count
        end
        if (claim && taken == SW'(s)) pending[s] <= 1'b0;
        // Only a context that has the source enabled can complete it.
        if (complete && done == SW'(s) && enable[ctx_c][s] && !pending[s]) busy[s] <= 1'b0;
        for (int k = 0; k < 2; k++)
          if (valid && we && is_prio && strb[4*k] && {addr[3+:SW-1], 1'(k)} == SW'(s)) prio[s] <= wdata[32*k+:PRIO_W];
        if (valid && we && is_en && strb[s/8]) enable[en_c][s] <= wdata[s];
      end
      if (valid && we && is_ctx && strb[0]) threshold[ctx_c] <= wdata[PRIO_W-1:0];
    end
  end

  logic unused;
  assign unused = &{1'b0, wdata, strb, best_q};
endmodule
