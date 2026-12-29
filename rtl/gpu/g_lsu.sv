// Load/store unit of the GPU. It takes one memory instruction of a warp at a
// time, in order, and turns it into as few cache accesses as it can: all lanes
// that read the same 64-byte line share one access, and so do all lanes that
// write to the same 8 bytes. If lanes write to the same byte, the last lane wins.
//
// Every lane that loads gets its data in the cycle of the cache's response. The
// results wait in a small buffer for the write port of the registers, and a load
// only starts when there will be room. Instructions wait in a queue with one
// place for every warp, so it can never be full.
module g_lsu #(
    parameter int unsigned WARPS = 8,
    parameter int unsigned LANES = 8,
    localparam int unsigned WarpW = $clog2(WARPS)
) (
    input  logic                    clk,
    input  logic                    rst_n,

    input  logic                    in_valid,
    input  logic [WarpW-1:0]        in_warp,
    input  logic [LANES-1:0]        in_mask,   // not zero
    input  logic                    in_store,
    input  logic [2:0]              in_f3,
    input  logic [5:0]              in_rd,
    input  logic [LANES-1:0][31:0]  in_addr,   // aligned to the size
    input  logic [LANES-1:0][31:0]  in_data,

    output logic [LANES-1:0]        trace_mem,  // for tests: these lanes have their access now
    output logic                    store_done,
    output logic [WarpW-1:0]        store_warp,

    output logic                    out_valid,
    input  logic                    out_ready,
    output logic [WarpW-1:0]        out_warp,
    output logic [LANES-1:0]        out_mask,
    output logic [5:0]              out_rd,
    output logic                    out_last,  // the instruction is complete
    output logic [LANES-1:0][31:0]  out_data,

    output logic                    req_valid,
    input  logic                    req_ready,
    output logic                    req_we,
    output logic [31:0]             req_addr,
    output logic [63:0]             req_wdata,
    output logic [7:0]              req_wstrb,
    input  logic                    rsp_valid,
    input  logic [15:0][31:0]       rsp_line
);
  typedef struct packed {
    logic [WarpW-1:0] warp;
    logic [LANES-1:0] mask;
    logic             store;
    logic [2:0]       f3;
    logic [5:0]       rd;
  } meta_t;

  // -------------------------------------------------------------------- queue
  meta_t queue[WARPS];
  logic [WarpW:0] head, tail;
  logic pop;
  logic [LANES-1:0][31:0] a_addr, a_data;
  rv_ram #(
      .DEPTH(WARPS), .WIDTH(LANES * 64)
  ) u_operands (
      .clk, .re(pop), .raddr(head[WarpW-1:0]), .rdata({a_addr, a_data}),
      .we(in_valid), .waddr(tail[WarpW-1:0]), .wdata({in_addr, in_data})
  );
  always_ff @(posedge clk)
    if (in_valid) queue[tail[WarpW-1:0]] <= {in_warp, in_mask, in_store, in_f3, in_rd};

  // ----------------------------------------------------------------- requests
  // `a.mask`: the lanes that are still waiting for their access
  logic a_valid, fire, last;
  meta_t a;
  logic [LANES-1:0] group;
  logic [31:3] lead;
  always_comb begin
    lead = '0;
    for (int l = LANES - 1; l >= 0; l--) if (a.mask[l]) lead = a_addr[l][31:3];
    for (int l = 0; l < LANES; l++)
      group[l] = a.mask[l] && a_addr[l][31:6] == lead[31:6] && (!a.store || a_addr[l][5:3] == lead[5:3]);
  end
  assign last = group == a.mask;
  assign pop  = head != tail && (!a_valid || (fire && last));

  always_comb begin
    req_wdata = '0;
    req_wstrb = '0;
    for (int l = 0; l < LANES; l++) begin
      for (int i = 0; i < 4; i++) begin
        if (group[l] && (i == 0 || (i == 1 && a.f3[1:0] != 2'd0) || a.f3[1:0] == 2'd2)) begin
          req_wdata[8*(32'(a_addr[l][2:0])+i)+:8] = a_data[l][8*i+:8];
          req_wstrb[3'(32'(a_addr[l][2:0])+i)]    = 1'b1;
        end
      end
    end
  end

  // Results that are in the buffer or on their way there
  logic b_valid, r_push, r_pop;
  logic [1:0] r_count;
  assign req_valid  = a_valid && (a.store || 3'(b_valid) + 3'(r_count) - 3'(r_pop) < 3'd2);
  assign fire       = req_valid && req_ready;
  assign req_we     = a.store;
  assign req_addr   = {lead[31:6], a.store ? lead[5:3] : 3'b0, 3'b0};
  assign store_done = fire && last && a.store;
  assign store_warp = a.warp;
  assign trace_mem  = fire ? group : '0;

  // ----------------------------------------------------------------- response
  typedef struct packed {
    logic [WarpW-1:0]       warp;
    logic [LANES-1:0]       mask;
    logic [5:0]             rd;
    logic                   last;
    logic [LANES-1:0][31:0] data;
  } result_t;
  logic [LANES-1:0][5:0] b_offset;
  meta_t b;
  logic b_last;
  logic [LANES-1:0][31:0] b_data;
  result_t res[2];
  logic r_head, r_tail;

  assign r_push = rsp_valid;
  assign r_pop  = out_valid && out_ready;
  for (genvar l = 0; l < LANES; l++) begin : g_align
    logic [31:0] word;
    logic [15:0] raw;
    assign word = rsp_line[b_offset[l][5:2]];
    assign raw  = 16'(word >> {b_offset[l][1:0], 3'b0});
    always_comb begin
      case (b.f3)
        3'd0:    b_data[l] = {{24{raw[7]}}, raw[7:0]};
        3'd1:    b_data[l] = {{16{raw[15]}}, raw[15:0]};
        3'd4:    b_data[l] = {24'b0, raw[7:0]};
        3'd5:    b_data[l] = {16'b0, raw[15:0]};
        default: b_data[l] = word;
      endcase
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      head    <= '0;
      tail    <= '0;
      a_valid <= 1'b0;
      b_valid <= 1'b0;
      r_head  <= 1'b0;
      r_tail  <= 1'b0;
      r_count <= '0;
    end else begin
      if (in_valid) tail <= tail + 1'b1;
      if (pop) head <= head + 1'b1;
      if (pop) a_valid <= 1'b1;
      else if (fire && last) a_valid <= 1'b0;
      if (fire && !a.store) b_valid <= 1'b1;
      else if (rsp_valid) b_valid <= 1'b0;
      if (r_push) r_tail <= !r_tail;
      if (r_pop) r_head <= !r_head;
      r_count <= r_count + 2'(r_push) - 2'(r_pop);
    end
  end
  always_ff @(posedge clk) begin
    if (pop) a <= queue[head[WarpW-1:0]];
    else if (fire) a.mask <= a.mask & ~group;
    if (fire && !a.store) begin
      b      <= a;
      b.mask <= group;
      b_last <= last;
      for (int l = 0; l < LANES; l++) b_offset[l] <= a_addr[l][5:0];
    end
    if (r_push) res[r_tail] <= {b.warp, b.mask, b.rd, b_last, b_data};
  end

  assign out_valid = r_count != '0;
  assign out_warp  = res[r_head].warp;
  assign out_mask  = res[r_head].mask;
  assign out_rd    = res[r_head].rd;
  assign out_last  = res[r_head].last;
  assign out_data  = res[r_head].data;

  logic unused;
  assign unused = b.store;

  assert property (@(posedge clk) disable iff (!rst_n) r_count <= 2'd2 && !(r_push && !r_pop && r_count == 2'd2));
  assert property (@(posedge clk) disable iff (!rst_n) rsp_valid |-> b_valid);
endmodule
