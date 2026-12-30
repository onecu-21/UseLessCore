// Random test of the shared memory. All agents send requests at the same time.
// The order in which a bank takes the requests defines the result of every one
// (that the bank keeps to it is what tests/ucache checks); the test compares
// the answers, their order, and the copies in the first-level caches: no line
// may change while another core has it.
//
// With +speed the test measures how much the banks deliver instead. With +fair
// all agents want the same bank all the time, and none may wait for long.
module tb_l2;
  import s_pkg::*;
  parameter int unsigned CORES = 3;
  parameter int unsigned OTHERS = 2;
  parameter int unsigned BANKS = 4;
  parameter int unsigned CHANNELS = 1;
  parameter int unsigned MEM_LAT = 20;
  parameter int unsigned MEM_STALL = 0;
  parameter int unsigned SMALL = 1;
  localparam int unsigned N = CORES + OTHERS;
  localparam int unsigned WORDS = 16384;  // 128 KiB of memory
  localparam int unsigned RESETS = 20;
  localparam logic [39:0] BASE = 40'h80_0000_00;

  logic clk = 0, rst_n = 0;
  always #5 clk = !clk;

  logic [N-1:0] req_valid, req_ready, rsp_valid;
  req_t [N-1:0] req;
  logic [N-1:0][63:0] rsp_rdata;
  logic [CORES-1:0] prb_valid, prb_ready;
  logic [CORES-1:0][39:6] prb_line;
  logic [CHANNELS-1:0] m_req_valid, m_req_ready, m_req_we, m_rsp_valid, err;
  logic [CHANNELS-1:0][63:0] m_req_addr, m_req_wdata, m_rsp_rdata;
  logic [CHANNELS-1:0][7:0] m_req_wstrb;
  s_l2 #(
      .CORES(CORES), .OTHERS(OTHERS), .BANKS(BANKS), .CHANNELS(CHANNELS), .L2_SETS(SMALL != 0 ? 4 : 128), .L2_WAYS(SMALL != 0 ? 2 : 8),
      .L3_SETS(SMALL != 0 ? 8 : 256), .L3_WAYS(SMALL != 0 ? 4 : 16), .SLOTS(SMALL != 0 ? 8 : 32)
  ) u (.*);
  logic [CHANNELS-1:0] aw_valid, aw_ready, w_valid, w_ready, w_last, b_valid, b_ready, ar_valid, ar_ready, r_valid, r_ready, r_last;
  logic [CHANNELS-1:0][39:0] aw_addr, ar_addr;
  logic [CHANNELS-1:0][7:0] aw_len, ar_len, w_strb;
  logic [CHANNELS-1:0][2:0] aw_size, ar_size;
  logic [CHANNELS-1:0][1:0] aw_burst, ar_burst, b_resp, r_resp;
  logic [CHANNELS-1:0][63:0] w_data, r_data;
  for (genvar c = 0; c < CHANNELS; c++) begin : g_axi
    s_axi u_axi (
        .clk, .rst_n, .req_valid(m_req_valid[c]), .req_ready(m_req_ready[c]), .req_we(m_req_we[c]), .req_addr(m_req_addr[c]),
        .req_wdata(m_req_wdata[c]), .req_wstrb(m_req_wstrb[c]), .rsp_valid(m_rsp_valid[c]), .rsp_rdata(m_rsp_rdata[c]),
        .error(err[c]),
        .aw_valid(aw_valid[c]), .aw_ready(aw_ready[c]), .aw_addr(aw_addr[c]), .aw_len(aw_len[c]), .aw_size(aw_size[c]),
        .aw_burst(aw_burst[c]), .w_valid(w_valid[c]), .w_ready(w_ready[c]), .w_data(w_data[c]), .w_strb(w_strb[c]),
        .w_last(w_last[c]), .b_valid(b_valid[c]), .b_ready(b_ready[c]), .b_resp(b_resp[c]), .ar_valid(ar_valid[c]),
        .ar_ready(ar_ready[c]), .ar_addr(ar_addr[c]), .ar_len(ar_len[c]), .ar_size(ar_size[c]), .ar_burst(ar_burst[c]),
        .r_valid(r_valid[c]), .r_ready(r_ready[c]), .r_data(r_data[c]), .r_resp(r_resp[c]), .r_last(r_last[c])
    );
  end
  axi_mem #(
      .SIZE_WORDS(WORDS), .LATENCY(MEM_LAT), .STALL(MEM_STALL), .CHANNELS(CHANNELS)
  ) u_mem (.*);

  typedef struct packed {
    logic        done;
    logic        check;
    logic [63:0] data;
  } want_t;
  logic [63:0] model[WORDS];
  logic [CORES-1:0] has[WORDS/8];
  // Requests on their way to a bank: rings, as Verilator 5.032 returns nothing
  // from a queue inside an array.
  req_t sent_q[N][BANKS][64];
  int unsigned sent_id[N][BANKS][64], put[N][BANKS], taken_[N][BANKS], id;
  want_t want[N][256], w;
  int unsigned asked[N], answered[N], word[N], wait_[N];
  logic [BANKS-1:0] check;
  int unsigned check_line[BANKS];
  logic [CORES-1:0] check_src[BANKS];
  int unsigned seed, total, sent = 0, got = 0, errors = 0, probes = 0, scs = 0, scs_good = 0, longest = 0;
  int unsigned place[N];
  int unsigned p_idle, p_write, p_atomic, p_seq, p_slow, lines, left, r, k;
  logic speed, fair, resetting = 0;
  logic [63:0] old;
  logic good;
  req_t q;
  int unsigned a, i, cycles = 0, taken = 0;

  function automatic int unsigned rnd(input int unsigned n);
    return $urandom_range(n - 1);
  endfunction

  function automatic logic [63:0] amo(input logic [4:0] f, input logic [63:0] m, input logic [63:0] v, input logic w32);
    logic [63:0] x, y;
    x = w32 ? {{32{m[31]}}, m[31:0]} : m;
    y = w32 ? {{32{v[31]}}, v[31:0]} : v;
    case (f)
      5'd0: return x + y;
      5'd1: return y;
      5'd4: return x ^ y;
      5'd8: return x | y;
      5'd12: return x & y;
      5'd16: return $signed(x) < $signed(y) ? x : y;
      5'd20: return $signed(x) < $signed(y) ? y : x;
      5'd24: return x < y ? x : y;
      default: return x < y ? y : x;
    endcase
  endfunction

  function automatic void fail(input string s);
    errors++;
    if (errors < 10) $display("ERROR at %0t: %s", $time, s);
  endfunction

  task automatic phase();
    p_idle   = rnd(3) == 0 ? rnd(95) : 0;
    p_write  = rnd(4) * 33;
    p_atomic = rnd(3) == 0 ? rnd(100) : 0;
    p_seq    = rnd(5) * 24;
    p_slow   = rnd(3) * 40;
    lines    = 2 << rnd(10);
    left     = 50 + rnd(500);
  endtask

  task automatic choose(input int unsigned n);
    if (rnd(100) < p_seq) word[n] = (word[n] + 1) % WORDS;
    else word[n] = (rnd(lines) * 8 * (rnd(2) == 0 ? 1 : BANKS) + rnd(8)) % WORDS;
    q = '0;
    q.we    = rnd(100) < p_write;
    q.addr  = BASE[39:3] + 37'(word[n]);
    q.track = n < CORES && rnd(4) != 0;
    q.wdata = {$urandom, $urandom};
    q.funct5 = 5'($urandom);
    r = rnd(4);
    q.wstrb = r == 0 ? 8'($urandom) : r == 1 ? 8'h0f : 8'hff;
    if (rnd(100) < p_atomic) begin
      q.we     = 1;
      q.atomic = 1;
      q.wstrb  = r == 0 ? 8'hf0 : r == 1 ? 8'h0f : 8'hff;
      r = rnd(12);
      q.funct5 = r < 3 ? 5'd3 : r == 3 ? 5'd1 : 5'((r - 4) * 4);
    end
    if (speed) begin  // every agent reads its own 4 KiB again and again, each from another bank
      place[n] = cycles == 0 ? n * 8 : place[n] + 1;
      q = '0;
      q.addr = BASE[39:3] + 37'(place[n] % 512) + 37'(n * 512);
    end
    if (fair) begin
      q = '0;
      q.addr = BASE[39:3] + 37'(n % 8);
    end
    // With +fair the others stop now and then, so that they pass on their turn.
    req_valid[n] <= speed || (fair ? n < CORES || rnd(100) < 60 : rnd(100) >= p_idle);
    req[n]       <= q;
  endtask

  initial begin
    if (!$value$plusargs("seed=%d", seed)) seed = 1;
    if (!$value$plusargs("n=%d", total)) total = 1000000;
    speed = $test$plusargs("speed") != 0;
    fair  = $test$plusargs("fair") != 0;
    r = $urandom(seed);
    for (int unsigned t = 0; t < (speed || fair ? 1 : RESETS); t++) begin
      rst_n = 0;
      req_valid = '0;
      check = '0;
      for (int x = 0; x < N; x++) begin
        for (int b = 0; b < BANKS; b++) begin
          put[x][b] = 0;
          taken_[x][b] = 0;
        end
        asked[x] = 0;
        answered[x] = 0;
        word[x] = 0;
        wait_[x] = 0;
      end
      for (int x = 0; x < WORDS / 8; x++) has[x] = '0;
      for (int x = 0; x < WORDS; x++) begin
        model[x]     = {$urandom, $urandom};
        u_mem.mem[x] = model[x];
      end
      phase();
      repeat (4) @(negedge clk);
      rst_n = 1;
      if (t < RESETS - 1 && !speed && !fair) while (sent < (total / RESETS) * (t + 1)) @(negedge clk);
    end
  end

  always @(posedge clk) if (rst_n) begin
    if (err != '0) fail("bad address");
    // Answers, in the order of the requests
    for (int n = 0; n < N; n++) begin
      if (rsp_valid[n]) begin
        got++;
        wait_[n] = 0;
        if (answered[n] == asked[n]) fail("answer without a request");
        else begin
          w = want[n][answered[n]%256];
          if (!w.done) fail("answer before the bank had the request");
          else if (w.check && w.data != rsp_rdata[n]) fail($sformatf("agent %0d got %h, not %h", n, rsp_rdata[n], w.data));
          want[n][answered[n]%256].done = 0;
          answered[n]++;
        end
      end else if (answered[n] != asked[n]) wait_[n]++;
      if (wait_[n] > longest) longest = wait_[n];
      if (wait_[n] > 20000) begin
        $display("ERROR: agent %0d gets no answer", n);
        $fatal;
      end
    end
    // Probes
    for (int c = 0; c < CORES; c++) begin
      if (prb_valid[c] && prb_ready[c]) begin
        probes++;
        if (!has[prb_line[c][16:6]][c]) fail($sformatf("core %0d has no line %h", c, prb_line[c]));
        has[prb_line[c][16:6]][c] = 0;
      end
      prb_ready[c] <= rnd(100) >= p_slow;
    end
    // What the banks take
    for (int b = 0; b < BANKS; b++)
      if (u.b_fire[b]) begin
        if (check[b] && (has[check_line[b]] & ~check_src[b]) != '0)
          fail($sformatf("a line changed that cores %b still have", has[check_line[b]]));
        check[b] = 0;
        a = 32'(u.b_agent[b]);
        if (put[a][b] == taken_[a][b]) fail("bank takes a request that nobody sent");
        else begin
          q  = sent_q[a][b][taken_[a][b]%64];
          id = sent_id[a][b][taken_[a][b]%64];
          taken_[a][b]++;
          i  = 32'(q.addr - BASE[39:3]);
          old  = model[i];
          good = a < CORES && has[i/8][a];
          w = '{done: 1'b1, check: !q.we || q.atomic, data: old};
          if (q.atomic && q.funct5 == 5'd3) begin
            w.data = {63'b0, !good};
            scs++;
            scs_good += 32'(good);
          end
          if (q.we && !(q.atomic && q.funct5 == 5'd3 && !good)) begin
            check[b]      = 1;
            check_line[b] = i / 8;
            check_src[b]  = q.atomic || a >= CORES ? '0 : CORES'(1) << a;
            if (q.atomic && q.funct5 != 5'd3)
              q.wdata = q.wstrb == 8'hf0 ? amo(q.funct5, old >> 32, q.wdata >> 32, 1) << 32 : amo(q.funct5, old, q.wdata, q.wstrb == 8'h0f);
            for (int y = 0; y < 8; y++) if (q.wstrb[y]) model[i][8*y+:8] = q.wdata[8*y+:8];
          end
          if (!q.atomic && q.track) has[i/8][a] = 1;
          want[a][id%256] = w;
        end
      end
    // New requests
    if (left == 0) phase();
    left--;
    for (int n = 0; n < N; n++) begin
      if (req_valid[n] && req_ready[n]) begin
        k = 32'(req[n].addr[6+:$clog2(BANKS)]);
        sent_q[n][k][put[n][k]%64] = req[n];
        sent_id[n][k][put[n][k]%64] = asked[n];
        put[n][k]++;
        asked[n]++;
        sent++;
      end
      if (!req_valid[n] || req_ready[n]) begin
        if (sent < total) choose(n);
        else req_valid[n] <= 0;
      end
    end
    cycles++;
    if (speed) begin
      if (cycles == 20000) taken = got;
      if (cycles == 30000) begin
        $display("SPEED: %0d agents get %0.1f bytes per cycle", N, real'(got - taken) * 8.0 / 10000.0);
        $finish;
      end
    end
    if (fair) begin
      if (cycles == 2000) longest = 0;  // the caches have the line by now
      if (cycles == 10000) begin
        if (longest > 20 * N) errors++;
        $display("%s: fair, longest wait %0d, %0d errors", errors == 0 ? "PASS" : "FAIL", longest, errors);
        $finish;
      end
    end
    if (sent >= total && req_valid == '0 && asked == answered) begin
      $display("%s: seed %0d, %0d requests, %0d of %0d SCs good, %0d probes, longest wait %0d, %0d errors",
               errors == 0 ? "PASS" : "FAIL", seed, sent, scs_good, scs, probes, longest, errors);
      $finish;
    end
  end
endmodule
