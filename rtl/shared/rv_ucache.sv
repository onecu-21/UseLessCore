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
//
// The cache can keep the first-level caches of several cores coherent. It knows
// for every line which of them have read or written it with `req_track` (the
// directory). A core that forwards its stores to loads needs to hear of the next
// write too, even if it does not have the line, so it tracks its writes.
// Before another agent changes the line, or the line leaves this cache, these
// cores get a probe, and the access waits until all of them have dropped the
// line. So nobody can read the new value while someone still has the old one.
//
// Atomic operations are done here. They probe all copies, that of the sender too.
// SC succeeds if the directory still has the sender, which has to keep track of
// its reservation itself: a probe ends it, also when the line comes back later.
module rv_ucache #(
    parameter int unsigned SETS     = 1024,
    parameter int unsigned WAYS     = 8,
    parameter int unsigned MSHRS    = 8,
    parameter int unsigned QUEUE    = 32,  // responses that wait, power of two
    parameter int unsigned DATA_LAT = 2,   // cycles for reading the data RAM
    parameter int unsigned GATHER   = 15,  // cycles that a write waits for others
    parameter int unsigned ADDR_W   = 40,
    parameter bit          WHOLE    = 1'b0, // to memory: the 8 words of a line follow each other
    parameter int unsigned CORES    = 1    // in the directory
) (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        req_valid,
    output logic        req_ready,
    input  logic        req_we,
    input  logic [63:0] req_addr,  // 8-byte aligned
    input  logic [63:0] req_wdata,
    input  logic [ 7:0] req_wstrb,
    input  logic        req_atomic,  // with req_we: AMO or SC, on 4 or 8 bytes
    input  logic [ 4:0] req_funct5,
    input  logic [CORES-1:0] req_src,  // one-hot; 0: not in the directory
    input  logic        req_track,   // from now on the sender wants probes; not with req_atomic
    output logic        rsp_valid,
    output logic [63:0] rsp_rdata,   // AMO: the old value, SC: 0 or 1

    // A core takes the probe when it has dropped the line.
    output logic [CORES-1:0] prb_valid,
    input  logic [CORES-1:0] prb_ready,
    output logic [ADDR_W-1:6] prb_line,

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
    logic [CORES-1:0] shr;  // cores that may have the line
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
  logic [CORES-1:0] ms_shr[MSHRS];

  // -------------------------------------------------------------- stage 0, tags
  logic s1_valid, s1_we, s1_go, accept, init, s1_atomic, s1_track, s1_sc, s1_plain;
  logic [4:0] s1_funct5;
  logic [CORES-1:0] s1_src;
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
  logic want_alloc, clear;
  logic [CORES-1:0] cur_shr, hit_shr, need, prb_done;  // prb_done: for the access in stage 1
  typedef enum logic [1:0] {AT_START, AT_READ, AT_WRITE} at_e;
  at_e at_state;
  logic at_go, at_read, at_write, sc_fail, take_at;
  logic [63:0] rd_word;
  logic [WAYS-1:0] hit_way, busy_way;
  logic [MSHRS-1:0] ms_match;
  logic [MsW-1:0] match_i, free_i;
  logic [WayW-1:0] hit_i, vic_i, try_, rr;
  logic hit, matched, installing, has_free, has_vic, alloc, rd_hit, wr_hit, merge;
  logic vic_held;  // the choice stays while its copies are probed
  logic [WayW-1:0] vic_way;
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
    if (vic_held) vic_i = vic_way;
  end
  assign hit     = hit_way != '0;
  assign matched = ms_match != '0;
  // A write must not change what an earlier read is still waiting for.
  assign merge   = s1_valid && matched && !installing && !s1_atomic && clear
                && !(s1_we && ms_refs[match_i] != '0);
  assign rd_hit  = s1_valid && !matched && hit && !s1_we;
  assign wr_hit  = s1_valid && !matched && hit && s1_plain && clear;
  assign alloc   = s1_valid && want_alloc && clear;
  assign s1_go   = merge || rd_hit || wr_hit || (alloc && !s1_atomic) || at_write || sc_fail;
  assign s1_sc    = s1_atomic && s1_funct5 == 5'b00011;
  assign s1_plain = s1_we && !s1_atomic;

  // -------------------------------------------------------------------- probes
  assign want_alloc = !matched && !hit && !s1_sc && has_free && has_vic;
  assign hit_shr    = tags[hit_i].shr;
  assign cur_shr    = matched ? ms_shr[match_i] : hit_shr;
  always_comb begin
    need = '0;
    if (matched || hit) begin
      if (s1_plain) need = cur_shr & ~s1_src;
      else if (s1_atomic && (!s1_sc || (cur_shr & s1_src) != '0)) need = cur_shr;
    end else if (want_alloc && tags[vic_i].valid) need = tags[vic_i].shr;
  end
  assign clear     = (need & ~prb_done) == '0;
  assign prb_valid = s1_valid ? need & ~prb_done : '0;
  assign prb_line  = matched || hit ? s1_line : {tags[vic_i].tag, s1_set};
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      prb_done <= '0;
      vic_held <= 1'b0;
    end else begin
      prb_done <= s1_go ? '0 : prb_done | (prb_valid & prb_ready);
      vic_held <= s1_valid && want_alloc && !clear;
    end
  end
  always_ff @(posedge clk) vic_way <= vic_i;

  // ------------------------------------------------------------------- atomics
  // The line has to be in the RAM. An AMO reads the word, which is also its
  // answer, calculates, and writes.
  logic [63:0] at_old, at_rs2, at_new, at_result;
  assign at_go    = s1_valid && s1_atomic && !matched && hit && clear && at_state == AT_START;
  assign at_read  = at_go && !s1_sc;
  assign at_write = at_state == AT_WRITE || (at_go && s1_sc && (cur_shr & s1_src) != '0);
  assign sc_fail  = s1_valid && s1_sc && !matched && (!hit || (cur_shr & s1_src) == '0);
  always_comb begin
    at_old = rd_word;
    at_rs2 = s1_wdata;
    if (s1_wstrb == 8'hf0) begin
      at_old = {{32{rd_word[63]}}, rd_word[63:32]};
      at_rs2 = {{32{s1_wdata[63]}}, s1_wdata[63:32]};
    end else if (s1_wstrb == 8'h0f) begin
      at_old = {{32{rd_word[31]}}, rd_word[31:0]};
      at_rs2 = {{32{s1_wdata[31]}}, s1_wdata[31:0]};
    end
  end
  rv_amo_alu u_amo (.funct5(s1_funct5), .mem(at_old), .rs2(at_rs2), .result(at_result));
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) at_state <= AT_START;
    else if (at_read) at_state <= AT_READ;
    else if (at_state == AT_READ && take_at) at_state <= AT_WRITE;
    else if (at_state == AT_WRITE) at_state <= AT_START;
  end
  always_ff @(posedge clk) at_new <= s1_wstrb == 8'hf0 ? {at_result[31:0], 32'b0} : at_result;

  // ------------------------------------------------------------------ data RAM
  // Hits go first. Saving and installing lines use the cycles that are left.
  logic [SetW+WayW+2:0] dr_addr, dw_addr;
  logic dr_en, dw_install, s1_read, s1_write;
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

  assign s1_read    = rd_hit || at_read;
  assign s1_write   = wr_hit || at_write;
  assign ev_read    = ev_busy && !ev_asked[3] && !s1_read;
  assign dr_en      = s1_read || ev_read;
  assign dr_addr    = s1_read ? {s1_set, hit_i, s1_word} : {ev_line[6+:SetW], ev_way, ev_asked[2:0]};
  assign dw_install = in_busy && !in_cnt[3] && !s1_write;
  assign dw_we      = s1_write ? s1_wstrb : {8{dw_install}};
  assign dw_addr    = s1_write ? {s1_set, hit_i, s1_word} : {ms_line[in_m][6+:SetW], ms_way[in_m], in_cnt[2:0]};
  assign dw_data    = at_state == AT_WRITE ? at_new : s1_write ? s1_wdata : ms_data[in_m][in_cnt[2:0]];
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
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) for (int i = 0; i < DATA_LAT; i++) rd_pipe[i] <= '0;
    else begin
      rd_pipe[0] <= '{valid: dr_en, evict: !s1_read, slot: s1_slot};
      for (int i = 1; i < DATA_LAT; i++) rd_pipe[i] <= rd_pipe[i-1];
    end
  end
  assign rd_data[0] = dr_q;
  for (genvar i = 1; i < DATA_LAT; i++) begin : g_rd
    always_ff @(posedge clk) rd_data[i] <= rd_data[i-1];
  end
  assign rd_out  = rd_pipe[DATA_LAT-1];
  assign rd_word = rd_data[DATA_LAT-1];
  assign take_at = rd_out.valid && !rd_out.evict && rd_out.slot == s1_slot;

  // ---------------------------------------------------------------- tag updates
  // At a miss the old line goes away at once. The new one becomes valid when
  // all of it is in the RAM.
  logic more;  // a new core has read the line
  logic [CORES-1:0] new_shr;
  assign new_shr = s1_track && !s1_atomic ? s1_src : '0;
  assign more   = rd_hit && (new_shr & ~hit_shr) != '0;
  assign in_tag = in_busy && in_cnt[3] && !alloc && !s1_write && !more;
  always_comb begin
    tag_we  = '0;
    tag_set = s1_set;
    tag_d   = '0;
    if (init) begin
      tag_we  = '1;
      tag_set = init_set;
    end else if (alloc) tag_we[vic_i] = 1'b1;
    else if (s1_write) begin
      tag_d         = '{valid: 1'b1, dirty: 1'b1, shr: s1_atomic ? '0 : (hit_shr | new_shr) & s1_src, tag: tags[hit_i].tag};
      tag_we[hit_i] = !tags[hit_i].dirty || tag_d.shr != hit_shr;
    end else if (more) begin
      tag_we[hit_i] = 1'b1;
      tag_d         = '{valid: 1'b1, dirty: tags[hit_i].dirty, shr: hit_shr | new_shr, tag: tags[hit_i].tag};
    end else if (in_tag) begin
      tag_we[ms_way[in_m]] = 1'b1;
      tag_set              = ms_line[in_m][6+:SetW];
      tag_d                = '{valid: 1'b1, dirty: ms_mask[in_m] != '0, shr: ms_shr[in_m],
                               tag: ms_line[in_m][ADDR_W-1-:TagW]};
    end
  end

  // ------------------------------------------------------------------- responses
  typedef struct packed {
    logic           is_sc;
    logic           fail;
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
    rsp_rdata <= front.is_sc ? {63'b0, front.fail} : take_ram ? rd_word : take_mem ? mem_word : front.buffer ? ms_data[front.m][front.word] : q_data[q_front];
    if (rd_out.valid && !rd_out.evict) q_data[rd_out.slot] <= rd_word;
    if (accept) q_slot[q_tail[QW-1:0]] <= '0;
    if (s1_go && !s1_we && !rd_hit) q_slot[s1_slot] <= '{is_sc: 1'b0, fail: 1'b0, buffer: 1'b1, m: matched ? match_i : free_i, word: s1_word};
    if (s1_go && s1_sc) q_slot[s1_slot] <= '{is_sc: 1'b1, fail: sc_fail, default: '0};
  end

  // ----------------------------------------------------------------- lower level
  // Saved lines go before fetches. A line that is about to be saved cannot be
  // fetched before that. If it was written completely meanwhile, it needs no fetch, but
  // it may not get into the RAM before the old one is on its way: it could be saved
  // first, and then the old one would overwrite it. Lines are saved in turn.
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
      can_install[i] = ms_state[i] == BUSY && ms_got[i] == '1 && !ms_vdirty[i];
      for (int j = 0; j < MSHRS; j++)
        if (ms_vdirty[j] && ms_vline[j] == ms_line[i]) begin
          can_send[i]    = 1'b0;
          can_install[i] = 1'b0;
        end
      if (can_send[i]) send_i = MsW'(i);
      if (can_install[i]) inst_i = MsW'(i);
      if (ms_vdirty[i]) save_i = MsW'(i);
    end
    for (int i = MSHRS - 1; i >= 0; i--) if (ms_vdirty[i] && MsW'(i) > ev_m_q) save_i = MsW'(i);
  end
  // With WHOLE a line that has started is finished first, and an old line starts
  // when all of it has been read.
  logic part;  // a fetch is not complete
  logic [MsW-1:0] part_i, now_i;
  assign now_i = WHOLE && part ? part_i : send_i;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) part <= 1'b0;
    else if (m_fire && !ev_send) part <= ms_sent[now_i][2:0] != 3'd7;
  end
  always_ff @(posedge clk) if (!part) part_i <= send_i;
  logic [MsW-1:0] ev_m_q;  // the last one that was saved
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) ev_m_q <= '0;
    else if (ev_busy) ev_m_q <= ev_m;
  end
  assign out_full    = out_tail - out_head >= (OutW + 1)'((1 << OutW) - 1);
  assign ev_send     = ev_busy && (WHOLE ? ev_have[3] && !part : ev_sent < ev_have);
  assign m_req_valid = (ev_send || can_send != '0) && !out_full;
  assign m_req_we    = ev_send;
  assign m_req_wstrb = '1;
  assign m_req_wdata = ev_buf[ev_sent[2:0]];
  assign m_req_addr  = 64'(ev_send ? {ev_line, ev_sent[2:0], 3'b000}
                                   : {ms_line[now_i], ms_first[now_i] + ms_sent[now_i][2:0], 3'b000});
  assign m_fire      = m_req_valid && m_req_ready;
  assign {rsp_we, rsp_m} = out[out_head[OutW-1:0]];
  assign rsp_word    = ms_first[rsp_m] + ms_recv[rsp_m];

  always_ff @(posedge clk) begin
    if (m_fire) out[out_tail[OutW-1:0]] <= {ev_send, now_i};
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
    if ((alloc || merge) && s1_plain)
      for (int b = 0; b < 8; b++)
        if (s1_wstrb[b]) ms_data[matched ? match_i : free_i][s1_word][8*b+:8] <= s1_wdata[8*b+:8];
    if (accept) begin
      s1_we    <= req_we;
      s1_addr  <= req_addr[ADDR_W-1:3];
      s1_wdata <= req_wdata;
      s1_wstrb <= req_wstrb;
      s1_slot  <= q_tail[QW-1:0];
      s1_atomic <= req_atomic;
      s1_funct5 <= req_funct5;
      s1_src    <= req_src;
      s1_track  <= req_track;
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
        ms_shr[i]   <= '0;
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
      if (s1_go && (s1_plain || s1_sc)) q_ready[s1_slot] <= 1'b1;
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
      if (m_fire && !ev_send) ms_sent[now_i] <= ms_sent[now_i] + 1'b1;
      if (m_rsp_valid && !rsp_we) begin
        ms_got[rsp_m][rsp_word] <= 1'b1;
        ms_recv[rsp_m]          <= ms_recv[rsp_m] + 1'b1;
      end
      if (merge && !s1_we) ms_wait[match_i] <= '0;
      if (merge) ms_shr[match_i] <= (ms_shr[match_i] | new_shr) & (s1_we ? s1_src : '1);
      if (merge && s1_we) ms_mask[match_i][s1_word] <= ms_mask[match_i][s1_word] | s1_wstrb;
      if (alloc) begin
        rr                <= rr + 1'b1;
        ms_state[free_i]  <= BUSY;
        ms_shr[free_i]    <= new_shr;
        ms_mask[free_i]   <= s1_plain ? 64'(s1_wstrb) << {s1_word, 3'b000} : '0;
        ms_got[free_i]    <= '0;
        ms_recv[free_i]   <= '0;
        ms_sent[free_i]   <= '0;
        ms_wait[free_i]   <= s1_plain ? GatW'(GATHER) : '0;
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
  assert property (@(posedge clk) disable iff (!rst_n) accept |-> $onehot0(req_src));
  assert property (@(posedge clk) disable iff (!rst_n) accept && req_atomic |-> req_we && (req_wstrb == 8'hff || req_wstrb == 8'h0f || req_wstrb == 8'hf0));
  assert property (@(posedge clk) disable iff (!rst_n) prb_valid != '0 && !s1_go && !alloc |=> $stable(prb_line));
  assert property (@(posedge clk) disable iff (!rst_n) s1_valid |-> $onehot0(hit_way) && $onehot0(ms_match));
  assert property (@(posedge clk) disable iff (!rst_n) s1_valid && ms_match != '0 |-> !hit);
  assert property (@(posedge clk) disable iff (!rst_n) m_rsp_valid |-> out_head != out_tail);
  // Two old copies of one line would have no order.
  for (genvar i = 0; i < MSHRS; i++) begin : g_check
    for (genvar j = 0; j < i; j++) begin : g_pair
      assert property (@(posedge clk) disable iff (!rst_n) ms_vdirty[i] && ms_vdirty[j] |-> ms_vline[i] != ms_vline[j]);
    end
  end
  assert property (@(posedge clk) disable iff (!rst_n) in_busy |-> ms_state[in_m] == INSTALL);
endmodule
