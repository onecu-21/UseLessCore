// L1 data cache of the P-core. 64-byte lines, one access per cycle.
//
// A read is answered in the cycle after it was accepted, always: with the data,
// or with a miss. The load queue then sends the read again when `fill` names
// the line it waits for, so a miss never holds up other accesses. Up to MSHRS
// lines are fetched at the same time.
//
// Writes go through to memory and do not allocate, so memory is always up to
// date and no line ever needs writing back. They get no answer. The memory
// performs requests in order, and waiting writes go before the reads of a
// line, so a line contains every write that came before its miss. A write to a
// line that is being fetched waits for it.
//
// An uncached read misses once, reads one word, and finds it when it comes
// again. With 64 sets a way is one 4 KiB page, which leaves no aliases.
module p_dcache #(
    parameter int unsigned SETS     = 64,
    parameter int unsigned WAYS     = 8,   // more than MSHRS
    parameter int unsigned MSHRS    = 4,   // power of two
    parameter int unsigned WB_DEPTH = 4,   // write buffer entries, power of two
    parameter int unsigned OUT_MAX  = 32,  // outstanding memory requests, power of two
    localparam int unsigned IdW     = $clog2(MSHRS + 1)
) (
    input  logic        clk,
    input  logic        rst_n,
    output logic        wr_idle,   // every accepted write has reached memory

    input  logic        req_valid,
    output logic        req_ready,
    input  logic        req_we,
    input  logic        req_unc,   // uncached read, for device registers
    input  logic [63:0] req_addr,  // 8-byte aligned
    input  logic [63:0] req_wdata,
    input  logic [ 7:0] req_wstrb,
    input  logic        rsp_kill,  // the read of the cycle before must not fetch its line
    output logic        rsp_hit,   // for the read of the cycle before
    output logic [63:0] rsp_rdata,
    output logic        rsp_wait,  // after a miss: wait for `rsp_id`, or try again at once
    output logic [IdW-1:0] rsp_id,
    output logic [MSHRS:0] fill,   // these are there for a read in the next cycle

    output logic        m_req_valid,
    input  logic        m_req_ready,
    output logic        m_req_we,
    output logic [63:0] m_req_addr,
    output logic [63:0] m_req_wdata,
    output logic [ 7:0] m_req_wstrb,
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
  // Only a write can stay here for more than one cycle.
  logic s1_valid, s1_we, s1_unc, s1_hold, accept, hit;
  logic [63:3] s1_addr;
  logic [63:0] s1_wdata;
  logic [7:0] s1_wstrb;
  logic [SetW-1:0] s1_set;

  logic [WAYS-1:0] line_valid[SETS];
  logic [WAYS-1:0] hit_way, victim, busy_way, fill_we;
  logic [WAYS-1:0][TagW-1:0] tag_q;
  logic [WAYS-1:0][63:0] data_q;
  logic [WayW-1:0] rr;

  // Lines being fetched, in a ring: allocated, requested and received in order
  logic [MSHRS-1:0] ms_valid, ms_match;
  logic [63:6] ms_line[MSHRS];
  logic [WAYS-1:0] ms_way[MSHRS];
  logic [MsW:0] alloc_ptr, send_ptr, recv_ptr;
  logic [MsW-1:0] alloc_i, send_i, recv_i, match_i, fin_i;
  logic [2:0] sent, got;
  logic alloc, last_beat, fin;  // fin: one cycle after the last word

  logic unc_start, unc_want, unc_done;  // to be requested / data is there
  logic [63:0] unc_data;
  logic [63:3] unc_addr;

  logic [132:0] wb[WB_DEPTH];  // {addr, data, strobes}
  logic [WbW:0] wb_head, wb_tail, wb_count;
  logic wb_push, wb_pop;

  kind_e out[OUT_MAX];  // what each outstanding request was
  kind_e m_kind, rsp_kind;
  logic [OutW:0] out_head, out_tail;
  logic out_full, m_fire, line_rsp, word_rsp;

  assign s1_set   = s1_addr[6+:SetW];
  assign alloc_i  = alloc_ptr[MsW-1:0];
  assign send_i   = send_ptr[MsW-1:0];
  assign recv_i   = recv_ptr[MsW-1:0];
  assign wb_count = wb_tail - wb_head;

  // A write waits while its line is on the way, or the RAM is in use by a fill.
  assign s1_hold  = s1_valid && s1_we && (ms_match != '0 || (hit_way & fill_we) != '0);
  assign wb_push  = s1_valid && s1_we && !s1_hold;
  assign wr_idle  = wb_count == '0 && !(s1_valid && s1_we);

  // A read right behind a write to the same word waits for the RAM update. The
  // offset in the page decides, because the rest of the address comes late.
  assign req_ready = !s1_hold && !(s1_valid && s1_we && !req_we && s1_addr[11:3] == req_addr[11:3])
                  && !(req_we && wb_count + (WbW + 1)'(s1_valid && s1_we) >= (WbW + 1)'(WB_DEPTH));
  assign accept    = req_valid && req_ready;

  // --------------------------------------------------------------------- RAMs
  logic [63:3] ram_raddr;
  logic ram_re;
  assign ram_re    = accept || s1_hold;
  assign ram_raddr = s1_hold ? s1_addr : req_addr[63:3];
  assign fill_we   = line_rsp ? ms_way[recv_i] : '0;

  rv_ram #(
      .DEPTH(SETS), .WIDTH(WAYS * TagW), .WE_W(WAYS)
  ) u_tag (
      .clk, .re(ram_re), .raddr(ram_raddr[6+:SetW]), .rdata(tag_q),
      .we(last_beat ? fill_we : '0), .waddr(ms_line[recv_i][6+:SetW]),
      .wdata({WAYS{ms_line[recv_i][63-:TagW]}})
  );
  for (genvar w = 0; w < WAYS; w++) begin : g_way
    logic [7:0] we;
    assign we = fill_we[w] ? 8'hff : (wb_push && hit_way[w] ? s1_wstrb : 8'h00);
    rv_ram #(
        .DEPTH(SETS * 8), .WIDTH(64), .WE_W(8)
    ) u_data (
        .clk, .re(ram_re), .raddr(ram_raddr[3+:SetW+3]), .rdata(data_q[w]), .we,
        .waddr(fill_we[w] ? {ms_line[recv_i][6+:SetW], got} : s1_addr[3+:SetW+3]),
        .wdata(fill_we[w] ? m_rsp_rdata : s1_wdata)
    );
    assign hit_way[w] = line_valid[s1_set][w] && tag_q[w] == s1_addr[63-:TagW];
  end

  // ------------------------------------------------------------------ answers
  assign hit = s1_unc ? unc_done : hit_way != '0;
  always_comb begin
    rsp_rdata = '0;
    for (int w = 0; w < WAYS; w++) if (hit_way[w]) rsp_rdata |= data_q[w];
    if (s1_unc) rsp_rdata = unc_data;
  end
  assign rsp_hit = s1_valid && !s1_we && hit;

  always_comb begin
    match_i = '0;
    for (int i = 0; i < MSHRS; i++) begin
      ms_match[i] = ms_valid[i] && ms_line[i] == s1_addr[63:6];
      if (ms_match[i]) match_i = MsW'(i);
    end
  end
  assign alloc     = s1_valid && !s1_we && !s1_unc && !rsp_kill && !hit && ms_match == '0 && !ms_valid[alloc_i];
  assign unc_start = s1_valid && !s1_we && s1_unc && !unc_done;
  // If there is no room for another line, wait for the next one that arrives.
  always_comb begin
    if (s1_unc) rsp_id = IdW'(MSHRS);
    else if (ms_match != '0) rsp_id = IdW'(match_i);
    else if (alloc) rsp_id = IdW'(alloc_i);
    else rsp_id = IdW'(recv_i);
    rsp_wait = s1_unc || !(fin && ms_match[fin_i]);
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
      if (ms_valid[i] && ms_line[i][6+:SetW] == s1_set) busy_way |= ms_way[i];
    victim = '0;
    for (int o = WAYS - 1; o >= 0; o--) begin
      vw = rr + WayW'(o);
      if (!busy_way[vw]) victim = WAYS'(1) << vw;
    end
    for (int w = WAYS - 1; w >= 0; w--)
      if (!line_valid[s1_set][w] && !busy_way[w]) victim = WAYS'(1) << w;
  end

  // -------------------------------------------------------------- memory port
  assign out_full = out_tail - out_head == (OutW + 1)'(OUT_MAX);
  always_comb begin
    m_req_wdata = wb[wb_head[WbW-1:0]][8+:64];
    m_req_wstrb = wb[wb_head[WbW-1:0]][7:0];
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
  assign m_req_we    = m_kind == WRITE;
  assign m_fire      = m_req_valid && m_req_ready;
  assign wb_pop      = m_fire && m_kind == WRITE;

  assign rsp_kind  = out[out_head[OutW-1:0]];
  assign line_rsp  = m_rsp_valid && rsp_kind == LINE;
  assign word_rsp  = m_rsp_valid && rsp_kind == WORD;
  assign last_beat = line_rsp && got == 3'd7;

  always_ff @(posedge clk) begin
    if (m_fire) out[out_tail[OutW-1:0]] <= m_kind;
    if (word_rsp) unc_data <= m_rsp_rdata;
    if (unc_start) unc_addr <= s1_addr;
    if (wb_push) wb[wb_tail[WbW-1:0]] <= {s1_addr, s1_wdata, s1_wstrb};
    if (alloc) begin
      ms_line[alloc_i] <= s1_addr[63:6];
      ms_way[alloc_i]  <= victim;
    end
    if (!s1_hold) begin  // not `accept`, which comes late
      s1_we    <= req_we;
      s1_unc   <= req_unc && !req_we;
      s1_addr  <= req_addr[63:3];
      s1_wdata <= req_wdata;
      s1_wstrb <= req_wstrb;
    end
    fin_i <= recv_i;
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      s1_valid  <= 1'b0;
      ms_valid  <= '0;
      alloc_ptr <= '0;
      send_ptr  <= '0;
      recv_ptr  <= '0;
      sent      <= '0;
      got       <= '0;
      fin       <= 1'b0;
      rr        <= '0;
      unc_want  <= 1'b0;
      unc_done  <= 1'b0;
      wb_head   <= '0;
      wb_tail   <= '0;
      out_head  <= '0;
      out_tail  <= '0;
      for (int s = 0; s < SETS; s++) line_valid[s] <= '0;
    end else begin
      s1_valid <= accept || s1_hold;
      wb_tail  <= wb_tail + (WbW + 1)'(wb_push);
      wb_head  <= wb_head + (WbW + 1)'(wb_pop);
      out_tail <= out_tail + (OutW + 1)'(m_fire);
      out_head <= out_head + (OutW + 1)'(m_rsp_valid);

      if (m_fire && m_kind == LINE) begin
        sent <= sent + 1'b1;
        if (sent == 3'd7) send_ptr <= send_ptr + 1'b1;
      end
      if (line_rsp) got <= got + 1'b1;
      if (last_beat) recv_ptr <= recv_ptr + 1'b1;
      // The line becomes valid when a read can see all of it.
      fin <= last_beat;
      if (fin) begin
        ms_valid[fin_i] <= 1'b0;
        line_valid[ms_line[fin_i][6+:SetW]] <= line_valid[ms_line[fin_i][6+:SetW]] | ms_way[fin_i];
      end
      if (alloc) begin
        ms_valid[alloc_i] <= 1'b1;
        alloc_ptr         <= alloc_ptr + 1'b1;
        rr                <= rr + 1'b1;
        for (int w = 0; w < WAYS; w++) if (victim[w]) line_valid[s1_set][w] <= 1'b0;
      end

      if (unc_start) unc_want <= 1'b1;
      else if (m_fire && m_kind == WORD) unc_want <= 1'b0;
      if (word_rsp) unc_done <= 1'b1;
      else if (rsp_hit && s1_unc) unc_done <= 1'b0;
    end
  end

  logic unused;
  assign unused = &{1'b0, req_addr[2:0], ram_raddr};

  assert property (@(posedge clk) disable iff (!rst_n) $onehot0(hit_way) || !s1_valid);
  assert property (@(posedge clk) disable iff (!rst_n) $onehot0(ms_match) || !s1_valid);
  assert property (@(posedge clk) disable iff (!rst_n) alloc |-> $onehot(victim));
  assert property (@(posedge clk) disable iff (!rst_n) m_rsp_valid |-> out_head != out_tail);
  assert property (@(posedge clk) disable iff (!rst_n) wb_count <= (WbW + 1)'(WB_DEPTH));
endmodule
