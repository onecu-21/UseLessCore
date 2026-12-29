// Hardware page table walker for Sv39, shared by instruction (i) and data (d)
// side. Data goes first. Accessed and dirty bits are never written: a page
// without the accessed bit gives a page fault.
//
// A result is announced with `done` for one cycle together with the page it
// belongs to. The requester may have gone away or changed its mind meanwhile;
// it has to compare `vpn`. `flush` cancels the walk in progress.
//
// The PMP checker is outside, so that a small core can share it. The walker needs
// it for a read of `m_req_addr` with the rights of S mode while `pmp_req` is set.
module rv_ptw
  import rv_pkg::*;
#(
    parameter logic [63:0] RAM_BASE = 64'h8000_0000,  // page tables must be here
    parameter logic [63:0] RAM_SIZE = 64'h20_0000
) (
    input  logic         clk,
    input  logic         rst_n,
    input  logic         flush,
    input  logic [55:12] root,
    output logic         pmp_req,
    input  logic         pmp_ok,

    input  logic         i_req,
    input  logic [38:12] i_vpn,
    input  logic         d_req,
    input  logic [38:12] d_vpn,

    output logic         i_done,
    output logic         d_done,
    output tlb_ent_t     ent,           // for the TLB if there is no fault
    output logic         page_fault,
    output logic         access_fault,  // the table itself is out of reach

    output logic         m_req_valid,
    input  logic         m_req_ready,
    output logic [63:0]  m_req_addr,
    input  logic         m_rsp_valid,
    input  logic [63:0]  m_rsp_rdata
);
  typedef enum logic [2:0] {IDLE, REQ, WAIT, CHECK, DROP} state_e;
  state_e state;

  logic for_d, table_ok;
  logic [38:12] vpn;
  logic [1:0] level;
  logic [55:12] base;
  logic [63:0] pte;
  logic [8:0] index;
  logic [55:0] addr;

  always_comb begin
    case (level)
      2'd2:    index = vpn[38:30];
      2'd1:    index = vpn[29:21];
      default: index = vpn[20:12];
    endcase
  end
  assign addr        = {base, index, 3'b000};
  assign m_req_addr  = {8'b0, addr};
  assign table_ok    = pmp_ok && in_region(m_req_addr, RAM_BASE, RAM_SIZE);
  assign m_req_valid = state == REQ && table_ok && !flush;

  assign pmp_req     = state == REQ;

  // ---------------------------------------------------------- decode the entry
  logic v, r, w, x, u, a, d, leaf, bad;
  assign {d, a, u, x, w, r, v} = {pte[7:6], pte[4:0]};
  assign leaf = r || x;
  always_comb begin
    bad = !v || (w && !r) || pte[63:54] != '0;
    if (leaf) begin
      // A superpage has to be aligned to its size.
      if (level != 2'd0 && pte[18:10] != '0) bad = 1'b1;
      if (level == 2'd2 && pte[27:19] != '0) bad = 1'b1;
      if (!a) bad = 1'b1;
    end else if (level == 2'd0 || d || a || u) bad = 1'b1;
  end

  logic done;
  assign done         = !flush && ((state == REQ && !table_ok) || (state == CHECK && (leaf || bad)));
  assign i_done       = done && !for_d;
  assign d_done       = done && for_d;
  assign access_fault = state == REQ;
  assign page_fault   = state == CHECK && bad;
  assign ent          = {vpn, level, pte[53:10], d, u, x, w, r};

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state <= IDLE;
      for_d <= 1'b0;
      vpn   <= '0;
      level <= '0;
      base  <= '0;
    end else begin
      case (state)
        IDLE: if ((i_req || d_req) && !flush) begin
          state <= REQ;
          for_d <= d_req;
          vpn   <= d_req ? d_vpn : i_vpn;
          level <= 2'd2;
          base  <= root;
        end
        REQ: begin
          if (flush || !table_ok) state <= IDLE;
          else if (m_req_ready) state <= WAIT;
        end
        WAIT: begin
          if (m_rsp_valid) state <= flush ? IDLE : CHECK;
          else if (flush) state <= DROP;
        end
        CHECK: begin
          if (flush || leaf || bad) state <= IDLE;
          else begin
            state <= REQ;
            level <= level - 2'd1;
            base  <= pte[53:10];
          end
        end
        default: if (m_rsp_valid) state <= IDLE;  // DROP
      endcase
    end
  end
  always_ff @(posedge clk) if (m_rsp_valid) pte <= m_rsp_rdata;

  logic unused;
  assign unused = &{1'b0, pte[5], pte[9:8]};  // G and the software bits
endmodule
