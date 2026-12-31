// Testbench of the SoC S1 Henosis with a simulated main memory behind its AXI4 port.
//
//   +trace=FILE    the completed instructions of hart 0, for comparison with Spike
//   +traces=FILE   those of every hart, in FILE.0, FILE.1 and so on
//   +writes=FILE   every write that takes effect in the L2, in this order:
//                  address, new bytes, strobes
//   +uart, +echo   print the serial output; answer it, see below
//   +stop=TEXT     the program is good when it sends this over the serial port
//   +at=TEXT +type=LINE   send a line when this text has come, a character every 20000 cycles:
//                  a system takes a while to fetch them, and there is only room for 16
//   +stats         cycles, and instructions of each hart
//   +stats2        also events that say something about the coherence
//   +stats3        words that the L2 and the memory moved while the GPU was busy
module tb_top #(
    parameter int unsigned PCORES      = 2,
    parameter int unsigned ECORES      = 4,
    parameter int unsigned GCORES      = 0,
    parameter int unsigned BANKS       = 8,
    parameter int unsigned CHANNELS    = 1,
    parameter int unsigned L2_SETS     = 128,
    parameter int unsigned L2_WAYS     = 8,
    parameter int unsigned L3_SETS     = 256,
    parameter int unsigned L3_WAYS     = 16,
    parameter int unsigned BOOT_ROM    = 1,  // or start at the memory, as Spike's trace does
    parameter int unsigned RAM_KIB     = 2048,
    parameter logic [63:0] DTB_ADDR    = s_map::ROM_BASE + 64'h200,
    parameter int unsigned MEM_LATENCY = 80,
    parameter int unsigned MEM_STALL   = 0
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic [63:0] tohost_addr,
    output logic        tohost_valid,
    output logic [63:0] tohost_data
);
  localparam int unsigned HARTS = PCORES + ECORES;

  logic [CHANNELS-1:0] aw_valid, aw_ready, w_valid, w_ready, w_last, b_valid, b_ready, ar_valid, ar_ready, r_valid, r_ready, r_last;
  logic [CHANNELS-1:0][39:0] aw_addr, ar_addr;
  logic [CHANNELS-1:0][7:0] aw_len, ar_len, w_strb;
  logic [CHANNELS-1:0][2:0] aw_size, ar_size;
  logic [CHANNELS-1:0][1:0] aw_burst, ar_burst, b_resp, r_resp;
  logic [CHANNELS-1:0][63:0] w_data, r_data;
  logic uart_rx, uart_tx, mem_error;
  s_top #(
      .PCORES(PCORES), .ECORES(ECORES), .GCORES(GCORES), .BANKS(BANKS), .CHANNELS(CHANNELS), .L2_SETS(L2_SETS), .L2_WAYS(L2_WAYS), .L3_SETS(L3_SETS), .L3_WAYS(L3_WAYS),
      .RAM_SIZE(64'(RAM_KIB) << 10), .DTB_ADDR(DTB_ADDR), .DTB_COPY(RAM_KIB >= 65536 ? 64'h8200_0000 : 64'h0), .RESET_PC(BOOT_ROM != 0 ? s_map::ROM_BASE : 64'h8000_0000)
  ) u_top (.ext_irq, .*);
  axi_mem #(
      .SIZE_WORDS(RAM_KIB * 128), .LATENCY(MEM_LATENCY), .STALL(MEM_STALL), .CHANNELS(CHANNELS)
  ) u_mem (.*);
  assert property (@(posedge clk) disable iff (!rst_n) !mem_error);

  // The serial line: what comes out is printed with +uart. +echo sends every character
  // back, one higher and a little faster, for the clocks of two ports are never the same.
  // 8 data bits of 16 cycles each, as the boot ROM sets it. Only the parity may change.
  logic [31:1] ext_irq;
  logic uart_on, echo, back;
  string stop, at, line_in;
  int n_stop = 0, n_at = 0, n_in = -1;  // characters that were right so far; the next one to send
  logic stopped = 0;
  int pause = 0;
  logic [7:0] u_sh, e_ch;
  int u_n = 0, e_n = 0;
  logic [5:3] fmt;  // parity: stick, even, on
  assign fmt = u_top.u_periph.u_uart.lcr[5:3];
  function automatic logic parity(input logic [7:0] ch);
    case (fmt)
      3'b001:  return $countones(ch) % 2 == 0;  // odd with the parity bit
      3'b011:  return $countones(ch) % 2 == 1;
      default: return !fmt[4];
    endcase
  endfunction
  initial begin
    uart_on = $test$plusargs("uart") != 0;
    echo    = $test$plusargs("echo") != 0;
    if (!$value$plusargs("stop=%s", stop)) stop = "";
    if (!$value$plusargs("at=%s", at)) at = "";
    if (!$value$plusargs("type=%s", line_in)) line_in = "";
  end
  assign uart_rx = back;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      u_n  <= 0;
      e_n  <= 0;
      back <= 1'b1;
    end else begin
      if (u_n == 0) begin
        if (!uart_tx) u_n <= 1;
      end else begin
        u_n <= u_n + 1;
        if (u_n % 16 == 7 && u_n > 16 && u_n < 144) u_sh <= {uart_tx, u_sh[7:1]};
        if (fmt[3] && u_n == 151) assert (uart_tx == parity(u_sh)) else $error("parity");
        if (u_n == (fmt[3] ? 167 : 151)) begin
          u_n <= 0;
          assert (uart_tx) else $error("no stop bit");
          if (uart_on) $write("%c", u_sh);
          if (uart_on && u_sh == 8'h0a) $fflush;
          if (stop.len() != 0) begin
            n_stop <= u_sh == stop[n_stop] ? n_stop + 1 : u_sh == stop[0] ? 1 : 0;
            if (u_sh == stop[n_stop] && n_stop + 1 == stop.len()) stopped <= 1'b1;
          end
          if (at.len() != 0 && n_in < 0) begin
            n_at <= u_sh == at[n_at] ? n_at + 1 : u_sh == at[0] ? 1 : 0;
            if (u_sh == at[n_at] && n_at + 1 == at.len()) n_in <= 0;
          end
          if (echo && u_sh >= 8'h20) begin
            e_ch <= u_sh + 1'b1;
            e_n  <= 1;
          end
        end
      end
      pause <= pause == 0 ? 0 : pause - 1;
      if (n_in >= 0 && n_in <= line_in.len() && pause == 0) begin
        pause <= 20000;
        e_ch <= n_in == line_in.len() ? 8'h0d : line_in[n_in];
        e_n  <= 1;
        n_in <= n_in + 1;
      end
      if (e_n != 0) begin
        e_n  <= e_n == 171 ? 0 : e_n + 1;
        case (e_n * 10 / 156)  // 15.6 cycles for each bit
          0:                      back <= 1'b0;
          1, 2, 3, 4, 5, 6, 7, 8: back <= e_ch[3'(e_n * 10 / 156 - 1)];
          9:                      back <= !fmt[3] || parity(e_ch);
          default:                back <= 1'b1;
        endcase
      end
    end
  end
  // A program raises the other interrupts itself: what it writes to the start of the
  // boot ROM, where nothing else happens, goes to the lines. Bit n is source n.
  logic [31:1] lines;
  always_ff @(posedge clk)
    if (!rst_n) lines <= '0;
    else if (u_top.p_req_valid && u_top.p_req_we && u_top.p_req_addr == s_map::ROM_BASE) lines <= u_top.p_req_wdata[31:1];
  assign ext_irq = lines;

  // Any hart may end the program or print. It should be only one at a time.
  always_comb begin
    tohost_valid = 1'b0;
    tohost_data  = '0;
    if (stopped) begin
      tohost_valid = 1'b1;
      tohost_data  = 64'd1;
    end
    for (int h = 0; h < HARTS; h++)
      if (u_top.u_soc.d_req_valid[h] && u_top.u_soc.d_req_ready[h] && u_top.u_soc.d_req_we[h] && !u_top.u_soc.d_req_atomic[h]
          && u_top.u_soc.d_req_addr[h] == tohost_addr) begin
        tohost_valid = 1'b1;
        for (int b = 0; b < 8; b++) tohost_data[8*b+:8] = u_top.u_soc.d_req_wstrb[h][b] ? u_top.u_soc.d_req_wdata[h][8*b+:8] : 8'h00;
      end
  end

  // -------------------------------------------------------------------- traces
  longint cycles = 0;
  longint instrs[HARTS];
  int trace_fd[HARTS];
  int write_fd = 0;
  string path;
  initial begin
    for (int h = 0; h < HARTS; h++) begin
      instrs[h]   = 0;
      trace_fd[h] = 0;
    end
    if ($value$plusargs("traces=%s", path)) for (int h = 0; h < HARTS; h++) trace_fd[h] = $fopen($sformatf("%s.%0d", path, h), "w");
    if ($value$plusargs("trace=%s", path)) trace_fd[0] = $fopen(path, "w");
    if ($value$plusargs("writes=%s", path)) write_fd = $fopen(path, "w");
  end
  always_ff @(posedge clk) cycles <= cycles + 1;

  longint n_probe[HARTS], n_replay[HARTS], n_spoiled[HARTS];
  initial
    for (int h = 0; h < HARTS; h++) begin
      n_probe[h]   = 0;
      n_replay[h]  = 0;
      n_spoiled[h] = 0;
    end

  for (genvar h = 0; h < PCORES; h++) begin : g_p
    always_ff @(posedge clk) begin
      instrs[h] <= instrs[h] + longint'($countones(u_top.u_soc.g_p[h].u_core.c_valid));
      for (int i = 0; i < p_pkg::DW; i++)
        if (rst_n && trace_fd[h] != 0 && u_top.u_soc.g_p[h].u_core.c_valid[i]) begin
          if (u_top.u_soc.g_p[h].u_core.c_we[i])
            $fwrite(trace_fd[h], "%h %s%h %s%0d %h\n", u_top.u_soc.g_p[h].u_core.c_ent[i].pc,
                    u_top.u_soc.g_p[h].u_core.c_ent[i].rvc ? "c" : "", u_top.u_soc.g_p[h].u_core.c_ent[i].instr,
                    u_top.u_soc.g_p[h].u_core.c_ent[i].rd_f ? "f" : "x", u_top.u_soc.g_p[h].u_core.c_rd[i][4:0],
                    u_top.u_soc.g_p[h].u_core.prf[u_top.u_soc.g_p[h].u_core.c_pdst[i]]);
          else
            $fwrite(trace_fd[h], "%h %s%h\n", u_top.u_soc.g_p[h].u_core.c_ent[i].pc,
                    u_top.u_soc.g_p[h].u_core.c_ent[i].rvc ? "c" : "", u_top.u_soc.g_p[h].u_core.c_ent[i].instr);
        end
      if (rst_n) begin
        n_probe[h]   <= n_probe[h] + 64'(u_top.u_soc.prb_valid[h] && u_top.u_soc.prb_ready[h]);
        n_replay[h]  <= n_replay[h] + 64'(u_top.u_soc.g_p[h].u_core.replay && u_top.u_soc.g_p[h].u_core.exc.cause[0]);
        n_spoiled[h] <= n_spoiled[h] + 64'(u_top.u_soc.g_p[h].u_core.u_dcache.p_match != '0);
      end
    end
  end
  for (genvar e = 0; e < ECORES; e++) begin : g_e
    localparam int unsigned H = PCORES + e;
    string line;
    always_ff @(posedge clk) begin
      instrs[H] <= instrs[H] + longint'(u_top.u_soc.g_e[e].trace_valid);
      // The line of an instruction that writes a register is complete only later.
      if (rst_n && trace_fd[H] != 0 && u_top.u_soc.g_e[e].trace_wr) $fwrite(trace_fd[H], "%s %h\n", line, u_top.u_soc.g_e[e].trace_wr_data);
      if (rst_n && trace_fd[H] != 0 && u_top.u_soc.g_e[e].trace_valid) begin
        if (u_top.u_soc.g_e[e].trace_rd_we)
          line <= $sformatf("%h %s%h %s%0d", u_top.u_soc.g_e[e].trace_pc, u_top.u_soc.g_e[e].trace_rvc ? "c" : "",
                            u_top.u_soc.g_e[e].trace_instr, u_top.u_soc.g_e[e].trace_rd_f ? "f" : "x", u_top.u_soc.g_e[e].trace_instr[11:7]);
        else
          $fwrite(trace_fd[H], "%h %s%h\n", u_top.u_soc.g_e[e].trace_pc, u_top.u_soc.g_e[e].trace_rvc ? "c" : "", u_top.u_soc.g_e[e].trace_instr);
      end
      if (rst_n) begin
        n_probe[H]   <= n_probe[H] + 64'(u_top.u_soc.prb_valid[H] && u_top.u_soc.prb_ready[H]);
        n_spoiled[H] <= n_spoiled[H] + 64'(u_top.u_soc.g_e[e].u_core.u_dcache.p_mine);
      end
    end
  end

  // Writes in the order in which they take effect. Two banks never have the same address.
  for (genvar b = 0; b < BANKS; b++) begin : g_w
    always_ff @(posedge clk)
      if (rst_n && write_fd != 0 && u_top.u_soc.u_l2.g_bank[b].u_l2.s1_valid && u_top.u_soc.u_l2.g_bank[b].u_l2.s1_we
          && u_top.u_soc.u_l2.g_bank[b].u_l2.s1_go && !u_top.u_soc.u_l2.g_bank[b].u_l2.sc_fail)
        $fwrite(write_fd, "%h %h %h\n",
                (40'({u_top.u_soc.u_l2.g_bank[b].u_l2.s1_line, 6'b0}) << $clog2(BANKS)) | 40'(b * 64) | 40'({u_top.u_soc.u_l2.g_bank[b].u_l2.s1_word, 3'b000}),
                u_top.u_soc.u_l2.g_bank[b].u_l2.s1_atomic && !u_top.u_soc.u_l2.g_bank[b].u_l2.s1_sc ? u_top.u_soc.u_l2.g_bank[b].u_l2.at_new
                                                                                      : u_top.u_soc.u_l2.g_bank[b].u_l2.s1_wdata,
                u_top.u_soc.u_l2.g_bank[b].u_l2.s1_wstrb);
  end

  // While the GPU works: requests to the banks by its cores and by the harts, words of the
  // memory port, and cycles in which some core of the GPU waits for the L2
  longint gb_cycles = 0, gb_gpu = 0, gb_harts = 0, gb_mem_r = 0, gb_mem_w = 0, gb_wait = 0;
  if (GCORES != 0) begin : g_gb
    always_ff @(posedge clk)
      if (rst_n && u_top.g_gpu.u_gpu.busy) begin
        gb_cycles <= gb_cycles + 1;
        gb_gpu    <= gb_gpu + longint'($countones(u_top.g_req_valid & u_top.g_req_ready));
        gb_harts  <= gb_harts + longint'($countones(u_top.u_soc.l_valid & u_top.u_soc.l_ready));
        gb_wait   <= gb_wait + longint'($countones(u_top.g_req_valid & ~u_top.g_req_ready));
        gb_mem_r  <= gb_mem_r + longint'($countones(r_valid & r_ready));
        gb_mem_w  <= gb_mem_w + longint'($countones(w_valid & w_ready));
      end
  end

  final begin
    if ($test$plusargs("stats3"))
      $display("GPU busy %0d cycles: %0d words of the GPU (%0d waits), %0d of the harts, memory %0d read %0d written", gb_cycles,
               gb_gpu, gb_wait, gb_harts, gb_mem_r, gb_mem_w);
    for (int h = 0; h < HARTS; h++) if (trace_fd[h] != 0) $fclose(trace_fd[h]);
    if (write_fd != 0) $fclose(write_fd);
    if ($test$plusargs("stats")) begin
      $write("cycles %0d instructions", cycles);
      for (int h = 0; h < HARTS; h++) $write(" %0d", instrs[h]);
      $write("\n");
    end
    if ($test$plusargs("stats2"))
      for (int h = 0; h < HARTS; h++)
        $display("hart %0d: %0d probes, %0d for a line on its way, %0d replays", h, n_probe[h], n_spoiled[h], n_replay[h]);
  end
endmodule
