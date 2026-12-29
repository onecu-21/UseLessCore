// L1 cache, used for both instructions and data. 64-byte lines, blocking,
// one access per cycle on hits with the response one cycle after acceptance.
//
// Writes go through to memory and do not allocate, so memory is always up to
// date and no line ever needs writing back. Only reads get a response, in
// order. An uncached read takes the path of a miss, but fetches only one word
// and keeps nothing. With 64 sets a way is one 4 KiB page, which leaves no
// aliases once virtual memory is added.
module rv_cache #(
    parameter int unsigned SETS     = 64,
    parameter int unsigned WAYS     = 8,
    parameter int unsigned WB_DEPTH = 4,  // write buffer entries, power of two
    parameter int unsigned WORDS    = 1   // words (8 bytes) in a response, power of two
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        inval,    // drop all lines
    output logic        wr_idle,  // every accepted write has reached memory

    input  logic        req_valid,
    output logic        req_ready,
    input  logic        req_we,
    input  logic        req_unc,  // uncached read, for device registers
    input  logic        req_err,  // answer with an error, without any access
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
    input  logic        m_rsp_valid,
    input  logic [63:0] m_rsp_rdata
);
  localparam int unsigned SetW = $clog2(SETS);
  localparam int unsigned WayW = $clog2(WAYS);
  localparam int unsigned TagW = 64 - 6 - SetW;
  localparam int unsigned WbW = $clog2(WB_DEPTH);
  localparam int unsigned RowW = $clog2(SETS * 8 / WORDS);  // rows in a data RAM

  typedef enum logic [2:0] {RUN, DRAIN, REFILL, REPLAY, UNCACHED} state_e;
  state_e state;

  // Access in the compare stage. A miss stays here until its line arrives.
  logic s1_valid, s1_we, s1_err, s1_unc, unc_done;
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
  logic stale;  // invalidated while refilling

  logic [SetW-1:0] s1_set;
  logic hit, s1_done, accept, ram_re, last_beat;
  logic [63:3] ram_raddr;

  logic [132:0] wb[WB_DEPTH];  // {addr, data, strobes}
  logic [WbW:0] wb_head, wb_tail, wb_count;
  logic wb_push, wb_pop;
  logic [7:0] wr_out;  // writes accepted by memory but not yet answered

  assign s1_set    = s1_addr[6+:SetW];
  assign hit       = hit_way != '0;
  assign s1_done   = s1_err || s1_we || (s1_unc ? unc_done : hit);
  assign wb_count  = wb_tail - wb_head;
  assign wb_push   = state == RUN && s1_valid && s1_we;

  // A read right behind a write to a word that it returns waits for the RAM update.
  assign req_ready = state == RUN && (!s1_valid || s1_done)
                  && !(s1_valid && s1_we && !req_we && s1_addr[63:3+$clog2(WORDS)] == req_addr[63:3+$clog2(WORDS)])
                  && !(req_we && wb_count + (WbW + 1)'(wb_push) >= (WbW + 1)'(WB_DEPTH));
  assign accept    = req_valid && req_ready;
  assign ram_re    = accept || state == REPLAY;
  assign ram_raddr = state == REPLAY ? s1_addr : req_addr[63:3];
  assign last_beat = state == REFILL && m_rsp_valid && got == 4'd7;

  // --------------------------------------------------------------------- RAMs
  assign fill_we = state == REFILL && m_rsp_valid ? victim : '0;

  rv_ram #(
      .DEPTH(SETS), .WIDTH(WAYS * TagW), .WE_W(WAYS)
  ) u_tag (
      .clk, .re(ram_re), .raddr(ram_raddr[6+:SetW]), .rdata(tag_q),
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
  end

  always_comb begin
    rsp_rdata = '0;
    for (int w = 0; w < WAYS; w++) if (hit_way[w]) rsp_rdata |= data_q[w];
    if (s1_unc) rsp_rdata = {WORDS{unc_data}};
  end
  assign rsp_valid = state == RUN && s1_valid && !s1_we && s1_done;
  assign rsp_err   = s1_err;

  // Replace an invalid way if there is one, otherwise go round robin.
  always_comb begin
    victim_n = WAYS'(1) << rr;
    for (int w = WAYS - 1; w >= 0; w--) if (!line_valid[s1_set][w]) victim_n = WAYS'(1) << w;
  end

  // -------------------------------------------------------------- memory port
  assign m_req_valid = wb_count != '0 || (state == REFILL && !sent[3])
                    || (state == UNCACHED && sent == '0);
  assign m_req_we    = wb_count != '0;
  assign wb_pop      = wb_count != '0 && m_req_ready;
  always_comb begin
    m_req_wdata = wb[wb_head[WbW-1:0]][8+:64];
    m_req_wstrb = wb[wb_head[WbW-1:0]][7:0];
    m_req_addr  = {s1_addr[63:6], state == UNCACHED ? s1_addr[5:3] : sent[2:0], 3'b000};
    if (m_req_we) m_req_addr = {wb[wb_head[WbW-1:0]][72+:61], 3'b000};
  end
  assign wr_idle = wb_count == '0 && !wb_push;

  always_ff @(posedge clk) begin
    if (state == UNCACHED && m_rsp_valid) unc_data <= m_rsp_rdata;
    if (wb_push) wb[wb_tail[WbW-1:0]] <= {s1_addr, s1_wdata, s1_wstrb};
    if (accept) begin
      s1_we    <= req_we;
      s1_err   <= req_err;
      s1_unc   <= req_unc && !req_we;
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
      unc_done <= 1'b0;
      wb_head  <= '0;
      wb_tail  <= '0;
      wr_out   <= '0;
      for (int s = 0; s < SETS; s++) line_valid[s] <= '0;
    end else begin
      if (wb_push) wb_tail <= wb_tail + 1'b1;
      if (wb_pop) wb_head <= wb_head + 1'b1;
      wr_out <= wr_out + 8'(wb_pop) - 8'(m_rsp_valid && state != REFILL && state != UNCACHED);
      if (accept) unc_done <= 1'b0;

      case (state)
        RUN:
        if (accept) s1_valid <= 1'b1;
        else if (s1_done) s1_valid <= 1'b0;
        else if (s1_valid) state <= DRAIN;
        DRAIN:  // earlier writes must be in memory before the line is read
        if (wb_count == '0 && wr_out == '0 && s1_unc) begin
          state <= UNCACHED;
          sent  <= '0;
        end else if (wb_count == '0 && wr_out == '0) begin
          state              <= REFILL;
          victim             <= victim_n;
          line_valid[s1_set] <= line_valid[s1_set] & ~victim_n;
          rr                 <= rr + 1'b1;
          sent               <= '0;
          got                <= '0;
          stale              <= 1'b0;
        end
        REFILL: begin
          if (m_req_ready && !sent[3]) sent <= sent + 1'b1;
          if (m_rsp_valid) got <= got + 1'b1;
          if (last_beat) begin
            state <= REPLAY;
            if (!stale) line_valid[s1_set] <= line_valid[s1_set] | victim;
          end
        end
        UNCACHED: begin
          if (m_req_ready && sent == '0) sent <= 4'd1;
          if (m_rsp_valid) begin
            state    <= RUN;
            unc_done <= 1'b1;
          end
        end
        default: state <= RUN;  // REPLAY: read the RAMs again
      endcase

      if (inval) begin
        stale <= 1'b1;
        for (int s = 0; s < SETS; s++) line_valid[s] <= '0;
      end
    end
  end

  logic unused;
  assign unused = &{1'b0, req_addr[2:0], ram_raddr};

  assert property (@(posedge clk) disable iff (!rst_n) $onehot0(hit_way) || !s1_valid);
endmodule
