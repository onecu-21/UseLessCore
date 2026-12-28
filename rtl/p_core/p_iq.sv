// Issue queue. Picks the oldest ready instructions, up to two per cycle.
//
// Port 0 can execute everything except `late` instructions, port 1 everything
// except port0_only instructions. With DUAL = 0 only port 0 exists.
module p_iq
  import p_pkg::*;
#(
    parameter int unsigned DEPTH = 24,
    parameter int unsigned PW    = 32,  // payload width
    parameter bit          DUAL  = 1'b1
) (
    input  logic               clk,
    input  logic               rst_n,
    input  flush_t             flush,
    input  rob_id_t            rob_head,

    input  logic               port1_booked,  // only `late` instructions may use port 1
    input  logic               div_busy,
    input  logic               hold,          // nothing may issue

    output logic               room,       // space for two
    input  logic [1:0]         enq_valid,
    input  iq_tag_t [1:0]      enq_tag,
    input  logic [1:0][PW-1:0] enq_payload,

    input  logic [3:0]         wake_valid,
    input  preg_t [3:0]        wake_preg,

    output logic [1:0]         iss_valid,
    output iq_tag_t [1:0]      iss_tag,
    output logic [1:0][PW-1:0] iss_payload
);
  logic [DEPTH-1:0] valid, req, pick0, pick1, req0, req1, enq0, enq1, valid_n;
  logic [DEPTH-1:0][DEPTH-1:0] older;  // older[i][j]: i entered before j
  iq_tag_t tag[DEPTH];
  logic [PW-1:0] payload[DEPTH];

  function automatic logic woken(input preg_t p, input logic [3:0] v, input preg_t [3:0] w);
    return (v[0] && w[0] == p) || (v[1] && w[1] == p) || (v[2] && w[2] == p)
        || (v[3] && w[3] == p);
  endfunction

  // One-hot oldest member of a set
  function automatic logic [DEPTH-1:0] oldest(input logic [DEPTH-1:0] set,
                                              input logic [DEPTH-1:0][DEPTH-1:0] old);
    for (int i = 0; i < DEPTH; i++) begin
      oldest[i] = set[i];
      for (int j = 0; j < DEPTH; j++) if (set[j] && old[j][i]) oldest[i] = 1'b0;
    end
  endfunction

  always_comb begin
    for (int i = 0; i < DEPTH; i++) req[i] = valid[i] && tag[i].rdy1 && tag[i].rdy2 && tag[i].rdy3;
    if (flush.valid || hold) req = '0;
    req1 = req;
    for (int i = 0; i < DEPTH; i++) begin
      if (tag[i].port0_only || !DUAL) req1[i] = 1'b0;
      if (tag[i].late ? tag[i].div && div_busy : port1_booked) req1[i] = 1'b0;
    end
    // With a single candidate port 0 stays idle, which is harmless.
    pick1 = oldest(req1, older);
    req0  = req & ~pick1;
    for (int i = 0; i < DEPTH; i++) if (tag[i].late || (!DUAL && tag[i].div && div_busy)) req0[i] = 1'b0;
    pick0 = oldest(req0, older);
  end

  always_comb begin
    iss_valid   = {pick1 != '0, pick0 != '0};
    iss_tag     = '0;
    iss_payload = '0;
    for (int i = 0; i < DEPTH; i++) begin
      if (pick0[i]) begin
        iss_tag[0]     |= tag[i];
        iss_payload[0] |= payload[i];
      end
      if (pick1[i]) begin
        iss_tag[1]     |= tag[i];
        iss_payload[1] |= payload[i];
      end
    end
  end

  // The two lowest free entries
  always_comb begin
    int unsigned used;
    enq0 = '0;
    enq1 = '0;
    used = 0;
    for (int i = DEPTH - 1; i >= 0; i--) begin
      if (!valid[i]) begin
        enq1 = enq0;
        enq0 = DEPTH'(1) << i;
      end else used++;
    end
    room = used <= DEPTH - 2;
    if (!enq_valid[0]) enq0 = '0;
    if (!enq_valid[1]) enq1 = '0;
  end

  always_comb begin
    valid_n = valid & ~pick0 & ~pick1;
    for (int i = 0; i < DEPTH; i++) if (killed(flush, tag[i].rob, rob_head)) valid_n[i] = 1'b0;
    valid_n |= enq0 | enq1;
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) valid <= '0;
    else valid <= valid_n;
  end

  always_ff @(posedge clk) begin
    for (int i = 0; i < DEPTH; i++) begin
      if (woken(tag[i].ps1, wake_valid, wake_preg)) tag[i].rdy1 <= 1'b1;
      if (woken(tag[i].ps2, wake_valid, wake_preg)) tag[i].rdy2 <= 1'b1;
      if (woken(tag[i].ps3, wake_valid, wake_preg)) tag[i].rdy3 <= 1'b1;
      if (enq0[i]) begin
        tag[i]     <= enq_tag[0];
        payload[i] <= enq_payload[0];
      end
      if (enq1[i]) begin
        tag[i]     <= enq_tag[1];
        payload[i] <= enq_payload[1];
      end
    end
    // A new entry is younger than all others.
    for (int i = 0; i < DEPTH; i++) begin
      for (int j = 0; j < DEPTH; j++) begin
        if (enq1[i]) older[i][j] <= 1'b0;
        else if (enq1[j]) older[i][j] <= 1'b1;
        else if (enq0[i]) older[i][j] <= 1'b0;
        else if (enq0[j]) older[i][j] <= 1'b1;
      end
    end
  end
endmodule
