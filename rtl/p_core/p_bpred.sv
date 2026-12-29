// Branch prediction for one block per cycle.
//
// The branch target buffer (BTB) knows up to BTB_WAYS taken jumps of a block.
// A jump belongs to the block that holds its last parcel (2 bytes), and `slot`
// is that parcel. Directions come from a small TAGE predictor: a table of
// two-bit counters, and TAGE_N tagged tables that are indexed with more and
// more branch history. The hit with the longest history decides.
//
// Everything that training needs travels with the instruction, so the tables
// have one read and one write port. Predictions never affect correctness, and
// the tables need no reset.
module p_bpred
  import p_pkg::*;
(
    input  logic              clk,
    input  logic              rst_n,

    // The RAMs are read with the next address, so that their outputs belong
    // to the current one.
    input  logic [63:BLK]     next_block,
    input  ghr_t              next_ghr,
    input  logic [63:BLK]     block,
    input  slot_t             first,      // parcels before this one do not count
    input  logic              off,        // no prediction for this block

    output logic              taken,
    output slot_t             last,       // last parcel on the predicted path
    output br_kind_e          kind,
    output logic [63:1]       target,
    output logic [$clog2(BTB_WAYS):0] not_taken,  // known branches that are passed
    output bway_t [BTB_WAYS-1:0] way,
    output logic [TAGE_N-1:0] useful,
    output way_t              victim,     // way for a jump that is not known yet

    input  train_t            train
);
  localparam int unsigned SetW = $clog2(BTB_SETS);
  localparam int unsigned BtbTagW = 16;
  localparam int unsigned IdxW = $clog2(TAGE_DEPTH);
  localparam int unsigned BimW = $clog2(BIM_DEPTH);

  // --------------------------------------------------------------------- BTB
  typedef struct packed {
    logic [BtbTagW-1:0] tag;
    slot_t              slot;
    br_kind_e           kind;
    logic [63:1]        target;
  } btb_t;

  btb_t [BTB_WAYS-1:0] btb_q;
  logic [BTB_WAYS-1:0] match, btb_we;
  way_t next_way, try_;

  // Known jumps only change if they had the wrong target.
  // Tags are stored inverted: an empty entry (all zero) must not look like a jump
  // in the lowest part of the memory.
  assign btb_we = train.valid && train.taken && (!train.bp.known || train.miss)
                ? BTB_WAYS'(1) << train.bp.way : '0;

  for (genvar w = 0; w < BTB_WAYS; w++) begin : g_btb
    rv_ram #(
        .DEPTH(BTB_SETS), .WIDTH($bits(btb_t))
    ) u_btb (
        .clk, .re(1'b1), .raddr(next_block[BLK+:SetW]), .rdata(btb_q[w]),
        .we(btb_we[w]), .waddr(train.pc[BLK+:SetW]),
        .wdata({~train.pc[BLK+SetW+:BtbTagW], train.pc[BLK-1:1], train.kind, train.target})
    );
    assign match[w] = btb_q[w].tag == ~block[BLK+SetW+:BtbTagW];
  end
  // Round robin, but not over a jump of the same block
  always_comb begin
    victim = next_way;
    try_   = '0;
    for (int w = BTB_WAYS - 1; w >= 0; w--) begin
      try_ = next_way + way_t'(w);
      if (!match[try_]) victim = try_;
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      next_way <= '0;
    end else begin
      next_way <= next_way + 1'b1;
    end
  end

  // --------------------------------------------------------------- directions
  logic [FETCH_W-1:0][1:0] bim_q;
  logic [TAGE_N-1:0][TAGE_TAG-1:0] tag_q, tag_n, tag_now, t_tag;
  logic [TAGE_N-1:0][2:0] ctr_q;
  logic [TAGE_N-1:0][IdxW-1:0] idx_n, t_idx;

  // Training: the counter that made the prediction moves towards the outcome.
  // After a wrong prediction the branch also gets an entry in the next table
  // with longer history that has one to spare.
  logic t_cond, alloc_ok;
  logic [TAGE_N-1:0] t_we, t_uwe, t_unew;
  logic [2:0] t_ctr;
  logic [TAGE_N-1:0][2:0] t_wctr;
  dir_t t_dir;
  logic t_pred;
  assign t_dir  = train.bp.dir;
  assign t_pred = dir_taken(t_dir);
  assign t_cond = train.valid && train.kind == BR_COND && train.bp.known;
  always_comb begin
    t_ctr = t_dir.ctr;  // signed with a tag, else two bits unsigned
    if (t_dir.has_tag) begin
      if (train.taken && t_ctr != 3'b011) t_ctr = t_ctr + 3'd1;
      if (!train.taken && t_ctr != 3'b100) t_ctr = t_ctr - 3'd1;
    end else begin
      if (train.taken && t_ctr[1:0] != 2'd3) t_ctr = t_ctr + 3'd1;
      if (!train.taken && t_ctr[1:0] != 2'd0) t_ctr = t_ctr - 3'd1;
    end
    t_we     = '0;
    t_uwe    = '0;
    t_unew   = '0;
    alloc_ok = 1'b0;
    for (int i = 0; i < TAGE_N; i++) begin
      t_wctr[i] = t_ctr;
      if (t_cond && t_dir.has_tag && t_dir.prov == tage_t'(i)) begin
        t_we[i]   = 1'b1;
        t_uwe[i]  = t_dir.alt != t_pred;
        t_unew[i] = t_pred == train.taken;
      end else if (t_cond && t_pred != train.taken && (!t_dir.has_tag || tage_t'(i) > t_dir.prov)
                   && !alloc_ok && !train.bp.useful[i]) begin
        alloc_ok  = 1'b1;
        t_we[i]   = 1'b1;
        t_uwe[i]  = 1'b1;
        t_wctr[i] = train.taken ? 3'b000 : 3'b111;
      end
    end
    if (t_cond && t_pred != train.taken && !alloc_ok)
      for (int i = 0; i < TAGE_N; i++) if (!t_dir.has_tag || tage_t'(i) > t_dir.prov) t_uwe[i] = 1'b1;
  end

  for (genvar i = 0; i < TAGE_N; i++) begin : g_tage
    p_bhash #(.TABLE(i)) u_look (.block(next_block), .ghr(next_ghr), .idx(idx_n[i]), .tag(tag_n[i]));
    p_bhash #(.TABLE(i)) u_train (.block(train.pc[63:BLK]), .ghr(train.bp.ghr), .idx(t_idx[i]), .tag(t_tag[i]));
    rv_ram #(
        .DEPTH(TAGE_DEPTH), .WIDTH(TAGE_TAG + 3)
    ) u_entry (
        .clk, .re(1'b1), .raddr(idx_n[i]), .rdata({tag_q[i], ctr_q[i]}),
        .we(t_we[i]), .waddr(t_idx[i]), .wdata({t_tag[i] ^ TAGE_TAG'(train.pc[BLK-1:1]), t_wctr[i]})
    );
    rv_ram #(
        .DEPTH(TAGE_DEPTH), .WIDTH(1)
    ) u_useful (
        .clk, .re(1'b1), .raddr(idx_n[i]), .rdata(useful[i]),
        .we(t_uwe[i]), .waddr(t_idx[i]), .wdata(t_unew[i])
    );
  end
  always_ff @(posedge clk) tag_now <= tag_n;

  // Without a tagged entry. A branch that is new here starts as weakly taken.
  logic [FETCH_W-1:0] bim_we;
  assign bim_we = (t_cond && !t_dir.has_tag)
               || (train.valid && train.kind == BR_COND && !train.bp.known && train.taken)
                ? FETCH_W'(1) << train.pc[BLK-1:1] : '0;
  rv_ram #(
      .DEPTH(BIM_DEPTH), .WIDTH(2 * FETCH_W), .WE_W(FETCH_W)
  ) u_bim (
      .clk, .re(1'b1), .raddr(next_block[BLK+:BimW]), .rdata(bim_q),
      .we(bim_we), .waddr(train.pc[BLK+:BimW]), .wdata({FETCH_W{train.bp.known ? t_ctr[1:0] : 2'd2}})
  );

  // -------------------------------------------------------------- prediction
  logic [BTB_WAYS-1:0] go;
  logic [BTB_WAYS-1:0] sel;                   // the first taken one
  logic [BTB_WAYS-1:0][BTB_WAYS-1:0] before_;  // before_[v][w]: v comes first
  always_comb begin
    for (int w = 0; w < BTB_WAYS; w++) begin
      way[w].hit        = match[w] && btb_q[w].slot >= first && !off;
      way[w].kind       = btb_q[w].kind;
      way[w].slot       = btb_q[w].slot;
      way[w].dir.has_tag = 1'b0;
      way[w].dir.prov   = '0;
      way[w].dir.ctr    = {1'b0, bim_q[btb_q[w].slot]};
      way[w].dir.alt    = 1'b0;
      for (int i = 0; i < TAGE_N; i++) begin
        if (tag_q[i] == (tag_now[i] ^ TAGE_TAG'(btb_q[w].slot))) begin
          way[w].dir.alt    = dir_taken(way[w].dir);
          way[w].dir.has_tag = 1'b1;
          way[w].dir.prov   = tage_t'(i);
          way[w].dir.ctr    = ctr_q[i];
        end
      end
      go[w] = way[w].hit && (way[w].kind != BR_COND || dir_taken(way[w].dir));
    end
    for (int v = 0; v < BTB_WAYS; v++)
      for (int w = 0; w < BTB_WAYS; w++)
        before_[v][w] = btb_q[v].slot < btb_q[w].slot || (btb_q[v].slot == btb_q[w].slot && v < w);
    sel       = go;
    last      = '0;
    kind      = br_kind_e'('0);
    target    = '0;
    not_taken = '0;
    for (int w = 0; w < BTB_WAYS; w++) begin
      for (int v = 0; v < BTB_WAYS; v++) if (go[v] && before_[v][w]) sel[w] = 1'b0;
      if (sel[w]) begin
        last   = last | btb_q[w].slot;
        kind   = br_kind_e'(kind | btb_q[w].kind);
        target = target | btb_q[w].target;
      end
    end
    taken = go != '0;
    if (!taken) last = '1;
    for (int w = 0; w < BTB_WAYS; w++) begin
      logic passed;
      passed = way[w].hit && !go[w];
      for (int v = 0; v < BTB_WAYS; v++)
        if (go[v] && btb_q[v].slot <= btb_q[w].slot) passed = 1'b0;
      not_taken = not_taken + ($clog2(BTB_WAYS) + 1)'(passed);
    end
  end

  logic unused;
  assign unused = &{1'b0, train.bp.ras, train.bp.earlier, next_block, block};
endmodule
