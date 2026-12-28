// Fully associative Sv39 TLB. Lookup is combinational and includes the
// permission check. Entries carry no address space number: writing satp and
// SFENCE.VMA empty the TLB.
module rv_tlb
  import rv_pkg::*;
#(
    parameter int unsigned ENTRIES = 16  // power of two
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        flush,

    input  logic [38:12] vpn,
    input  logic        w,       // store or atomic; neither w nor x is a load
    input  logic        x,
    input  logic        s_mode,  // access with S permissions, otherwise U
    input  logic        sum,
    input  logic        mxr,
    output logic        hit,
    output logic        fault,   // hit, but not allowed
    output logic [55:12] ppn,

    input  logic        fill,
    input  tlb_ent_t    fill_ent
);
  localparam int unsigned IdxW = $clog2(ENTRIES);

  tlb_ent_t ent[ENTRIES];
  logic [ENTRIES-1:0] valid, match;
  logic [IdxW-1:0] next;
  tlb_ent_t e;

  always_comb begin
    // Entries can overlap while software changes the page size of a mapping;
    // then any one of them will do.
    e = '0;
    for (int i = ENTRIES - 1; i >= 0; i--) begin
      match[i] = valid[i] && ent[i].vpn[38:30] == vpn[38:30]
              && (ent[i].level[1] || ent[i].vpn[29:21] == vpn[29:21])
              && (ent[i].level != 2'd0 || ent[i].vpn[20:12] == vpn[20:12]);
      if (match[i]) e = ent[i];
    end
  end
  assign hit = match != '0;
  assign ppn = {e.ppn[55:30],
                e.level[1] ? vpn[29:21] : e.ppn[29:21],
                e.level != 2'd0 ? vpn[20:12] : e.ppn[20:12]};
  // The walker only delivers entries with the accessed bit set. A store to a
  // page without the dirty bit faults, so that software sets it.
  assign fault = (e.u ? s_mode && (x || !sum) : !s_mode)
              || (x ? !e.x : w ? !e.w || !e.d : !e.r && !(mxr && e.x));

  always_ff @(posedge clk) if (fill) ent[next] <= fill_ent;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      valid <= '0;
      next  <= '0;
    end else if (flush) begin
      valid <= '0;
    end else if (fill) begin
      valid[next] <= 1'b1;
      next        <= next + 1'b1;
    end
  end

  logic unused;
  assign unused = &{1'b0, e.vpn};
endmodule
