// L1 data cache of the P-core. 64-byte lines; RP reads and one write per cycle.
// Every read port has its own copy of the RAMs, and the write port one of the
// tags, so accesses never compete for a bank.
//
// A read is answered in the cycle after it was accepted, always: with the data,
// or with a miss. The load queue then sends the read again when `fill` names
// the line it waits for, so a miss never holds up other accesses. Up to MSHRS
// lines are fetched at the same time.
//
// Writes go through to memory and do not allocate, so memory is always up to
// date and no line ever needs writing back. They get no answer. The memory
// performs requests to one line in order, and waiting writes go before the reads of a
// line, so a line contains every write that came before its miss. A write to a
// line that is being fetched waits for it.
//
// An uncached read misses once, reads one word, and finds it when it comes
// again. With 64 sets a way is one 4 KiB page, which leaves no aliases.
// Atomics go the same way: the memory system does them, and the word is their
// answer. The cache drops its copy of the line. An SC and an atomic with `rl` wait
// until all earlier writes have taken effect. An SC also waits for a fetch of its
// line. After that nothing puts this core into the directory again on its way.
//
// Before another agent writes to a line that this cache may have, there comes a
// probe. It is taken after two cycles, always: the memory may do nothing else
// before that. `prb_take` is the last cycle in which reads find the old line. If the
// line is just being fetched, it is not kept, and its reads miss again. While this
// happens, the oldest load reads its word uncached. So it gets one, no matter how
// often others write.
module p_dcache #(
    parameter int unsigned SETS     = 64,
    parameter int unsigned WAYS     = 8,   // more than MSHRS
    parameter int unsigned MSHRS    = 4,   // power of two
    parameter int unsigned WB_DEPTH = 4,   // write buffer entries, power of two
    parameter int unsigned OUT_MAX  = 32,  // outstanding memory requests, power of two
    localparam int unsigned RP      = p_pkg::LPORTS,
    localparam int unsigned IdW     = $clog2(MSHRS + 1)
) (
    input  logic        clk,
    input  logic        rst_n,
    output logic        wr_done,   // every accepted write has taken effect in memory

    input  logic        prb_valid,
    output logic        prb_take,
    input  logic [63:6] prb_line,

    input  logic [RP-1:0]       rd_valid,
    output logic [RP-1:0]       rd_ready,
    // These are for the last port only
    input  logic                rd_unc,    // uncached: from a device register, or an atomic
    input  logic                rd_atomic,
    input  logic                rd_rl,
    input  logic [4:0]          rd_funct5,
    input  logic [7:0]          rd_strb,   // the bytes that are wanted, for devices
    input  logic                rd_oldest, // oldest instruction, no older store in the queue
    input  logic [RP-1:0][63:3] rd_addr,
    input  logic [RP-1:0]       rsp_kill,  // the read of the cycle before must not fetch its line
    output logic [RP-1:0]       rsp_hit,   // for the read of the cycle before
    output logic [RP-1:0][63:0] rsp_rdata,
    output logic [RP-1:0]       rsp_wait,  // after a miss: wait for `rsp_id`, or try again at once
    output logic [RP-1:0][IdW-1:0] rsp_id,
    output logic [MSHRS:0] fill,   // these are there for a read in the next cycle

    input  logic        wr_valid,
    output logic        wr_ready,
    input  logic [63:3] wr_addr,
    input  logic [63:0] wr_data,
    input  logic [ 7:0] wr_strb,   // these two also for an atomic, in the cycle after the read

    output logic        m_req_valid,
    input  logic        m_req_ready,
    output logic        m_req_we,
    output logic [63:0] m_req_addr,
    output logic [63:0] m_req_wdata,
    output logic [ 7:0] m_req_wstrb,
    output logic        m_req_atomic,  // LR, or with m_req_we an AMO or SC
    output logic [ 4:0] m_req_funct5,
    output logic        m_req_track,   // from now on there must be a probe before the line changes
    input  logic        m_rsp_valid,
    input  logic [63:0] m_rsp_rdata
);
  localparam int unsigned SetW = $clog2(SETS);
  localparam int unsigned WayW = $clog2(WAYS);
  localparam int unsigned TagW = 64 - 6 - SetW;
  localparam int unsigned WbW = $clog2(WB_DEPTH);
  localparam int unsigned MsW = $clog2(MSHRS);
  localparam int unsigned OutW = $clog2(OUT_MAX);

  typedef enum logic [1:0] {WRITE, LINE, WORD} kind_e;

  // ------------------------------------------------------------ compare stage
  // Reads leave after one cycle. A write may have to stay.
  logic [RP-1:0] s1_valid, hit, miss;
  logic s1_unc, s1_atomic, s1_rl, s1_oldest;
  logic [4:0] s1_funct5;
  logic [7:0] s1_strb;
  logic [RP-1:0][63:3] s1_addr;
  logic w1_valid, w1_hold;
  logic [63:3] w1_addr;
  logic [63:0] w1_data;
  logic [7:0] w1_strb;

  logic [WAYS-1:0] line_valid[SETS];
  logic [RP-1:0][WAYS-1:0] hit_way;
  logic [WAYS-1:0] w1_hit, victim, busy_way, fill_we;
  logic [RP-1:0][WAYS-1:0][TagW-1:0] tag_q;
  logic [WAYS-1:0][TagW-1:0] w1_tag;
  logic [RP-1:0][WAYS-1:0][63:0] data_q;
  logic [WayW-1:0] rr;

  // Lines being fetched, in a ring: allocated, requested and received in order
  logic [MSHRS-1:0] ms_valid, w1_match, ms_stale;  // stale: the line will not be kept
  logic [RP-1:0][MSHRS-1:0] ms_match;
  logic [63:6] ms_line[MSHRS];
  logic [WAYS-1:0] ms_way[MSHRS];
  logic [MsW:0] alloc_ptr, send_ptr, recv_ptr;
  logic [MsW-1:0] alloc_i, send_i, recv_i, fin_i;
  logic [2:0] sent, got;
  logic alloc, last_beat, fin;  // fin: one cycle after the last word

  logic unc_start, unc_busy, unc_want, unc_done;  // busy until used / to be requested / data is there
  logic [63:0] unc_data, unc_wdata;
  logic [63:3] unc_addr;
  logic unc_atomic, unc_we;
  logic [4:0] unc_funct5;
  logic [7:0] unc_strb;

  // Probes: read the tags for the writes in one cycle, drop the line in the next.
  logic p_read, p_valid;
  logic [WAYS-1:0] p_hit;
  logic [MSHRS-1:0] p_match;
  logic [7:0] careful;  // cycles for which the oldest load does not count on a line

  logic [132:0] wb[WB_DEPTH];  // {addr, data, strobes}
  logic [WbW:0] wb_head, wb_tail, wb_count;
  logic wb_push, wb_pop;

  kind_e out[OUT_MAX];  // what each outstanding request was
  kind_e m_kind, rsp_kind;
  logic [OutW:0] out_head, out_tail;
  logic out_full, m_fire, line_rsp, word_rsp;
  logic [OutW:0] wr_open;  // writes without an answer

  assign alloc_i  = alloc_ptr[MsW-1:0];
  assign send_i   = send_ptr[MsW-1:0];
  assign recv_i   = recv_ptr[MsW-1:0];
  assign wb_count = wb_tail - wb_head;

  // A write waits while its line is on the way, or the RAM is in use by a fill.
  // One that stays has to read its tags again after a probe.
  assign w1_hold  = w1_valid && (w1_match != '0 || (w1_hit & fill_we) != '0 || p_valid);
  assign wb_push  = w1_valid && !w1_hold;
  assign wr_done  = wb_count == '0 && !w1_valid && wr_open == '0;
  assign wr_ready = !w1_hold && !p_read && wb_count + (WbW + 1)'(w1_valid) < (WbW + 1)'(WB_DEPTH);

  // A read right behind a write to the same word waits for the RAM update. The
  // offset in the page decides, because the rest of the address comes late.
  always_comb
    for (int p = 0; p < RP; p++) rd_ready[p] = !(w1_valid && w1_addr[11:3] == rd_addr[p][11:3]);

  // --------------------------------------------------------------------- RAMs
  logic [SetW-1:0] w1_rset;
  logic [WAYS-1:0] tag_we;
  assign fill_we  = line_rsp ? ms_way[recv_i] : '0;
  assign tag_we   = last_beat ? fill_we : '0;
  assign w1_rset  = p_read ? prb_line[6+:SetW] : w1_hold ? w1_addr[6+:SetW] : wr_addr[6+:SetW];
  assign p_read   = prb_valid && !p_valid;
  assign prb_take = p_valid;

  rv_ram #(
      .DEPTH(SETS), .WIDTH(WAYS * TagW), .WE_W(WAYS)
  ) u_wtag (
      .clk, .re(wr_valid || w1_hold || p_read), .raddr(w1_rset), .rdata(w1_tag),
      .we(tag_we), .waddr(ms_line[recv_i][6+:SetW]), .wdata({WAYS{ms_line[recv_i][63-:TagW]}})
  );
  for (genvar w = 0; w < WAYS; w++) begin : g_whit
    assign w1_hit[w] = line_valid[w1_addr[6+:SetW]][w] && w1_tag[w] == w1_addr[63-:TagW];
    assign p_hit[w]  = line_valid[prb_line[6+:SetW]][w] && w1_tag[w] == prb_line[63-:TagW];
  end
  for (genvar p = 0; p < RP; p++) begin : g_port
    rv_ram #(
        .DEPTH(SETS), .WIDTH(WAYS * TagW), .WE_W(WAYS)
    ) u_tag (
        .clk, .re(rd_valid[p]), .raddr(rd_addr[p][6+:SetW]), .rdata(tag_q[p]),
        .we(tag_we), .waddr(ms_line[recv_i][6+:SetW]), .wdata({WAYS{ms_line[recv_i][63-:TagW]}})
    );
    for (genvar w = 0; w < WAYS; w++) begin : g_way
      logic [7:0] we;
      assign we = fill_we[w] ? 8'hff : (wb_push && w1_hit[w] ? w1_strb : 8'h00);
      rv_ram #(
          .DEPTH(SETS * 8), .WIDTH(64), .WE_W(8)
      ) u_data (
          .clk, .re(rd_valid[p]), .raddr(rd_addr[p][3+:SetW+3]), .rdata(data_q[p][w]), .we,
          .waddr(fill_we[w] ? {ms_line[recv_i][6+:SetW], got} : w1_addr[3+:SetW+3]),
          .wdata(fill_we[w] ? m_rsp_rdata : w1_data)
      );
      assign hit_way[p][w] = line_valid[s1_addr[p][6+:SetW]][w] && tag_q[p][w] == s1_addr[p][63-:TagW];
    end
  end

  // ------------------------------------------------------------------ answers
  logic [RP-1:0] unc;  // the port has a read that ends without a line
  logic order_ok, drop;
  logic [MSHRS-1:0] gone;  // of the lines that are being fetched
  assign unc = {s1_unc || (s1_oldest && (unc_busy || (careful != '0 && hit_way[RP-1] == '0))), {(RP - 1){1'b0}}};
  always_comb begin
    for (int p = 0; p < RP; p++) begin
      hit[p]       = unc[p] ? unc_done : hit_way[p] != '0;
      rsp_rdata[p] = '0;
      for (int w = 0; w < WAYS; w++) if (hit_way[p][w]) rsp_rdata[p] |= data_q[p][w];
      if (unc[p]) rsp_rdata[p] = unc_data;
    end
  end
  assign rsp_hit = s1_valid & hit;

  always_comb begin
    for (int i = 0; i < MSHRS; i++) begin
      w1_match[i] = ms_valid[i] && ms_line[i] == w1_addr[63:6];
      p_match[i]  = p_valid && ms_valid[i] && ms_line[i] == prb_line;
      for (int p = 0; p < RP; p++) ms_match[p][i] = ms_valid[i] && ms_line[i] == s1_addr[p][63:6];
    end
  end

  // One read per cycle can start to fetch a line. `rsp_kill` comes too late to
  // choose another one.
  logic [$clog2(RP)-1:0] ap;
  always_comb begin
    ap = '0;
    for (int p = 0; p < RP; p++) begin
      miss[p] = s1_valid[p] && !unc[p] && !hit[p] && ms_match[p] == '0;
      if (miss[p]) ap = ($clog2(RP))'(p);
    end
  end
  assign alloc     = miss[ap] && !rsp_kill[ap] && !ms_valid[alloc_i];
  // The oldest instruction has only committed stores before it. They go first.
  assign order_ok  = !s1_atomic ? !w1_valid && !rsp_kill[RP-1]
                   : s1_funct5 == 5'b00011 ? wr_done && ms_match[RP-1] == '0 : s1_rl ? wr_done : !w1_valid;
  assign unc_start = s1_valid[RP-1] && unc[RP-1] && !unc_busy && ((s1_unc && !s1_atomic) || order_ok);
  always_comb begin
    for (int p = 0; p < RP; p++) begin
      rsp_wait[p] = 1'b1;
      if (unc[p]) begin
        rsp_id[p]   = IdW'(MSHRS);
        rsp_wait[p] = unc_busy || unc_start;
      end else if (ms_match[p] != '0) begin
        rsp_id[p] = '0;
        for (int i = 0; i < MSHRS; i++) if (ms_match[p][i]) rsp_id[p] = IdW'(i);
        rsp_wait[p] = !(fin && ms_match[p][fin_i]);
      end else if (ms_valid[alloc_i]) rsp_id[p] = IdW'(recv_i);  // no room: wait for the next line
      else begin
        rsp_id[p]   = IdW'(alloc_i);
        rsp_wait[p] = ap == ($clog2(RP))'(p) || (!rsp_kill[ap] && s1_addr[p][63:6] == s1_addr[ap][63:6]);
      end
    end
  end
  always_comb begin
    fill = '0;
    if (last_beat) fill[IdW'(recv_i)] = 1'b1;
    fill[MSHRS] = word_rsp;
  end

  // Replace an invalid way if there is one, otherwise go round robin. Ways
  // that already wait for a line are taken.
  logic [WayW-1:0] vw;
  always_comb begin
    busy_way = '0;
    for (int i = 0; i < MSHRS; i++)
      if (ms_valid[i] && ms_line[i][6+:SetW] == s1_addr[ap][6+:SetW]) busy_way |= ms_way[i];
    victim = '0;
    for (int o = WAYS - 1; o >= 0; o--) begin
      vw = rr + WayW'(o);
      if (!busy_way[vw]) victim = WAYS'(1) << vw;
    end
    for (int w = WAYS - 1; w >= 0; w--)
      if (!line_valid[s1_addr[ap][6+:SetW]][w] && !busy_way[w]) victim = WAYS'(1) << w;
  end

  // -------------------------------------------------------------- memory port
  assign out_full = out_tail - out_head == (OutW + 1)'(OUT_MAX);
  always_comb begin
    m_req_wdata = wb[wb_head[WbW-1:0]][8+:64];
    m_req_wstrb = wb[wb_head[WbW-1:0]][7:0];
    if (wb_count == '0) begin
      m_req_wdata = unc_wdata;
      m_req_wstrb = unc_strb;
    end
    if (wb_count != '0) begin
      m_kind     = WRITE;
      m_req_addr = {wb[wb_head[WbW-1:0]][72+:61], 3'b000};
    end else if (unc_want) begin
      m_kind     = WORD;
      m_req_addr = {unc_addr, 3'b000};
    end else begin
      m_kind     = LINE;
      m_req_addr = {ms_line[send_i], sent, 3'b000};
    end
  end
  assign m_req_valid = (wb_count != '0 || unc_want || send_ptr != alloc_ptr) && !out_full;
  assign m_req_we     = m_kind == WRITE || (m_kind == WORD && unc_we);
  assign m_req_atomic = m_kind == WORD && unc_atomic;
  assign m_req_funct5 = unc_funct5;
  // Writes too: a load may have taken the value from the store queue. It must hear
  // of the next write to the line, like a load that found it in the cache.
  assign m_req_track  = m_kind != WORD || (unc_atomic && !unc_we);
  assign m_fire      = m_req_valid && m_req_ready;
  assign wb_pop      = m_fire && m_kind == WRITE;

  assign rsp_kind  = out[out_head[OutW-1:0]];
  assign line_rsp  = m_rsp_valid && rsp_kind == LINE;
  assign word_rsp  = m_rsp_valid && rsp_kind == WORD;
  assign last_beat = line_rsp && got == 3'd7;

  always_ff @(posedge clk) begin
    if (m_fire) out[out_tail[OutW-1:0]] <= m_kind;
    if (word_rsp) unc_data <= m_rsp_rdata;
    if (unc_start) begin
      unc_addr   <= s1_addr[RP-1];
      unc_atomic <= s1_atomic;
      unc_we     <= s1_atomic && s1_funct5 != 5'b00010;
      unc_funct5 <= s1_funct5;
      unc_wdata  <= wr_data;
      unc_strb   <= s1_atomic ? wr_strb : s1_strb;
    end
    if (wb_push) wb[wb_tail[WbW-1:0]] <= {w1_addr, w1_data, w1_strb};
    if (alloc) begin
      ms_line[alloc_i] <= s1_addr[ap][63:6];
      ms_way[alloc_i]  <= victim;
    end
    s1_unc    <= rd_unc;
    s1_atomic <= rd_unc && rd_atomic;
    s1_rl     <= rd_rl;
    s1_funct5 <= rd_funct5;
    s1_strb   <= rd_strb;
    s1_oldest <= rd_oldest;
    s1_addr <= rd_addr;
    if (!w1_hold) begin
      w1_addr <= wr_addr;
      w1_data <= wr_data;
      w1_strb <= wr_strb;
    end
    fin_i <= recv_i;
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      s1_valid  <= '0;
      w1_valid  <= 1'b0;
      ms_valid  <= '0;
      alloc_ptr <= '0;
      send_ptr  <= '0;
      recv_ptr  <= '0;
      sent      <= '0;
      got       <= '0;
      fin       <= 1'b0;
      rr        <= '0;
      unc_busy  <= 1'b0;
      unc_want  <= 1'b0;
      unc_done  <= 1'b0;
      wb_head   <= '0;
      wb_tail   <= '0;
      out_head  <= '0;
      out_tail  <= '0;
      wr_open   <= '0;
      p_valid   <= 1'b0;
      ms_stale  <= '0;
      careful   <= '0;
    end else begin
      s1_valid <= rd_valid & rd_ready;
      w1_valid <= (wr_valid && wr_ready) || w1_hold;
      wb_tail  <= wb_tail + (WbW + 1)'(wb_push);
      wb_head  <= wb_head + (WbW + 1)'(wb_pop);
      out_tail <= out_tail + (OutW + 1)'(m_fire);
      out_head <= out_head + (OutW + 1)'(m_rsp_valid);
      wr_open  <= wr_open + (OutW + 1)'(wb_pop) - (OutW + 1)'(m_rsp_valid && rsp_kind == WRITE);
      p_valid  <= p_read;

      if (m_fire && m_kind == LINE) begin
        sent <= sent + 1'b1;
        if (sent == 3'd7) send_ptr <= send_ptr + 1'b1;
      end
      if (line_rsp) got <= got + 1'b1;
      if (last_beat) recv_ptr <= recv_ptr + 1'b1;
      // The line becomes valid when a read can see all of it.
      fin <= last_beat;
      if (fin) ms_valid[fin_i] <= 1'b0;
      for (int i = 0; i < MSHRS; i++) if (gone[i]) ms_stale[i] <= 1'b1;
      if (p_match != '0 || (fin && ms_stale[fin_i])) careful <= '1;
      else if (careful != '0) careful <= careful - 1'b1;
      if (alloc) begin
        ms_stale[alloc_i] <= 1'b0;
        ms_valid[alloc_i] <= 1'b1;
        alloc_ptr         <= alloc_ptr + 1'b1;
        rr                <= rr + 1'b1;
      end

      if (unc_start) unc_want <= 1'b1;
      else if (m_fire && m_kind == WORD) unc_want <= 1'b0;
      if (unc_start) unc_busy <= 1'b1;
      if (word_rsp) unc_done <= 1'b1;
      else if (rsp_hit[RP-1] && unc[RP-1]) begin
        unc_done <= 1'b0;
        unc_busy <= 1'b0;
      end
    end
  end

  // Lines come when all of their words are there, and go when their way is needed,
  // by a probe, or before an atomic operation.
  assign drop = unc_start && s1_atomic && s1_funct5 != 5'b00010;
  assign gone = p_match | (drop ? ms_match[RP-1] : '0);
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) for (int s = 0; s < SETS; s++) line_valid[s] <= '0;
    else
      for (int s = 0; s < SETS; s++)
        line_valid[s] <= (line_valid[s] | (fin && !ms_stale[fin_i] && !gone[fin_i]
                                           && ms_line[fin_i][6+:SetW] == SetW'(s) ? ms_way[fin_i] : '0))
                       & ~((alloc && s1_addr[ap][6+:SetW] == SetW'(s) ? victim : '0)
                           | (drop && s1_addr[RP-1][6+:SetW] == SetW'(s) ? hit_way[RP-1] : '0)
                           | (p_valid && prb_line[6+:SetW] == SetW'(s) ? p_hit : '0));
  end

  for (genvar p = 0; p < RP; p++) begin : g_check
    assert property (@(posedge clk) disable iff (!rst_n) $onehot0(hit_way[p]) || !s1_valid[p]);
    assert property (@(posedge clk) disable iff (!rst_n) $onehot0(ms_match[p]) || !s1_valid[p]);
  end
  assert property (@(posedge clk) disable iff (!rst_n) $onehot0(w1_hit) || !w1_valid || p_valid);
  assert property (@(posedge clk) disable iff (!rst_n) p_valid |-> prb_valid && $stable(prb_line) && $onehot0(p_hit));
  // A write uses its own tags, also after a probe has used the RAM.
  assert property (@(posedge clk) disable iff (!rst_n) wb_push |-> $past(w1_rset) == w1_addr[6+:SetW]);
  // What an atomic may not pass
  assert property (@(posedge clk) disable iff (!rst_n) unc_start && s1_atomic |-> !w1_valid);
  assert property (@(posedge clk) disable iff (!rst_n) unc_start && s1_atomic && (s1_rl || s1_funct5 == 5'b00011) |=> wr_open == '0);
  for (genvar i = 0; i < MSHRS; i++) begin : g_check_sc
    assert property (@(posedge clk) disable iff (!rst_n) m_fire && m_req_atomic && unc_funct5 == 5'b00011
                     |-> !(ms_valid[i] && ms_line[i] == unc_addr[63:6]));
  end
  assert property (@(posedge clk) disable iff (!rst_n) unc_busy && s1_valid[RP-1] && (s1_unc || s1_oldest) |-> s1_addr[RP-1] == unc_addr);
  assert property (@(posedge clk) disable iff (!rst_n) alloc |-> $onehot(victim));
  assert property (@(posedge clk) disable iff (!rst_n) m_rsp_valid |-> out_head != out_tail);
  assert property (@(posedge clk) disable iff (!rst_n) wb_count <= (WbW + 1)'(WB_DEPTH));
endmodule
