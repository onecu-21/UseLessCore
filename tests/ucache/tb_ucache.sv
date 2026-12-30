// Random test of the outer cache: one level alone, or two stacked. The order of
// acceptance defines what every read must return. Small caches and few lines
// make conflicts, evictions and merged misses frequent.
//
// Each run resets the caches many times, in the middle of the traffic, and
// changes the memory meanwhile. Three cores and one agent without a cache send the
// requests; the test keeps the lines that each core has. No line may change while
// another core has it, and nobody gets a probe for a line that it does not have.
//
// Of the resets: The tag RAMs then hold lines that look right but
// are not, and requests come as early as the cache takes them.
module tb_ucache;
  parameter int unsigned LEVELS = 1;
  parameter int unsigned MEM_LAT = 20;
  parameter int unsigned MEM_STALL = 0;
  localparam int unsigned WORDS = 4096;  // 32 KiB of memory
  localparam int unsigned RESETS = 50;
  localparam int unsigned CORES = 3;
  localparam logic [63:0] BASE = 64'h8000_0000;

  logic clk = 0, rst_n = 0, seeded = 0;
  always #5 clk = !clk;

  logic req_valid, req_ready, req_we, rsp_valid;
  logic [63:0] req_addr, req_wdata, rsp_rdata;
  logic [7:0] req_wstrb;
  logic req_atomic, req_track;
  logic [4:0] req_funct5;
  logic [CORES-1:0] req_src, prb_valid, prb_ready;
  logic [39:6] prb_line;

  logic a_valid[LEVELS+1], a_ready[LEVELS+1], a_we[LEVELS+1], b_valid[LEVELS+1];
  logic [63:0] a_addr[LEVELS+1], a_wdata[LEVELS+1], b_rdata[LEVELS+1];
  logic [7:0] a_wstrb[LEVELS+1];
  assign a_valid[0] = req_valid;
  assign a_we[0]    = req_we;
  assign a_addr[0]  = req_addr;
  assign a_wdata[0] = req_wdata;
  assign a_wstrb[0] = req_wstrb;
  assign req_ready  = a_ready[0];
  assign rsp_valid  = b_valid[0];
  assign rsp_rdata  = b_rdata[0];

  for (genvar l = 0; l < LEVELS; l++) begin : g_level
    localparam int unsigned Cores = l == 0 ? CORES : 1;
    logic [Cores-1:0] p_valid, p_ready, src;
    logic [39:6] p_line;
    if (l == 0) begin : g_first
      assign prb_valid = p_valid;
      assign prb_line  = p_line;
      assign p_ready   = prb_ready;
      assign src       = req_src;
    end else begin : g_other
      assign p_ready = '0;
      assign src     = '0;
    end
    rv_ucache #(
        .SETS(l == 0 ? 8 : 16), .WAYS(l == 0 ? 2 : 4), .MSHRS(4), .QUEUE(16),
        .DATA_LAT(l == 0 ? 1 : 3), .GATHER(l == 0 ? 7 : 15), .CORES(Cores)
    ) u_cache (
        .clk, .rst_n, .req_valid(a_valid[l]), .req_ready(a_ready[l]), .req_we(a_we[l]),
        .req_addr(a_addr[l]), .req_wdata(a_wdata[l]), .req_wstrb(a_wstrb[l]),
        .req_atomic(l == 0 && req_atomic), .req_funct5, .req_src(src), .req_track(l == 0 && req_track),
        .prb_valid(p_valid), .prb_ready(p_ready), .prb_line(p_line),
        .rsp_valid(b_valid[l]), .rsp_rdata(b_rdata[l]),
        .m_req_valid(a_valid[l+1]), .m_req_ready(a_ready[l+1]), .m_req_we(a_we[l+1]),
        .m_req_addr(a_addr[l+1]), .m_req_wdata(a_wdata[l+1]), .m_req_wstrb(a_wstrb[l+1]),
        .m_rsp_valid(b_valid[l+1]), .m_rsp_rdata(b_rdata[l+1])
    );
    // RAMs start with anything in them. Tags of lines that exist do the most harm.
    // The values follow from the seed.
    localparam int unsigned Sets = l == 0 ? 8 : 16;
    localparam int unsigned TagW = 40 - 6 - $clog2(Sets);
    initial begin
      wait (seeded);
      for (int i = 0; i < Sets; i++)
        for (int w = 0; w < (l == 0 ? 2 : 4); w++)
          u_cache.u_tag.mem[i][w*(TagW+2+Cores)+:TagW+2+Cores] = {2'($urandom), Cores'($urandom), TagW'(BASE[39:6] >> $clog2(Sets)) + TagW'(rnd(WORDS / 8 / Sets))};
    end
  end
  logic err;
  rv_mem #(
      .SIZE_WORDS(WORDS), .LATENCY(MEM_LAT), .STALL(MEM_STALL)
  ) u_mem (
      .clk, .rst_n, .req_valid(a_valid[LEVELS]), .req_ready(a_ready[LEVELS]), .req_we(a_we[LEVELS]),
      .req_addr(a_addr[LEVELS]), .req_wdata(a_wdata[LEVELS]), .req_wstrb(a_wstrb[LEVELS]),
      .rsp_valid(b_valid[LEVELS]), .rsp_rdata(b_rdata[LEVELS]), .rsp_err(err)
  );

  logic [63:0] model[WORDS];
  logic [64:0] expect_q[$];  // {check, data}
  logic [64:0] e;
  int unsigned seed, total, sent = 0, answered = 0, reads = 0, errors = 0, idle = 0;
  int unsigned p_idle, p_write, p_seq, p_atomic, p_slow, lines, word, left, r, scs = 0, scs_good = 0, probes = 0;
  logic [CORES-1:0] has[WORDS/8];  // copies of the lines, by core
  logic check;                     // the request before was a write to this line
  int unsigned check_line;
  logic [CORES-1:0] check_src;
  logic [63:0] old, new_;
  logic good;

  function automatic logic [63:0] amo(input logic [4:0] f, input logic [63:0] m, input logic [63:0] v, input logic w);
    logic [63:0] a, b;
    a = w ? {{32{m[31]}}, m[31:0]} : m;
    b = w ? {{32{v[31]}}, v[31:0]} : v;
    case (f)
      5'd0: return a + b;
      5'd1: return b;
      5'd4: return a ^ b;
      5'd8: return a | b;
      5'd12: return a & b;
      5'd16: return $signed(a) < $signed(b) ? a : b;
      5'd20: return $signed(a) < $signed(b) ? b : a;
      5'd24: return a < b ? a : b;
      default: return a < b ? b : a;
    endcase
  endfunction

  function automatic int unsigned rnd(input int unsigned n);
    return $urandom_range(n - 1);
  endfunction

  // The kind of traffic changes from time to time.
  task automatic phase();
    p_idle  = rnd(3) == 0 ? rnd(90) : 0;
    p_write = rnd(4) * 33;
    p_atomic = rnd(3) == 0 ? rnd(100) : 0;
    p_slow   = rnd(3) * 40;
    p_seq   = rnd(5) * 24;
    lines   = 4 << rnd(8);
    left    = 50 + rnd(800);
  endtask

  task automatic choose();
    if (left == 0) phase();
    left--;
    if (rnd(100) < p_seq) word = (word + 1) % WORDS;
    else word = (rnd(lines) * 8 * (rnd(2) == 0 ? 1 : 8) + rnd(8)) % WORDS;
    req_valid <= rnd(100) >= p_idle;
    req_we    <= rnd(100) < p_write;
    req_atomic <= 0;
    req_funct5 <= 5'($urandom);
    req_src   <= CORES'(1) << rnd(CORES + 1);
    req_track <= rnd(4) != 0;
    req_addr  <= BASE + 64'(word) * 8;
    req_wdata <= {$urandom, $urandom};
    r = rnd(4);
    req_wstrb <= r == 0 ? 8'($urandom) : r == 1 ? 8'h0f : 8'hff;
    if (rnd(100) < p_atomic) begin
      req_we     <= 1;
      req_atomic <= 1;
      req_wstrb  <= r == 0 ? 8'hf0 : r == 1 ? 8'h0f : 8'hff;
      r = rnd(12);
      req_funct5 <= r < 3 ? 5'd3 : r == 3 ? 5'd1 : 5'((r - 4) * 4);
      if (rnd(4) == 0) req_wdata <= {{33{$urandom_range(1) == 1}}, 31'($urandom)};
    end
  endtask

  initial begin
    if (!$value$plusargs("seed=%d", seed)) seed = 1;
    if (!$value$plusargs("n=%d", total)) total = 1000000;
    r = $urandom(seed);
    seeded = 1;
    word = 0;
    for (int unsigned k = 0; k < RESETS; k++) begin
      rst_n = 0;
      req_valid = 0;
      expect_q.delete();
      check = 0;
      for (int i = 0; i < WORDS / 8; i++) has[i] = '0;
      for (int i = 0; i < WORDS; i++) begin
        model[i]     = {$urandom, $urandom};
        u_mem.mem[i] = model[i];
      end
      phase();
      p_idle = 0;
      repeat (4) @(negedge clk);
      rst_n = 1;
      if (k < RESETS - 1) while (sent < (total / RESETS) * (k + 1)) @(negedge clk);
    end
  end

  always @(posedge clk) if (rst_n) begin
    if (rsp_valid) begin
      if (expect_q.size() == 0) begin
        $display("ERROR: response without a request");
        errors++;
      end else begin
        e = expect_q.pop_front();
        answered++;
        if (e[64] && e[63:0] != rsp_rdata) begin
          errors++;
          if (errors < 10) $display("ERROR: answer %0d is %h, not %h", answered, rsp_rdata, e[63:0]);
        end
      end
    end
    idle = rsp_valid ? 0 : idle + 1;
    if (idle > 20000) begin
      $display("ERROR: no answer any more");
      $fatal;
    end
    // Probes come between a request and the next one.
    for (int c = 0; c < CORES; c++)
      if (prb_valid[c] && prb_ready[c]) begin
        probes++;
        if (!has[prb_line[14:6]][c]) begin
          $display("ERROR: core %0d has no line %h", c, prb_line);
          errors++;
        end
        has[prb_line[14:6]][c] = 0;
      end
    prb_ready <= '0;
    for (int c = 0; c < CORES; c++) if (rnd(100) >= p_slow) prb_ready[c] <= 1;
    if (check && (rsp_valid && expect_q.size() == 0 || req_valid && req_ready)) begin
      check = 0;
      if ((has[check_line] & ~check_src) != '0) begin
        $display("ERROR: a line changed that cores %b still have", has[check_line]);
        errors++;
      end
    end
    if (err) begin
      $display("ERROR: bad address");
      errors++;
    end
    if (req_valid && req_ready) begin
      old  = model[req_addr[14:3]];
      good = (has[req_addr[14:6]] & req_src) != '0;
      if (req_atomic && req_funct5 == 5'd3) begin
        expect_q.push_back({1'b1, 63'b0, !good});
        scs++;
        scs_good += 32'(good);
      end else expect_q.push_back({!req_we || req_atomic, old});
      if (req_we && !(req_atomic && req_funct5 == 5'd3 && !good)) begin
        check      = 1;
        check_line = 32'(req_addr[14:6]);
        check_src  = req_atomic ? '0 : req_src;
      end
      if (!req_atomic && req_track) has[req_addr[14:6]] |= req_src;
      if (req_atomic && req_funct5 != 5'd3) begin
        new_ = req_wstrb == 8'hf0 ? {32'(amo(req_funct5, old >> 32, req_wdata >> 32, 1)), old[31:0]}
             : req_wstrb == 8'h0f ? {old[63:32], 32'(amo(req_funct5, old, req_wdata, 1))} : amo(req_funct5, old, req_wdata, 0);
        model[req_addr[14:3]] = new_;
      end else if (req_we) begin
        if (!req_atomic || good)
        for (int b = 0; b < 8; b++)
          if (req_wstrb[b]) model[req_addr[14:3]][8*b+:8] = req_wdata[8*b+:8];
      end else reads++;
      sent++;
    end
    if (!req_valid || req_ready) begin
      if (sent < total) choose();
      else req_valid <= 0;
    end
    if (sent >= total && expect_q.size() == 0 && !req_valid) begin
      $display("%s: seed %0d, %0d requests, %0d reads, %0d of %0d SCs good, %0d probes, %0d errors", errors == 0 ? "PASS" : "FAIL", seed, sent, reads, scs_good, scs, probes, errors);
      $finish;
    end
  end
endmodule
