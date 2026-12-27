// Machine-mode CSR file and trap state for a core that only has M mode.
//
// The core presents one instruction at a time, at its commit point:
//   csr_valid  a CSR instruction commits (its write happens at the clock edge)
//   trap_valid the instruction takes an exception instead of committing
//   mret       an MRET commits
//   retire     number of instructions that complete; counts in minstret
// `csr_illegal` is combinational, so the core can turn it into a trap in the
// same cycle and must then keep csr_valid low.
//
// Not implemented yet: interrupts (mie and mip read as zero), S and U modes,
// PMP, and the `time` counter.
module rv_csr
  import rv_pkg::*;
#(
    parameter logic [63:0] HART_ID = 64'd0,
    parameter logic [25:0] MISA_EXT = 26'h000_1100  // I, M
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        csr_valid,
    input  logic [11:0] csr_addr,
    input  logic [ 1:0] csr_op,       // funct3[1:0]: 1 write, 2 set, 3 clear
    input  logic        csr_no_write, // set/clear with rs1/zimm field equal to 0
    input  logic [63:0] csr_wdata,
    output logic [63:0] csr_rdata,
    output logic        csr_illegal,
    input  logic        trap_valid,
    input  logic [ 3:0] trap_cause,
    input  logic [63:0] trap_pc,
    input  logic [63:0] trap_tval,
    input  logic        mret,
    input  logic [ 1:0] retire,
    output logic [63:0] trap_vector,
    output logic [63:0] epc
);
  logic mstatus_mie, mstatus_mpie;
  logic [61:0] mtvec_base, mepc_hi;
  logic [63:0] mscratch, mcause, mtval, mcycle, minstret;
  logic inhibit_cy, inhibit_ir;

  logic known, write, we;
  logic [63:0] rdata, wdata;

  always_comb begin
    known = 1'b1;
    rdata = '0;
    case (csr_addr)
      // MPP always reads as M: no other mode exists.
      CSR_MSTATUS:       rdata = {51'b0, 2'b11, 3'b0, mstatus_mpie, 3'b0, mstatus_mie, 3'b0};
      CSR_MISA:          rdata = {2'd2, 36'b0, MISA_EXT};
      CSR_MTVEC:         rdata = {mtvec_base, 2'b00};
      CSR_MCOUNTINHIBIT: rdata = {61'b0, inhibit_ir, 1'b0, inhibit_cy};
      CSR_MSCRATCH:      rdata = mscratch;
      CSR_MEPC:          rdata = {mepc_hi, 2'b00};
      CSR_MCAUSE:        rdata = mcause;
      CSR_MTVAL:         rdata = mtval;
      CSR_MCYCLE, CSR_CYCLE:     rdata = mcycle;
      CSR_MINSTRET, CSR_INSTRET: rdata = minstret;
      CSR_MHARTID:       rdata = HART_ID;
      CSR_MIE, CSR_MIP, CSR_MVENDORID, CSR_MARCHID, CSR_MIMPID, CSR_MCONFIGPTR: rdata = '0;
      default:
        // mhpmcounter3-31 and mhpmevent3-31 exist but are hardwired to zero.
        known = (csr_addr[11:5] == 7'h58 || csr_addr[11:5] == 7'h19) && csr_addr[4:0] >= 5'd3;
    endcase
  end

  assign write       = !csr_no_write;
  assign csr_illegal = !known || (write && csr_addr[11:10] == 2'b11);
  assign csr_rdata   = rdata;
  assign we          = csr_valid && write && !csr_illegal;

  always_comb begin
    case (csr_op)
      2'd2:    wdata = rdata | csr_wdata;
      2'd3:    wdata = rdata & ~csr_wdata;
      default: wdata = csr_wdata;
    endcase
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      mstatus_mie  <= 1'b0;
      mstatus_mpie <= 1'b0;
      mtvec_base   <= '0;
      mepc_hi      <= '0;
      mscratch     <= '0;
      mcause       <= '0;
      mtval        <= '0;
      mcycle       <= '0;
      minstret     <= '0;
      inhibit_cy   <= 1'b0;
      inhibit_ir   <= 1'b0;
    end else begin
      // An explicit write below overrides the increment of the same cycle.
      if (!inhibit_cy) mcycle <= mcycle + 64'd1;
      if (!inhibit_ir) minstret <= minstret + 64'(retire);

      if (trap_valid) begin
        mstatus_mpie <= mstatus_mie;
        mstatus_mie  <= 1'b0;
        mepc_hi      <= trap_pc[63:2];
        mcause       <= {60'b0, trap_cause};
        mtval        <= trap_tval;
      end else if (mret) begin
        mstatus_mie  <= mstatus_mpie;
        mstatus_mpie <= 1'b1;
      end else if (we) begin
        case (csr_addr)
          CSR_MSTATUS: begin
            mstatus_mie  <= wdata[3];
            mstatus_mpie <= wdata[7];
          end
          CSR_MTVEC:         mtvec_base <= wdata[63:2];
          CSR_MCOUNTINHIBIT: {inhibit_ir, inhibit_cy} <= {wdata[2], wdata[0]};
          CSR_MSCRATCH:      mscratch <= wdata;
          CSR_MEPC:          mepc_hi <= wdata[63:2];
          CSR_MCAUSE:        mcause <= wdata;
          CSR_MTVAL:         mtval <= wdata;
          CSR_MCYCLE:        mcycle <= wdata;
          CSR_MINSTRET:      minstret <= wdata;
          default: ;
        endcase
      end
    end
  end

  assign trap_vector = {mtvec_base, 2'b00};
  assign epc         = {mepc_hi, 2'b00};

  logic unused;
  assign unused = &{1'b0, trap_pc[1:0]};  // always zero without the C extension
endmodule
