// Physical memory protection check for one access, 64-byte granularity.
//
// `lo` and `hi` are the 64-byte grains of the first and the last byte. The
// lowest matching entry decides, and it has to cover the whole access.
module rv_pmp
  import rv_pkg::*;
(
    input  pmp_t [PMP_ENTRIES-1:0] pmp,
    input  logic [55:6]            lo,
    input  logic [55:6]            hi,
    input  logic                   r,
    input  logic                   w,
    input  logic                   x,
    input  logic                   m_mode,
    output logic                   ok
);
  // Bits [53:4] of an entry's address count 64-byte grains.
  function automatic logic covers(input logic [1:0] mode, input logic [53:3] addr,
                                  input logic [53:4] base, input logic [55:6] g);
    logic [49:0] ones;
    // Trailing ones of the address select the size of a NAPOT region.
    ones = addr[52:3] & ~(addr[52:3] + 50'd1);
    case (mode)
      PMP_OFF: covers = 1'b0;
      PMP_TOR: covers = g >= base && g < addr[53:4];
      default: covers = ((addr[53:4] ^ g) & ~ones) == '0;
    endcase
  endfunction

  logic [PMP_ENTRIES-1:0] m_lo, m_hi, first_lo, first_hi, allow;
  logic [PMP_ENTRIES-1:0][53:4] base;
  // A TOR region starts where the entry before it ends.
  assign base[0] = '0;
  for (genvar i = 1; i < PMP_ENTRIES; i++) begin : g_base
    assign base[i] = pmp[i-1].addr[53:4];
  end

  always_comb begin
    for (int i = 0; i < PMP_ENTRIES; i++) begin
      m_lo[i]  = covers(pmp[i].a, pmp[i].addr[53:3], base[i], lo);
      m_hi[i]  = covers(pmp[i].a, pmp[i].addr[53:3], base[i], hi);
      allow[i] = (m_mode && !pmp[i].l)
              || ((!r || pmp[i].r) && (!w || pmp[i].w) && (!x || pmp[i].x));
    end
  end
  assign first_lo = m_lo & -m_lo;
  assign first_hi = m_hi & -m_hi;
  // Without any match only M mode may access.
  assign ok = first_lo == first_hi && (m_lo == '0 ? m_mode : (first_lo & allow) != '0);
endmodule
