// Issue queue. Picks the oldest ready instructions, up to one per port.
//
// With one port everything goes there. With two ports, port 1 takes the `late`
// instructions and port 0 all others. With three ports, port 0 also takes
// port0_only instructions and port 1 `late` ones, which come first on their
// port; all others go to any port that is left.
//
// Dependents of a load wake up as if it hits the cache. If it does not, `cancel`
// comes one cycle after the wake-up: instructions that were just picked because
// of it stay in the queue, and wait again.
module p_iq
  import p_pkg::*;
#(
    parameter int unsigned DEPTH = 24,
    parameter int unsigned PW    = 32,  // payload width
    parameter int unsigned PORTS = 3    // 1 to 3
) (
    input  logic                     clk,
    input  logic                     rst_n,
    input  flush_t                   flush,
    input  rob_id_t                  rob_head,

    input  logic                     port1_booked,  // only `late` instructions may use port 1
    input  logic                     div_busy,
    input  logic [PORTS-1:0]         hold,          // the port takes nothing; comes late

    output logic                     room,       // space for DW
    input  logic [DW-1:0]            enq_valid,
    input  iq_tag_t [DW-1:0]         enq_tag,
    input  logic [DW-1:0][PW-1:0]    enq_payload,

    input  logic [WAKES-1:0]         wake_valid,
    input  preg_t [WAKES-1:0]        wake_preg,
    input  logic                     cancel,
    input  preg_t                    cancel_preg,

    output logic [PORTS-1:0]         iss_valid,
    output iq_tag_t [PORTS-1:0]      iss_tag,
    output logic [PORTS-1:0][PW-1:0] iss_payload
);
  logic [DEPTH-1:0] valid, req, valid_n, new_;
  logic [PORTS-1:0][DEPTH-1:0] pick;
  logic [PORTS-1:0] stay;
  logic [DW-1:0][DEPTH-1:0] free, enq;
  logic [DEPTH-1:0][DEPTH-1:0] older;  // older[i][j]: i entered before j
  iq_tag_t tag[DEPTH];
  logic [PW-1:0] payload[DEPTH];

  function automatic logic woken(input preg_t p, input logic [WAKES-1:0] v,
                                 input preg_t [WAKES-1:0] w);
    woken = 1'b0;
    for (int k = 0; k < WAKES; k++) if (v[k] && w[k] == p) woken = 1'b1;
  endfunction

  // The sizes of two sets together. Bit k of a size says that there are more
  // than k members.
  function automatic logic [DW-1:0] add(input logic [DW-1:0] a, input logic [DW-1:0] b);
    add = a | b;
    for (int k = 1; k < DW; k++) for (int j = 0; j < k; j++) add[k] = add[k] || (a[j] && b[k-1-j]);
  endfunction

  function automatic logic [DW-1:0] size(input logic [DEPTH-1:0] set);
    logic [31:0][DW-1:0] n;
    n = '0;
    for (int i = 0; i < DEPTH; i++) n[i][0] = set[i];
    for (int l = 16; l > 0; l = l / 2) for (int i = 0; i < l; i++) n[i] = add(n[2*i], n[2*i+1]);
    return n[0];
  endfunction

  // One-hot member of a set that has exactly `rank` older members
  function automatic logic [DEPTH-1:0] ranked(input logic [DEPTH-1:0] set,
                                              input logic [DEPTH-1:0][DEPTH-1:0] old,
                                              input logic [1:0] rank);
    logic [DEPTH-1:0] before_;
    logic [DW-1:0] n;
    for (int i = 0; i < DEPTH; i++) begin
      for (int j = 0; j < DEPTH; j++) before_[j] = set[j] && old[j][i];
      n = size(before_);
      ranked[i] = set[i] && !n[rank] && (rank == 2'd0 || n[rank-2'd1]);
    end
  endfunction

  always_comb
    for (int i = 0; i < DEPTH; i++)
      req[i] = valid[i] && tag[i].rdy1 && tag[i].rdy2 && tag[i].rdy3 && !flush.valid
            && !(tag[i].div && div_busy);

  if (PORTS == 1) begin : g_one
    assign pick[0] = ranked(req, older, 2'd0);
    logic unused;
    assign unused = &{1'b0, port1_booked};
  end else if (PORTS == 2) begin : g_two
    logic [DEPTH-1:0] late;
    always_comb begin
      for (int i = 0; i < DEPTH; i++) late[i] = tag[i].late;
      pick[0] = ranked(req & ~late, older, 2'd0);
      pick[1] = ranked(req & late, older, 2'd0);
    end
    logic unused;
    assign unused = &{1'b0, port1_booked};
  end else begin : g_three
    logic [DEPTH-1:0] first, late, any;
    logic [2:0][DEPTH-1:0] by_rank;
    logic p0_free, p1_free;
    always_comb begin
      for (int i = 0; i < DEPTH; i++) begin
        first[i] = req[i] && tag[i].port0_only;
        late[i]  = req[i] && tag[i].late;
        any[i]   = req[i] && !tag[i].port0_only && !tag[i].late;
      end
      for (int r = 0; r < 3; r++) by_rank[r] = ranked(any, older, 2'(r));
      p0_free = first == '0;
      p1_free = late == '0 && !port1_booked;
      pick[2] = by_rank[0];
      pick[1] = late != '0 ? ranked(late, older, 2'd0) : port1_booked ? '0 : by_rank[1];
      pick[0] = !p0_free ? ranked(first, older, 2'd0) : p1_free ? by_rank[2] : by_rank[1];
    end
  end

  always_comb begin
    iss_tag     = '0;
    iss_payload = '0;
    for (int p = 0; p < PORTS; p++) begin
      for (int i = 0; i < DEPTH; i++) begin
        if (pick[p][i]) begin
          iss_tag[p]     |= tag[i];
          iss_payload[p] |= payload[i];
        end
      end
      stay[p] = hold[p] || (cancel && (iss_tag[p].ps1 == cancel_preg || iss_tag[p].ps2 == cancel_preg
                           || iss_tag[p].ps3 == cancel_preg));
      iss_valid[p] = pick[p] != '0 && !stay[p];
    end
  end

  // The lowest free entries, one for each slot
  logic [DEPTH-1:0][DW-1:0] upto;  // number of free entries up to each, as in size()
  always_comb begin
    upto = '0;
    free = '0;
    for (int i = 0; i < DEPTH; i++) upto[i][0] = !valid[i];
    for (int l = 1; l < DEPTH; l = l * 2)
      for (int i = 0; i < DEPTH; i++) if ((i & l) != 0) upto[i] = add(upto[i], upto[(i&~(l-1))-1]);
    for (int i = 0; i < DEPTH; i++)
      for (int k = 0; k < DW; k++)
        free[k][i] = !valid[i] && upto[i][k] && (k == DW - 1 || !upto[i][(k+1)%DW])
                  && (k != DW - 1 || i == 0 || !upto[(i+DEPTH-1)%DEPTH][DW-1]);
  end
  always_comb begin
    for (int k = 0; k < DW; k++) enq[k] = enq_valid[k] ? free[k] : '0;
    new_ = '0;
    for (int k = 0; k < DW; k++) new_ |= enq[k];
  end
  assign room = upto[DEPTH-1][DW-1];

  always_comb begin
    valid_n = valid;
    for (int p = 0; p < PORTS; p++) if (iss_valid[p]) valid_n &= ~pick[p];
    for (int i = 0; i < DEPTH; i++) if (killed(flush, tag[i].rob, rob_head)) valid_n[i] = 1'b0;
    valid_n |= new_;
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) valid <= '0;
    else valid <= valid_n;
  end

  // Entry i comes before entry j, and both are new
  logic [DEPTH-1:0][DEPTH-1:0] new_before;
  always_comb begin
    new_before = '0;
    for (int i = 0; i < DEPTH; i++)
      for (int j = 0; j < DEPTH; j++)
        for (int a = 0; a < DW; a++)
          for (int b = a + 1; b < DW; b++) if (enq[a][i] && enq[b][j]) new_before[i][j] = 1'b1;
  end

  always_ff @(posedge clk) begin
    for (int i = 0; i < DEPTH; i++) begin
      if (woken(tag[i].ps1, wake_valid, wake_preg)) tag[i].rdy1 <= 1'b1;
      if (woken(tag[i].ps2, wake_valid, wake_preg)) tag[i].rdy2 <= 1'b1;
      if (woken(tag[i].ps3, wake_valid, wake_preg)) tag[i].rdy3 <= 1'b1;
      if (cancel && tag[i].ps1 == cancel_preg) tag[i].rdy1 <= 1'b0;
      if (cancel && tag[i].ps2 == cancel_preg) tag[i].rdy2 <= 1'b0;
      if (cancel && tag[i].ps3 == cancel_preg) tag[i].rdy3 <= 1'b0;
      for (int k = 0; k < DW; k++) begin
        if (enq[k][i]) begin
          tag[i]     <= enq_tag[k];
          payload[i] <= enq_payload[k];
        end
      end
      // A new entry is younger than all others.
      for (int j = 0; j < DEPTH; j++) begin
        if (new_[i]) older[i][j] <= new_before[i][j];
        else if (new_[j]) older[i][j] <= 1'b1;
      end
    end
  end

  // Every instruction gets one entry of its own. Twice in the queue, it would
  // run twice, which rarely changes a result.
  for (genvar k = 0; k < DW; k++) begin : g_once
    assert property (@(posedge clk) disable iff (!rst_n)
                     enq_valid[k] |-> $onehot(enq[k]) && (enq[k] & valid) == '0);
    for (genvar j = 0; j < k; j++) begin : g_pair
      assert property (@(posedge clk) disable iff (!rst_n) (enq[k] & enq[j]) == '0);
    end
  end
  if (PORTS == 3) begin : g_check
    assert property (@(posedge clk) disable iff (!rst_n)
                     (pick[0] & pick[1]) == '0 && (pick[0] & pick[2]) == '0 && (pick[1] & pick[2]) == '0);
  end
endmodule
