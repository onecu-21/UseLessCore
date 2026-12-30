// L1 cache, used for both instructions and data. 64-byte lines, blocking,
// one access per cycle on hits with the response one cycle after acceptance.
//
// Writes go through to memory and do not allocate, so memory is always up to
// date and no line ever needs writing back. Only reads get a response, in
// order. An uncached read takes the path of a miss, but fetches only one word
// and keeps nothing. With 64 sets a way is one 4 KiB page, which leaves no
// aliases once virtual memory is added.
//
// Atomic operations are done in the memory system. They take the same path and
// wait for all earlier writes, and the cache drops its copy of the line.
//
// Other agents may write to the memory. Before that, a probe comes for each line
// that this cache may have (it reads lines with `m_req_track`). It is taken when
// the line is gone, always after two or three cycles, whatever else is going on:
// the memory may do nothing else before that. If the line is just being fetched,
// it is not kept. The word that was asked for is still used, for otherwise the
// cache might never get one while others keep writing.
module rv_cache #(
    parameter int unsigned SETS     = 64,
    parameter int unsigned WAYS     = 8,
    parameter int unsigned WB_DEPTH = 4,  // write buffer entries, power of two
    parameter int unsigned WORDS    = 1   // words (8 bytes) in a response, power of two
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        inval,    // drop all lines
    output logic        wr_idle,  // every accepted write has been sent to memory
    output logic        wr_done,  // and has taken effect there

    input  logic        req_valid,
    output logic        req_ready,
    input  logic        req_we,
    input  logic        req_unc,  // uncached read, for device registers
    input  logic        req_err,  // answer with an error, without any access
    input  logic        req_atomic,  // LR, or with req_we an AMO or SC: they have a response
    input  logic [ 4:0] req_funct5,
    input  logic [63:0] req_addr,  // aligned to the size of a response, writes to 8 bytes
    input  logic [63:0] req_wdata,
    input  logic [ 7:0] req_wstrb,
    output logic        rsp_valid,
    output logic [WORDS-1:0][63:0] rsp_rdata,
    output logic        rsp_err,

    output logic        m_req_valid,
    input  logic        m_req_ready,
    output logic        m_req_we,
    output logic [63:0] m_req_addr,
    output logic [63:0] m_req_wdata,
    output logic [ 7:0] m_req_wstrb,
    output logic        m_req_atomic,
    output logic [ 4:0] m_req_funct5,
    output logic        m_req_track,
    input  logic        m_rsp_valid,
    input  logic [63:0] m_rsp_rdata,

    input  logic        prb_valid,
    output logic        prb_ready,
    input  logic [63:6] prb_line
);
  localparam int unsigned SetW = $clog2(SETS);
  localparam int unsigned WayW = $clog2(WAYS);
  localparam int unsigned TagW = 64 - 6 - SetW;
  localparam int unsigned WbW = $clog2(WB_DEPTH);
  localparam int unsigned RowW = $clog2(SETS * 8 / WORDS);  // rows in a data RAM

  typedef enum logic [2:0] {RUN, DRAIN, REFILL, REPLAY, UNCACHED} state_e;
  state_e state;

  // Access in the compare stage. A miss stays here until its line arrives.
  logic s1_valid, s1_we, s1_err, s1_unc, s1_atomic, unc_done, lone;  // lone: the line was not kept
  logic [4:0] s1_funct5;
  logic [63:0] unc_data;
  logic [63:3] s1_addr;
  logic [63:0] s1_wdata;
  logic [7:0] s1_wstrb;

  logic [WAYS-1:0] line_valid[SETS];
  logic [WAYS-1:0] hit_way, victim, victim_n, fill_we;
  logic [WAYS-1:0][TagW-1:0] tag_q;
  logic [WAYS-1:0][WORDS-1:0][63:0] data_q;
  logic [WayW-1:0] rr;
  logic [3:0] sent, got;
  logic stale;    // invalidated while refilling
  logic spoiled;  // by a probe; the response is the word that came from memory

  logic [SetW-1:0] s1_set;
  logic hit, s1_done, accept, ram_re, last_beat;
  logic [63:3] ram_raddr;

  logic [132:0] wb[WB_DEPTH];  // {addr, data, strobes}
  logic [WbW:0] wb_head, wb_tail, wb_count;
  logic wb_push, wb_pop;
  logic [7:0] wr_out;  // writes accepted by memory but not yet answered

  assign s1_set    = s1_addr[6+:SetW];
  assign hit       = hit_way != '0;
  assign s1_done   = s1_err || (s1_we && !s1_atomic) || (s1_unc ? unc_done : hit || lone);
  assign wb_count  = wb_tail - wb_head;
  assign wb_push   = state == RUN && s1_valid && s1_we && !s1_atomic;

  // A read right behind a write to a word that it returns waits for the RAM update.
  assign req_ready = state == RUN && (!s1_valid || s1_done) && !p_read
                  && !(s1_valid && s1_we && !req_we && s1_addr[63:3+$clog2(WORDS)] == req_addr[63:3+$clog2(WORDS)])
                  && !(req_we && !req_atomic && wb_count + (WbW + 1)'(wb_push) >= (WbW + 1)'(WB_DEPTH));
  assign accept    = req_valid && req_ready;
  assign ram_re    = accept || state == REPLAY;

  // Probes: read the tags in one cycle, drop the line in the next.
  logic p_read, p_valid, p_mine;  // p_mine: it is the line that is being fetched
  logic [WAYS-1:0] p_hit;
  assign p_read    = prb_valid && !p_valid && state != REPLAY;
  assign prb_ready = p_valid;
  assign p_mine    = p_valid && (state == REFILL || state == REPLAY) && prb_line == s1_addr[63:6];
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) p_valid <= 1'b0;
    else p_valid <= p_read;
  end
  assign ram_raddr = state == REPLAY ? s1_addr : req_addr[63:3];
  assign last_beat = state == REFILL && m_rsp_valid && got == 4'd7;

  // --------------------------------------------------------------------- RAMs
  assign fill_we = state == REFILL && m_rsp_valid ? victim : '0;

  rv_ram #(
      .DEPTH(SETS), .WIDTH(WAYS * TagW), .WE_W(WAYS)
  ) u_tag (
      .clk, .re(ram_re || p_read), .raddr(p_read ? prb_line[6+:SetW] : ram_raddr[6+:SetW]), .rdata(tag_q),
      .we(last_beat ? victim : '0), .waddr(s1_set), .wdata({WAYS{s1_addr[63-:TagW]}})
  );

  logic [SetW+2:0] w_word;  // the word that is written
  assign w_word = {s1_set, state == REFILL ? got[2:0] : s1_addr[5:3]};
  for (genvar w = 0; w < WAYS; w++) begin : g_way
    logic [WORDS-1:0][7:0] we;
    always_comb begin
      we = '0;
      for (int k = 0; k < WORDS; k++)
        if (WORDS == 1 || k == int'(w_word) % WORDS) we[k] = fill_we[w] ? 8'hff : (wb_push && hit_way[w] ? s1_wstrb : 8'h00);
    end
    rv_ram #(
        .DEPTH(SETS * 8 / WORDS), .WIDTH(64 * WORDS), .WE_W(8 * WORDS)
    ) u_data (
        .clk, .re(ram_re), .raddr(ram_raddr[5+SetW-:RowW]), .rdata(data_q[w]),
        .we, .waddr(w_word[SetW+2-:RowW]),
        .wdata({WORDS{state == REFILL ? m_rsp_rdata : s1_wdata}})
    );
    assign hit_way[w] = line_valid[s1_set][w] && tag_q[w] == s1_addr[63-:TagW];
    // In REPLAY the read was too early for the tag of the new line; p_mine is for it.
    assign p_hit[w]   = line_valid[prb_line[6+:SetW]][w] && tag_q[w] == prb_line[63-:TagW]
                     && !(state == REPLAY && victim[w] && prb_line[6+:SetW] == s1_set);
  end

  always_comb begin
    rsp_rdata = '0;
    for (int w = 0; w < WAYS; w++) if (hit_way[w]) rsp_rdata |= data_q[w];
    if (s1_unc || lone) rsp_rdata = {WORDS{unc_data}};
  end
  assign rsp_valid = state == RUN && s1_valid && (!s1_we || s1_atomic) && s1_done;
  assign rsp_err   = s1_err;

  // Replace an invalid way if there is one, otherwise go round robin.
  always_comb begin
    victim_n = WAYS'(1) << rr;
    for (int w = WAYS - 1; w >= 0; w--) if (!line_valid[s1_set][w]) victim_n = WAYS'(1) << w;
  end

  // -------------------------------------------------------------- memory port
  assign m_req_valid = wb_count != '0 || (state == REFILL && !sent[3])
                    || (state == UNCACHED && sent == '0);
  logic m_wr;  // from the write buffer
  assign m_wr         = wb_count != '0;
  assign m_req_we     = m_wr || (state == UNCACHED && s1_we);
  assign m_req_atomic = !m_wr && state == UNCACHED && s1_atomic;
  assign m_req_funct5 = s1_funct5;
  // Not the writes: nothing depends on them but what is in the cache.
  assign m_req_track  = !m_wr && (state == REFILL || !s1_we);
  assign wb_pop      = wb_count != '0 && m_req_ready;
  always_comb begin
    m_req_wdata = wb[wb_head[WbW-1:0]][8+:64];
    m_req_wstrb = wb[wb_head[WbW-1:0]][7:0];
    m_req_addr  = {s1_addr[63:6], state == UNCACHED ? s1_addr[5:3] : sent[2:0], 3'b000};
    if (m_wr) m_req_addr = {wb[wb_head[WbW-1:0]][72+:61], 3'b000};
    else begin
      m_req_wdata = s1_wdata;
      m_req_wstrb = s1_wstrb;
    end
  end
  assign wr_idle = wb_count == '0 && !wb_push;
  assign wr_done = wr_idle && wr_out == '0;

  // Lines come with the last word of a refill, and go when their way is needed,
  // by a probe, before an atomic operation, or all at once.
  logic l_take, l_atomic;
  assign l_take   = state == DRAIN && wb_count == '0 && wr_out == '0 && !s1_unc;
  assign l_atomic = state == RUN && s1_valid && s1_atomic && s1_we && !unc_done;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) for (int s = 0; s < SETS; s++) line_valid[s] <= '0;
    else
      for (int s = 0; s < SETS; s++)
        line_valid[s] <= inval ? '0
                       : (line_valid[s] | (last_beat && !stale && !spoiled && !p_mine && s1_set == SetW'(s) ? victim : '0))
                       & ~((l_take && s1_set == SetW'(s) ? victim_n : '0)
                           | (l_atomic && s1_set == SetW'(s) ? hit_way : '0)
                           | (p_mine && s1_set == SetW'(s) ? victim : '0)
                           | (p_valid && prb_line[6+:SetW] == SetW'(s) ? p_hit : '0));
  end

  always_ff @(posedge clk) begin
    if (m_rsp_valid && (state == UNCACHED || (state == REFILL && got[2:0] == s1_addr[5:3]))) unc_data <= m_rsp_rdata;
    if (wb_push) wb[wb_tail[WbW-1:0]] <= {s1_addr, s1_wdata, s1_wstrb};
    if (accept) begin
      s1_we    <= req_we;
      s1_err   <= req_err;
      s1_unc   <= (req_unc && !req_we) || req_atomic;
      s1_atomic <= req_atomic;
      s1_funct5 <= req_funct5;
      s1_addr  <= req_addr[63:3];
      s1_wdata <= req_wdata;
      s1_wstrb <= req_wstrb;
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state    <= RUN;
      s1_valid <= 1'b0;
      victim   <= '0;
      rr       <= '0;
      sent     <= '0;
      got      <= '0;
      stale    <= 1'b0;
      spoiled  <= 1'b0;
      unc_done <= 1'b0;
      lone     <= 1'b0;
      wb_head  <= '0;
      wb_tail  <= '0;
      wr_out   <= '0;
    end else begin
      if (wb_push) wb_tail <= wb_tail + 1'b1;
      if (wb_pop) wb_head <= wb_head + 1'b1;
      wr_out <= wr_out + 8'(wb_pop) - 8'(m_rsp_valid && state != REFILL && state != UNCACHED);
      if (accept) begin
        unc_done <= 1'b0;
        lone     <= 1'b0;
      end

      case (state)
        RUN:
        if (accept) s1_valid <= 1'b1;
        else if (s1_done) s1_valid <= 1'b0;
        else if (s1_valid) state <= DRAIN;
        DRAIN:  // earlier writes must be in memory before the line is read
        if (wb_count == '0 && wr_out == '0 && s1_unc) begin
          state <= UNCACHED;
          sent  <= '0;
        end else if (l_take) begin
          state   <= REFILL;
          victim  <= victim_n;
          rr      <= rr + 1'b1;
          sent    <= '0;
          got     <= '0;
          stale   <= 1'b0;
          spoiled <= 1'b0;
        end
        REFILL: begin
          if (m_req_ready && !sent[3]) sent <= sent + 1'b1;
          if (m_rsp_valid) got <= got + 1'b1;
          if (last_beat) state <= REPLAY;
        end
        UNCACHED: begin
          if (m_req_ready && sent == '0) sent <= 4'd1;
          if (m_rsp_valid) begin
            state    <= RUN;
            unc_done <= 1'b1;
          end
        end
        default: begin  // REPLAY: read the RAMs again
          state <= RUN;
          lone  <= spoiled || p_mine;
        end
      endcase

      if (p_mine) spoiled <= 1'b1;
      if (inval) stale <= 1'b1;
    end
  end

  logic unused;
  assign unused = &{1'b0, req_addr[2:0], ram_raddr};

  assert property (@(posedge clk) disable iff (!rst_n) $onehot0(hit_way) || !s1_valid || state != RUN || unc_done || lone);
  assert property (@(posedge clk) disable iff (!rst_n) p_valid |-> prb_valid && $stable(prb_line) && $onehot0(p_hit));
  // A spoiled line has only one word for the answer.
  assert property (@(posedge clk) disable iff (!rst_n) prb_valid |-> WORDS == 1);
endmodule
