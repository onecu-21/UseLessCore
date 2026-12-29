// Physical memory protection check for one access, 64-byte granularity.
//
// `lo` and `hi` are the 64-byte grains of the first and the last byte. The
// lowest matching entry decides, and it has to cover the whole access. Both are
// in the same page, so most of the address is compared only once.
module rv_pmp
  import rv_pkg::*;
(
    input  pmp_t [PMP_ENTRIES-1:0] pmp,
    input  logic [55:6]            lo,
    input  logic [11:6]            hi,
    input  logic                   r,
    input  logic                   w,
    input  logic                   x,
    input  logic                   m_mode,
    output logic                   ok
);
  // Bits [53:4] of an entry's address count 64-byte grains, bits [53:10] pages.
  logic [PMP_ENTRIES-1:0] m_lo, m_hi, first_lo, first_hi, allow;
  logic [PMP_ENTRIES-1:0] lt, eq, near, lt_lo, lt_hi;  // address below the entry's / same page
  logic [PMP_ENTRIES-1:0][49:0] ones;

  always_comb begin
    for (int i = 0; i < PMP_ENTRIES; i++) begin
      lt[i]    = lo[55:12] < pmp[i].addr[53:10];
      eq[i]    = lo[55:12] == pmp[i].addr[53:10];
      lt_lo[i] = lt[i] || (eq[i] && lo[11:6] < pmp[i].addr[9:4]);
      lt_hi[i] = lt[i] || (eq[i] && hi < pmp[i].addr[9:4]);
      // Trailing ones of the address select the size of a NAPOT region.
      ones[i]  = pmp[i].addr[52:3] & ~(pmp[i].addr[52:3] + 50'd1);
      near[i]  = ((lo[55:12] ^ pmp[i].addr[53:10]) & ~ones[i][49:6]) == '0;
    end
  end

  always_comb begin
    for (int i = 0; i < PMP_ENTRIES; i++) begin
      case (pmp[i].a)
        PMP_OFF: {m_lo[i], m_hi[i]} = 2'b00;
        // A TOR region starts where the entry before it ends.
        PMP_TOR: begin
          m_lo[i] = lt_lo[i] && (i == 0 || !lt_lo[(i+PMP_ENTRIES-1)%PMP_ENTRIES]);
          m_hi[i] = lt_hi[i] && (i == 0 || !lt_hi[(i+PMP_ENTRIES-1)%PMP_ENTRIES]);
        end
        default: begin
          m_lo[i] = near[i] && ((lo[11:6] ^ pmp[i].addr[9:4]) & ~ones[i][5:0]) == '0;
          m_hi[i] = near[i] && ((hi ^ pmp[i].addr[9:4]) & ~ones[i][5:0]) == '0;
        end
      endcase
      allow[i] = (m_mode && !pmp[i].l)
              || ((!r || pmp[i].r) && (!w || pmp[i].w) && (!x || pmp[i].x));
    end
  end
  assign first_lo = m_lo & -m_lo;
  assign first_hi = m_hi & -m_hi;
  // Without any match only M mode may access.
  assign ok = first_lo == first_hi && (m_lo == '0 ? m_mode : (first_lo & allow) != '0);
endmodule
