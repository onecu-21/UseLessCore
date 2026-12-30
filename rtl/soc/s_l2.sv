// The memory that all cores share: L2 and L3 in banks, and the crossbar in
// front of them. The address of the line chooses the bank, so agents that work
// on different lines do not wait for each other.
//
// Agents 0 to CORES-1 have a first-level cache in the directory of the L2 and
// get probes (see rv_ucache). The others, the cores of the GPU, do not.
//
// Every accepted request gets one response, in the order of the requests of its
// agent. Requests of one agent to the same line take effect in order. To
// different lines they may not, so a fence has to wait for the responses.
//
//   request   a buffer of two for every agent, then an arbiter for every bank
//   response  each agent has slots that put the answers of the banks in order
//   probe     one at a time for every core
//
// The memory has one or more channels. The banks share them evenly, so lines that follow
// each other are on different channels.
module s_l2
  import s_pkg::*;
#(
    parameter int unsigned CORES   = 6,
    parameter int unsigned OTHERS  = 8,
    parameter int unsigned BANKS   = 8,    // power of two, at least 2
    parameter int unsigned CHANNELS = 1,   // of the memory, power of two, not more than banks
    parameter int unsigned L2_SETS = 128,  // of one bank; 512 KiB in all
    parameter int unsigned L2_WAYS = 8,
    parameter int unsigned L3_SETS = 256,  // 2 MiB in all
    parameter int unsigned L3_WAYS = 16,
    parameter int unsigned SLOTS   = 32,   // requests of one agent on their way, power of two
    parameter int unsigned PATIENCE = 8,   // the others get a turn after so many of the cores
    localparam int unsigned N      = CORES + OTHERS
) (
    input  logic clk,
    input  logic rst_n,

    input  logic [N-1:0]       req_valid,
    output logic [N-1:0]       req_ready,
    input  req_t [N-1:0]       req,
    output logic [N-1:0]       rsp_valid,
    output logic [N-1:0][63:0] rsp_rdata,

    output logic [CORES-1:0]                prb_valid,
    input  logic [CORES-1:0]                prb_ready,
    output logic [CORES-1:0][ADDR_W-1:6]    prb_line,

    // Memory, for each channel: one response for every request, in order. Requests come as whole lines:
    // 8 words without anything else in between. A read starts with the word that is
    // wanted most and wraps around at the end of the line.
    output logic [CHANNELS-1:0]       m_req_valid,
    input  logic [CHANNELS-1:0]       m_req_ready,
    output logic [CHANNELS-1:0]       m_req_we,
    output logic [CHANNELS-1:0][63:0] m_req_addr,
    output logic [CHANNELS-1:0][63:0] m_req_wdata,
    output logic [CHANNELS-1:0][ 7:0] m_req_wstrb,
    input  logic [CHANNELS-1:0]       m_rsp_valid,
    input  logic [CHANNELS-1:0][63:0] m_rsp_rdata
);
  localparam int unsigned BW = $clog2(BANKS);
  localparam int unsigned AW = N > 1 ? $clog2(N) : 1;
  localparam int unsigned SW = $clog2(SLOTS);
  localparam int unsigned Queue = 32;              // of a bank
  localparam int unsigned TW = $clog2(Queue) + 1;  // answers leave the queue one cycle early
  localparam int unsigned InAddr = ADDR_W - BW;    // address inside a bank

  typedef struct packed {
    logic [AW-1:0] agent;
    logic [SW-1:0] slot;
  } tag_t;

  // ------------------------------------------------------------------ requests
  req_t [N-1:0] head;
  logic [N-1:0] a_valid, a_fire;
  logic [N-1:0][SW-1:0] a_slot;
  logic [BANKS-1:0][N-1:0] want, grant;
  logic [BANKS-1:0] b_valid, b_ready, b_fire, b_rsp;
  logic [BANKS-1:0][AW-1:0] b_agent;
  logic [BANKS-1:0][63:0] b_rdata;
  tag_t [BANKS-1:0] b_tag;

  for (genvar a = 0; a < N; a++) begin : g_agent
    req_t buf_[2];
    logic [1:0] count;
    logic rp, wp, put;
    assign req_ready[a] = count != 2'd2;
    assign put          = req_valid[a] && req_ready[a];
    assign head[a]      = buf_[rp];
    always_ff @(posedge clk) if (put) buf_[wp] <= req[a];

    // Answers
    logic [SLOTS-1:0] done;
    logic [63:0] data[SLOTS];
    logic [SW:0] first, next;
    logic [BANKS-1:0] mine;
    logic now;
    logic [63:0] now_data;
    logic [SW-1:0] first_i;
    assign first_i    = first[SW-1:0];
    assign a_slot[a]  = next[SW-1:0];
    assign a_valid[a] = count != '0 && next - first != (SW + 1)'(SLOTS);
    always_comb begin
      now      = 1'b0;
      now_data = '0;
      for (int b = 0; b < BANKS; b++) begin
        mine[b] = b_rsp[b] && b_tag[b].agent == AW'(a);
        if (mine[b] && b_tag[b].slot == first_i) begin
          now = 1'b1;
          now_data |= b_rdata[b];
        end
      end
    end
    assign rsp_valid[a] = done[first_i] || now;
    assign rsp_rdata[a] = done[first_i] ? data[first_i] : now_data;
    always_ff @(posedge clk)
      for (int b = 0; b < BANKS; b++) if (mine[b]) data[b_tag[b].slot] <= b_rdata[b];

    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        count <= '0;
        rp    <= 1'b0;
        wp    <= 1'b0;
        done  <= '0;
        first <= '0;
        next  <= '0;
      end else begin
        count <= count + 2'(put) - 2'(a_fire[a]);
        if (put) wp <= !wp;
        if (a_fire[a]) begin
          rp   <= !rp;
          next <= next + 1'b1;
        end
        for (int b = 0; b < BANKS; b++) if (mine[b]) done[b_tag[b].slot] <= 1'b1;
        if (rsp_valid[a]) begin
          done[first_i] <= 1'b0;
          first         <= first + 1'b1;
        end
      end
    end
    assert property (@(posedge clk) disable iff (!rst_n) rsp_valid[a] |-> first != next);
  end

  always_comb begin
    a_fire = '0;
    for (int b = 0; b < BANKS; b++) begin
      for (int a = 0; a < N; a++) want[b][a] = a_valid[a] && head[a].addr[6+:BW] == BW'(b);
      if (b_ready[b]) a_fire |= grant[b];
    end
  end

  // -------------------------------------------------------------------- probes
  logic [BANKS-1:0][CORES-1:0] p_valid, p_ready;
  logic [BANKS-1:0][ADDR_W-1:6] p_line;
  for (genvar c = 0; c < CORES; c++) begin : g_probe
    logic busy, any;
    logic [BW-1:0] bank, pick;
    always_comb begin
      any  = 1'b0;
      pick = '0;
      for (int b = 0; b < BANKS; b++)
        if (p_valid[b][c]) begin
          any  = 1'b1;
          pick = BW'(b);
        end
      for (int b = 0; b < BANKS; b++) p_ready[b][c] = busy && prb_ready[c] && bank == BW'(b);
    end
    assign prb_valid[c] = busy;
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) busy <= 1'b0;
      else if (!busy) busy <= any;
      else if (prb_ready[c]) busy <= 1'b0;
    end
    always_ff @(posedge clk)
      if (!busy) begin
        bank        <= pick;
        prb_line[c] <= p_line[pick];
      end
  end

  // --------------------------------------------------------------------- banks
  logic [BANKS-1:0] mb_valid, mb_ready, mb_we, mb_rsp;
  logic [BANKS-1:0][63:0] mb_addr, mb_wdata;
  logic [BANKS-1:0][7:0] mb_wstrb;

  for (genvar b = 0; b < BANKS; b++) begin : g_bank
    // Cores go before the others, but not for ever. Within a group, take turns;
    // each group remembers its own last one. A turn is up to eight requests, to
    // the end of a line: two agents that read along the same lines would stay side
    // by side with single requests and meet again in every bank.
    logic [N-1:0] group, after;
    logic [N-1:0] pick_;  // of this bank alone: synthesis tools dislike a shared vector here
    logic [1:0][AW-1:0] last;
    logic [1:0] keep;
    logic [1:0][2:0] turns;
    logic stay, more;
    logic [$clog2(PATIENCE+1)-1:0] passed;
    logic cores_want, others_want, others_turn, hold;
    if (OTHERS != 0) begin : g_others
      assign others_want = want[b][N-1:CORES] != '0;
    end else begin : g_no_others
      assign others_want = 1'b0;
    end
    assign cores_want  = want[b][CORES-1:0] != '0;
    assign others_turn = others_want && (!cores_want || passed == ($clog2(PATIENCE + 1))'(PATIENCE)
        || (hold && want[b][last[1]]));
    always_comb begin
      for (int a = 0; a < N; a++) begin
        group[a] = want[b][a] && (a >= CORES) == others_turn;
        after[a] = group[a] && AW'(a) > last[others_turn];
      end
      stay = keep[others_turn] && group[last[others_turn]];
      pick_      = '0;
      b_agent[b] = '0;
      for (int a = N - 1; a >= 0; a--)
        if (after != '0 ? after[a] : group[a]) begin
          pick_      = '0;
          pick_[a]   = 1'b1;
          b_agent[b] = AW'(a);
        end
      if (stay) begin
        pick_                    = '0;
        pick_[last[others_turn]] = 1'b1;
        b_agent[b]               = last[others_turn];
      end
    end
    assign grant[b]   = pick_;
    assign b_valid[b] = want[b] != '0;
    assign b_fire[b]  = b_valid[b] && b_ready[b];

    req_t r;
    logic [CORES-1:0] src;
    always_comb begin
      r = '0;
      for (int a = 0; a < N; a++) if (grant[b][a]) r |= head[a];
    end
    assign more    = r.addr[5:3] != 3'd7 && !(stay && turns[others_turn] == 3'd6);
    assign src     = CORES'(grant[b]);  // agents without a cache in the directory are nobody

    // Who asked, for the answers
    tag_t who[1<<TW];
    logic [TW-1:0] who_w, who_r;
    assign b_tag[b] = who[who_r];
    always_ff @(posedge clk) if (b_fire[b]) who[who_w] <= '{agent: b_agent[b], slot: a_slot[b_agent[b]]};
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        last   <= '0;
        keep   <= '0;
        hold   <= '0;
        turns  <= '0;
        passed <= '0;
        who_w  <= '0;
        who_r  <= '0;
      end else begin
        if (b_fire[b]) begin
          last[others_turn]  <= b_agent[b];
          keep[others_turn]  <= more;
          turns[others_turn] <= stay ? turns[others_turn] + 1'b1 : '0;
          who_w <= who_w + 1'b1;
          hold <= others_turn && cores_want && more;  // the same agent goes on
          if (others_turn || !others_want) passed <= '0;
          else passed <= passed + 1'b1;
        end
        if (b_rsp[b]) who_r <= who_r + 1'b1;
      end
    end

    // Inside, the bits that choose the bank are left out.
    logic x_valid, x_ready, x_we, x_rsp;
    logic [63:0] x_addr, x_wdata, x_rdata, y_addr;
    logic [7:0] x_wstrb;
    logic [InAddr-1:6] line;
    logic no_probe, unused;
    logic [InAddr-1:6] no_line;
    assign unused     = &{1'b0, no_probe, no_line, y_addr[63:InAddr]};
    assign p_line[b]  = {line[InAddr-1:6], BW'(b)};
    assign mb_addr[b] = 64'({y_addr[InAddr-1:6], BW'(b), y_addr[5:0]});

    rv_ucache #(
        .SETS(L2_SETS), .WAYS(L2_WAYS), .MSHRS(8), .QUEUE(Queue), .DATA_LAT(2), .ADDR_W(InAddr), .CORES(CORES)
    ) u_l2 (
        .clk, .rst_n,
        .req_valid(b_valid[b]), .req_ready(b_ready[b]), .req_we(r.we),
        .req_addr(64'({r.addr[ADDR_W-1:6+BW], r.addr[5:3], 3'b000})), .req_wdata(r.wdata), .req_wstrb(r.wstrb),
        .req_atomic(r.atomic), .req_funct5(r.funct5), .req_src(src), .req_track(r.track),
        .rsp_valid(b_rsp[b]), .rsp_rdata(b_rdata[b]),
        .prb_valid(p_valid[b]), .prb_ready(p_ready[b]), .prb_line(line),
        .m_req_valid(x_valid), .m_req_ready(x_ready), .m_req_we(x_we), .m_req_addr(x_addr),
        .m_req_wdata(x_wdata), .m_req_wstrb(x_wstrb), .m_rsp_valid(x_rsp), .m_rsp_rdata(x_rdata)
    );
    rv_ucache #(
        .SETS(L3_SETS), .WAYS(L3_WAYS), .MSHRS(8), .QUEUE(Queue), .DATA_LAT(6), .ADDR_W(InAddr), .CORES(1), .WHOLE(1'b1)
    ) u_l3 (
        .clk, .rst_n,
        .req_valid(x_valid), .req_ready(x_ready), .req_we(x_we), .req_addr(x_addr), .req_wdata(x_wdata),
        .req_wstrb(x_wstrb), .req_atomic(1'b0), .req_funct5('0), .req_src(1'b0), .req_track(1'b0),
        .rsp_valid(x_rsp), .rsp_rdata(x_rdata),
        .prb_valid(no_probe), .prb_ready(1'b0), .prb_line(no_line),
        .m_req_valid(mb_valid[b]), .m_req_ready(mb_ready[b]), .m_req_we(mb_we[b]), .m_req_addr(y_addr),
        .m_req_wdata(mb_wdata[b]), .m_req_wstrb(mb_wstrb[b]), .m_rsp_valid(mb_rsp[b]), .m_rsp_rdata(m_rsp_rdata[b%CHANNELS])
    );
    assert property (@(posedge clk) disable iff (!rst_n) $onehot0(grant[b]));
    assert property (@(posedge clk) disable iff (!rst_n) b_rsp[b] |-> who_r != who_w);
  end

  // -------------------------------------------------------------------- memory
  // The banks of a channel take turns. A bank keeps its turn until its line is complete.
  localparam int unsigned MemQ = 64;  // power of two
  localparam int unsigned MW = $clog2(MemQ);
  localparam int unsigned Share = BANKS / CHANNELS;  // banks of a channel
  localparam int unsigned IW = Share > 1 ? $clog2(Share) : 1;
  for (genvar c = 0; c < CHANNELS; c++) begin : g_channel
    logic [IW-1:0] turn, chosen, owner[MemQ];
    logic [Share-1:0] valid, we;
    logic [Share-1:0][63:0] addr, wdata;
    logic [Share-1:0][7:0] wstrb;
    logic [2:0] burst;
    logic [MW:0] o_head, o_tail;
    logic o_full, m_fire;
    // Bank c + CHANNELS * i is number i here.
    for (genvar i = 0; i < Share; i++) begin : g_share
      localparam int unsigned B = c + CHANNELS * i;
      assign valid[i]    = mb_valid[B];
      assign we[i]       = mb_we[B];
      assign addr[i]     = mb_addr[B];
      assign wdata[i]    = mb_wdata[B];
      assign wstrb[i]    = mb_wstrb[B];
      assign mb_ready[B] = m_req_ready[c] && !o_full && chosen == IW'(i);
      assign mb_rsp[B]   = m_rsp_valid[c] && owner[o_head[MW-1:0]] == IW'(i);
    end
    assign o_full = o_tail - o_head == (MW + 1)'(MemQ);
    always_comb begin
      chosen = turn;
      if (burst == '0)
        for (int o = Share - 1; o >= 0; o--) if (valid[IW'(32'(turn) + o) & IW'(Share - 1)]) chosen = IW'(32'(turn) + o) & IW'(Share - 1);
    end
    assign m_req_valid[c] = valid[chosen] && !o_full;
    assign m_req_we[c]    = we[chosen];
    assign m_req_addr[c]  = addr[chosen];
    assign m_req_wdata[c] = wdata[chosen];
    assign m_req_wstrb[c] = wstrb[chosen];
    assign m_fire         = m_req_valid[c] && m_req_ready[c];
    always_ff @(posedge clk) if (m_fire) owner[o_tail[MW-1:0]] <= chosen;
    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) begin
        turn   <= '0;
        burst  <= '0;
        o_head <= '0;
        o_tail <= '0;
      end else begin
        if (m_fire) begin
          o_tail <= o_tail + 1'b1;
          burst  <= burst + 1'b1;
          turn   <= burst == 3'd7 ? (turn + 1'b1) & IW'(Share - 1) : chosen;
        end
        if (m_rsp_valid[c]) o_head <= o_head + 1'b1;
      end
    end
    assert property (@(posedge clk) disable iff (!rst_n) m_rsp_valid[c] |-> o_head != o_tail);
  end
endmodule
