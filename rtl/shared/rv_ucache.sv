// Unified outer cache, for the second and the third level. 64-byte lines,
// write-back, write-allocate, one 8-byte access per cycle.
//
// Both sides speak the protocol of the simulation memory: every accepted
// request, read or write, gets one response, in order. Accesses take effect in
// the order in which they are accepted, so this is the point where all agents
// above see the same memory. Levels can be stacked.
//
// Misses do not block. A line that is being fetched has a buffer (MSHR), which
// also collects writes to the line. Responses wait in a queue for their turn.
// A line that was written completely is not fetched, and a write that misses
// waits a little for the rest of its line.
//
//   0  read the tags
//   1  compare; start the access to the data, or use a line buffer
//   2+ data, DATA_LAT cycles
//
// Tags, valid and dirty bits are in RAM and are cleared after reset.
module rv_ucache #(
    parameter int unsigned SETS     = 1024,
    parameter int unsigned WAYS     = 8,
    parameter int unsigned MSHRS    = 8,
    parameter int unsigned QUEUE    = 32,  // responses that wait, power of two
    parameter int unsigned DATA_LAT = 2,   // cycles for reading the data RAM
    parameter int unsigned GATHER   = 15,  // cycles that a write waits for others
    parameter int unsigned ADDR_W   = 40
) (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        req_valid,
    output logic        req_ready,
    input  logic        req_we,
    input  logic [63:0] req_addr,  // 8-byte aligned
    input  logic [63:0] req_wdata,
    input  logic [ 7:0] req_wstrb,
    output logic        rsp_valid,
    output logic [63:0] rsp_rdata,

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
  localparam int unsigned TagW = ADDR_W - 6 - SetW;
  localparam int unsigned MsW = $clog2(MSHRS);
  localparam int unsigned QW = $clog2(QUEUE);
  localparam int unsigned OutW = MsW + 4;  // room for all lines and one written back
  localparam int unsigned GatW = $clog2(GATHER + 1);

  typedef logic [ADDR_W-1:6] line_t;
  typedef struct packed {
    logic            valid;
    logic            dirty;
    logic [TagW-1:0] tag;
  } tag_t;
  // A buffer keeps its line until it is in the RAM (INSTALL), and then its data
  // until all responses that need them are gone (LINGER).
  typedef enum logic [1:0] {FREE, BUSY, INSTALL, LINGER} state_e;

  state_e ms_state[MSHRS];
  line_t ms_line[MSHRS];
  logic [WayW-1:0] ms_way[MSHRS];
  logic [7:0][63:0] ms_data[MSHRS];
  logic [7:0][7:0] ms_mask[MSHRS];  // written bytes; memory has older ones
  logic [7:0] ms_got[MSHRS];
  logic [2:0] ms_first[MSHRS], ms_recv[MSHRS];
  logic [3:0] ms_sent[MSHRS];
  logic [GatW-1:0] ms_wait[MSHRS];
  logic [QW:0] ms_refs[MSHRS];      // responses that take their data from here
  logic [MSHRS-1:0] ms_vdirty;      // the line in its way must be saved first
  line_t ms_vline[MSHRS];

  // -------------------------------------------------------------- stage 0, tags
  logic s1_valid, s1_we, s1_go, accept, init;
  logic [ADDR_W-1:3] s1_addr;
  logic [63:0] s1_wdata;
  logic [7:0] s1_wstrb;
  logic [QW-1:0] s1_slot;
  logic [SetW-1:0] s1_set, init_set, tag_set, fw_set, tag_raddr;
  line_t s1_line;
  logic [2:0] s1_word;
  tag_t [WAYS-1:0] tag_q, tags;
  logic [WAYS-1:0] tag_we, fw_we;
  tag_t tag_d, fw_d;

  logic [QW:0] q_head, q_tail;
  logic q_full;

  assign q_full    = q_tail - q_head == (QW + 1)'(QUEUE);
  assign req_ready = !init && !q_full && (!s1_valid || s1_go);
  assign accept    = req_valid && req_ready;
  assign s1_line   = s1_addr[ADDR_W-1:6];
  assign s1_set    = s1_addr[6+:SetW];
  assign s1_word   = s1_addr[5:3];
  assign tag_raddr = s1_valid && !s1_go ? s1_set : req_addr[6+:SetW];

  rv_ram #(
      .DEPTH(SETS), .WIDTH(WAYS * $bits(tag_t)), .WE_W(WAYS)
  ) u_tag (
      .clk, .re(1'b1), .raddr(tag_raddr), .rdata(tag_q),
      .we(tag_we), .waddr(tag_set), .wdata({WAYS{tag_d}})
  );
  // The RAM shows a write only from the next read on.
  always_comb
    for (int w = 0; w < WAYS; w++) tags[w] = fw_we[w] && fw_set == s1_set ? fw_d : tag_q[w];

  // ------------------------------------------------------------ stage 1, decide
  logic [WAYS-1:0] hit_way, busy_way;
  logic [MSHRS-1:0] ms_match;
  logic [MsW-1:0] match_i, free_i;
  logic [WayW-1:0] hit_i, vic_i, try_, rr;
  logic hit, matched, installing, has_free, has_vic, alloc, rd_hit, wr_hit, merge;
  always_comb begin
    hit_i = '0;
    for (int w = 0; w < WAYS; w++) begin
      hit_way[w] = tags[w].valid && tags[w].tag == s1_addr[ADDR_W-1-:TagW];
      if (hit_way[w]) hit_i = WayW'(w);
    end
    match_i    = '0;
    free_i     = '0;
    has_free   = 1'b0;
    busy_way   = '0;
    installing = 1'b0;
    for (int i = MSHRS - 1; i >= 0; i--) begin
      ms_match[i] = (ms_state[i] == BUSY || ms_state[i] == INSTALL) && ms_line[i] == s1_line;
      if (ms_match[i]) begin
        match_i    = MsW'(i);
        installing = ms_state[i] == INSTALL;
      end
      if (ms_state[i] == FREE) begin
        free_i   = MsW'(i);
        has_free = 1'b1;
      end
      if ((ms_state[i] == BUSY || ms_state[i] == INSTALL) && ms_line[i][6+:SetW] == s1_set)
        busy_way[ms_way[i]] = 1'b1;
    end
    // Replace an invalid way if there is one, otherwise go round robin.
    has_vic = 1'b0;
    vic_i   = '0;
    try_    = '0;
    for (int o = WAYS - 1; o >= 0; o--) begin
      try_ = rr + WayW'(o);
      if (!busy_way[try_]) begin
        vic_i   = try_;
        has_vic = 1'b1;
      end
    end
    for (int w = WAYS - 1; w >= 0; w--) if (!busy_way[w] && !tags[w].valid) vic_i = WayW'(w);
  end
  assign hit     = hit_way != '0;
  assign matched = ms_match != '0;
  // A write must not change what an earlier read is still waiting for.
  assign merge   = s1_valid && matched && !installing && !(s1_we && ms_refs[match_i] != '0);
  assign rd_hit  = s1_valid && !matched && hit && !s1_we;
  assign wr_hit  = s1_valid && !matched && hit && s1_we;
  assign alloc   = s1_valid && !matched && !hit && has_free && has_vic;
  assign s1_go   = merge || rd_hit || wr_hit || alloc;

  // ------------------------------------------------------------------ data RAM
  // Hits go first. Saving and installing lines use the cycles that are left.
  logic [SetW+WayW+2:0] dr_addr, dw_addr;
  logic dr_en, dw_install;
  logic [7:0] dw_we;
  logic [63:0] dw_data, dr_q;

  logic ev_busy, ev_read;
  logic [MsW-1:0] ev_m;
  line_t ev_line;
  logic [WayW-1:0] ev_way;
  logic [3:0] ev_asked, ev_have, ev_sent;
  logic [7:0][63:0] ev_buf;

  logic in_busy, in_tag;
  logic [MsW-1:0] in_m;
  logic [3:0] in_cnt;

  assign ev_read    = ev_busy && !ev_asked[3] && !rd_hit;
  assign dr_en      = rd_hit || ev_read;
  assign dr_addr    = rd_hit ? {s1_set, hit_i, s1_word} : {ev_line[6+:SetW], ev_way, ev_asked[2:0]};
  assign dw_install = in_busy && !in_cnt[3] && !wr_hit;
  assign dw_we      = wr_hit ? s1_wstrb : {8{dw_install}};
  assign dw_addr    = wr_hit ? {s1_set, hit_i, s1_word} : {ms_line[in_m][6+:SetW], ms_way[in_m], in_cnt[2:0]};
  assign dw_data    = wr_hit ? s1_wdata : ms_data[in_m][in_cnt[2:0]];
  rv_ram #(
      .DEPTH(SETS * WAYS * 8), .WIDTH(64), .WE_W(8)
  ) u_data (
      .clk, .re(dr_en), .raddr(dr_addr), .rdata(dr_q), .we(dw_we), .waddr(dw_addr), .wdata(dw_data)
  );

  typedef struct packed {
    logic          valid;
    logic          evict;
    logic [QW-1:0] slot;
  } rd_t;
  rd_t rd_pipe[DATA_LAT];
  logic [63:0] rd_data[DATA_LAT];
  rd_t rd_out;
  logic [63:0] rd_word;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) for (int i = 0; i < DATA_LAT; i++) rd_pipe[i] <= '0;
    else begin
      rd_pipe[0] <= '{valid: dr_en, evict: !rd_hit, slot: s1_slot};
      for (int i = 1; i < DATA_LAT; i++) rd_pipe[i] <= rd_pipe[i-1];
    end
  end
  assign rd_data[0] = dr_q;
  for (genvar i = 1; i < DATA_LAT; i++) begin : g_rd
    always_ff @(posedge clk) rd_data[i] <= rd_data[i-1];
  end
  assign rd_out  = rd_pipe[DATA_LAT-1];
  assign rd_word = rd_data[DATA_LAT-1];

  // ---------------------------------------------------------------- tag updates
  // At a miss the old line goes away at once. The new one becomes valid when
  // all of it is in the RAM.
  assign in_tag = in_busy && in_cnt[3] && !alloc && !wr_hit;
  always_comb begin
    tag_we  = '0;
    tag_set = s1_set;
    tag_d   = '0;
    if (init) begin
      tag_we  = '1;
      tag_set = init_set;
    end else if (alloc) tag_we[vic_i] = 1'b1;
    else if (wr_hit) begin
      tag_we[hit_i] = !tags[hit_i].dirty;
      tag_d         = '{valid: 1'b1, dirty: 1'b1, tag: tags[hit_i].tag};
    end else if (in_tag) begin
      tag_we[ms_way[in_m]] = 1'b1;
      tag_set              = ms_line[in_m][6+:SetW];
      tag_d                = '{valid: 1'b1, dirty: ms_mask[in_m] != '0, tag: ms_line[in_m][ADDR_W-1-:TagW]};
    end
  end

  // ------------------------------------------------------------------- responses
  typedef struct packed {
    logic           buffer;  // data are in a line buffer
    logic [MsW-1:0] m;
    logic [2:0]     word;
  } slot_t;
  slot_t q_slot[QUEUE];
  slot_t front;
  logic [QUEUE-1:0] q_ready;
  logic [63:0] q_data[QUEUE];
  logic [QW-1:0] q_front;
  logic pop, take_ram, take_mem;
  logic rsp_we;  // the response from below
  logic [MsW-1:0] rsp_m;
  logic [2:0] rsp_word;
  logic [63:0] mem_word;
  assign q_front  = q_head[QW-1:0];
  assign front    = q_slot[q_front];
  // Data that are read for the first response do not go through the queue.
  assign take_ram = rd_out.valid && !rd_out.evict && rd_out.slot == q_front;
  // Nor does the word that arrives for it from below.
  assign take_mem = front.buffer && m_rsp_valid && !rsp_we && rsp_m == front.m && rsp_word == front.word;
  assign pop      = q_head != q_tail
                 && (q_ready[q_front] || take_ram || take_mem || (front.buffer && ms_got[front.m][front.word]));

  // A byte that was written before stays as it is.
  always_comb begin
    mem_word = m_rsp_rdata;
    for (int b = 0; b < 8; b++)
      if (ms_mask[rsp_m][rsp_word][b]) mem_word[8*b+:8] = ms_data[rsp_m][rsp_word][8*b+:8];
  end

  always_ff @(posedge clk) begin
    rsp_rdata <= take_ram ? rd_word : take_mem ? mem_word : front.buffer ? ms_data[front.m][front.word] : q_data[q_front];
    if (rd_out.valid && !rd_out.evict) q_data[rd_out.slot] <= rd_word;
    if (accept) q_slot[q_tail[QW-1:0]] <= '0;
    if (s1_go && !s1_we && !rd_hit) q_slot[s1_slot] <= '{buffer: 1'b1, m: matched ? match_i : free_i, word: s1_word};
  end

  // ----------------------------------------------------------------- lower level
  // Saved lines go before fetches. A line that is about to be saved cannot be
  // fetched before that.
  logic [MSHRS-1:0] can_send, can_install;
  logic [MsW-1:0] send_i, inst_i, save_i;
  logic ev_send, m_fire, out_full;
  logic [MsW:0] out[1<<OutW];  // {write, buffer}
  logic [OutW:0] out_head, out_tail;
  always_comb begin
    send_i = '0;
    inst_i = '0;
    save_i = '0;
    for (int i = MSHRS - 1; i >= 0; i--) begin
      can_send[i] = ms_state[i] == BUSY && !ms_sent[i][3] && ms_wait[i] == '0
                 && (ms_mask[i] != '1 || ms_sent[i] != '0)  // nothing to fetch
                 && !(ev_busy && ev_line == ms_line[i]);
      for (int j = 0; j < MSHRS; j++) if (ms_vdirty[j] && ms_vline[j] == ms_line[i]) can_send[i] = 1'b0;
      can_install[i] = ms_state[i] == BUSY && ms_got[i] == '1 && !ms_vdirty[i];
      if (can_send[i]) send_i = MsW'(i);
      if (can_install[i]) inst_i = MsW'(i);
      if (ms_vdirty[i]) save_i = MsW'(i);
    end
  end
  assign out_full    = out_tail - out_head >= (OutW + 1)'((1 << OutW) - 1);
  assign ev_send     = ev_busy && ev_sent < ev_have;
  assign m_req_valid = (ev_send || can_send != '0) && !out_full;
  assign m_req_we    = ev_send;
  assign m_req_wstrb = '1;
  assign m_req_wdata = ev_buf[ev_sent[2:0]];
  assign m_req_addr  = 64'(ev_send ? {ev_line, ev_sent[2:0], 3'b000}
                                   : {ms_line[send_i], ms_first[send_i] + ms_sent[send_i][2:0], 3'b000});
  assign m_fire      = m_req_valid && m_req_ready;
  assign {rsp_we, rsp_m} = out[out_head[OutW-1:0]];
  assign rsp_word    = ms_first[rsp_m] + ms_recv[rsp_m];

  always_ff @(posedge clk) begin
    if (m_fire) out[out_tail[OutW-1:0]] <= {ev_send, send_i};
    if (rd_out.valid && rd_out.evict) ev_buf[ev_have[2:0]] <= rd_word;
    if (!ev_busy) begin
      ev_m    <= save_i;
      ev_line <= ms_vline[save_i];
      ev_way  <= ms_way[save_i];
    end
    if (!in_busy) in_m <= inst_i;
    if (alloc) begin
      ms_line[free_i]  <= s1_line;
      ms_way[free_i]   <= vic_i;
      ms_first[free_i] <= s1_word;
      ms_vline[free_i] <= {tags[vic_i].tag, s1_set};
    end
    // A byte that was written stays as it is when the line arrives.
    if (m_rsp_valid && !rsp_we)
      for (int b = 0; b < 8; b++)
        if (!ms_mask[rsp_m][rsp_word][b]) ms_data[rsp_m][rsp_word][8*b+:8] <= m_rsp_rdata[8*b+:8];
    if ((alloc || merge) && s1_we)
      for (int b = 0; b < 8; b++)
        if (s1_wstrb[b]) ms_data[matched ? match_i : free_i][s1_word][8*b+:8] <= s1_wdata[8*b+:8];
    if (accept) begin
      s1_we    <= req_we;
      s1_addr  <= req_addr[ADDR_W-1:3];
      s1_wdata <= req_wdata;
      s1_wstrb <= req_wstrb;
      s1_slot  <= q_tail[QW-1:0];
    end
    fw_set <= tag_set;
    fw_d   <= tag_d;
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      init      <= 1'b1;
      init_set  <= '0;
      s1_valid  <= 1'b0;
      fw_we     <= '0;
      rr        <= '0;
      q_head    <= '0;
      q_tail    <= '0;
      q_ready   <= '0;
      rsp_valid <= 1'b0;
      out_head  <= '0;
      out_tail  <= '0;
      ev_busy   <= 1'b0;
      ev_asked  <= '0;
      ev_have   <= '0;
      ev_sent   <= '0;
      in_busy   <= 1'b0;
      in_cnt    <= '0;
      ms_vdirty <= '0;
      for (int i = 0; i < MSHRS; i++) begin
        ms_state[i] <= FREE;
        ms_mask[i]  <= '0;
        ms_got[i]   <= '0;
        ms_recv[i]  <= '0;
        ms_sent[i]  <= '0;
        ms_wait[i]  <= '0;
        ms_refs[i]  <= '0;
      end
    end else begin
      init_set <= init_set + 1'b1;
      if (init_set == SetW'(SETS - 1)) init <= 1'b0;
      s1_valid <= accept || (s1_valid && !s1_go);
      fw_we    <= tag_we;

      // Responses
      if (accept) begin
        q_tail                  <= q_tail + 1'b1;
        q_ready[q_tail[QW-1:0]] <= 1'b0;
      end
      if (s1_go && s1_we) q_ready[s1_slot] <= 1'b1;
      if (rd_out.valid && !rd_out.evict) q_ready[rd_out.slot] <= 1'b1;
      if (pop) q_head <= q_head + 1'b1;
      rsp_valid <= pop;

      // Line buffers
      for (int i = 0; i < MSHRS; i++) begin
        ms_refs[i] <= ms_refs[i] + (QW + 1)'(s1_go && !s1_we && !rd_hit && MsW'(i) == (matched ? match_i : free_i))
                                 - (QW + 1)'(pop && front.buffer && front.m == MsW'(i));
        if (ms_wait[i] != '0) ms_wait[i] <= ms_wait[i] - 1'b1;
        if (ms_state[i] == BUSY && ms_mask[i] == '1 && ms_sent[i] == '0) begin
          ms_sent[i] <= 4'd8;
          ms_got[i]  <= '1;
        end
        if (ms_state[i] == LINGER && ms_refs[i] == '0) ms_state[i] <= FREE;
      end
      if (m_fire && !ev_send) ms_sent[send_i] <= ms_sent[send_i] + 1'b1;
      if (m_rsp_valid && !rsp_we) begin
        ms_got[rsp_m][rsp_word] <= 1'b1;
        ms_recv[rsp_m]          <= ms_recv[rsp_m] + 1'b1;
      end
      if (merge && !s1_we) ms_wait[match_i] <= '0;
      if (merge && s1_we) ms_mask[match_i][s1_word] <= ms_mask[match_i][s1_word] | s1_wstrb;
      if (alloc) begin
        rr                <= rr + 1'b1;
        ms_state[free_i]  <= BUSY;
        ms_mask[free_i]   <= s1_we ? 64'(s1_wstrb) << {s1_word, 3'b000} : '0;
        ms_got[free_i]    <= '0;
        ms_recv[free_i]   <= '0;
        ms_sent[free_i]   <= '0;
        ms_wait[free_i]   <= s1_we ? GatW'(GATHER) : '0;
        ms_vdirty[free_i] <= tags[vic_i].valid && tags[vic_i].dirty;
      end

      // Lower level
      if (m_fire) out_tail <= out_tail + 1'b1;
      if (m_rsp_valid) out_head <= out_head + 1'b1;

      // Save an old line
      if (!ev_busy && ms_vdirty != '0) begin
        ev_busy  <= 1'b1;
        ev_asked <= '0;
        ev_have  <= '0;
        ev_sent  <= '0;
      end
      if (ev_read) ev_asked <= ev_asked + 1'b1;
      if (rd_out.valid && rd_out.evict) begin
        ev_have <= ev_have + 1'b1;
        if (ev_have == 4'd7) ms_vdirty[ev_m] <= 1'b0;
      end
      if (m_fire && ev_send) begin
        ev_sent <= ev_sent + 1'b1;
        if (ev_sent == 4'd7) ev_busy <= 1'b0;
      end

      // Install a new line
      if (!in_busy && can_install != '0) begin
        in_busy          <= 1'b1;
        in_cnt           <= '0;
        ms_state[inst_i] <= INSTALL;
      end
      if (dw_install) in_cnt <= in_cnt + 1'b1;
      if (in_tag) begin
        in_busy        <= 1'b0;
        ms_state[in_m] <= LINGER;
      end
    end
  end

  logic unused;
  assign unused = &{1'b0, req_addr};

  assert property (@(posedge clk) disable iff (!rst_n) accept |-> req_addr[63:ADDR_W] == '0 && req_addr[2:0] == '0);
  assert property (@(posedge clk) disable iff (!rst_n) init |-> !s1_valid);
  assert property (@(posedge clk) disable iff (!rst_n) s1_valid |-> $onehot0(hit_way) && $onehot0(ms_match));
  assert property (@(posedge clk) disable iff (!rst_n) s1_valid && ms_match != '0 |-> !hit);
  assert property (@(posedge clk) disable iff (!rst_n) m_rsp_valid |-> out_head != out_tail);
  assert property (@(posedge clk) disable iff (!rst_n) in_busy |-> ms_state[in_m] == INSTALL);
endmodule
