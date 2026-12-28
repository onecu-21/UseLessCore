// Privileged state of a core with M, S and U modes: CSRs, trap entry and
// return, interrupt selection and the PMP registers.
//
// The core presents one instruction at a time:
//   csr_valid   a CSR instruction performs its write at the clock edge
//   trap_valid  an exception or interrupt is taken
//   mret, sret  a trap return completes
//   retire      number of instructions that complete; counts in minstret
// `csr_illegal` is combinational and includes the privilege checks; the core
// must keep csr_valid low when it is set.
module rv_priv
  import rv_pkg::*;
#(
    parameter logic [63:0] HART_ID  = 64'd0,
    parameter logic [25:0] MISA_EXT = 26'h014_112d  // I, M, A, C, F, D, S, U
) (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        csr_valid,
    input  logic [11:0] csr_addr,
    input  logic [ 1:0] csr_op,        // funct3[1:0]: 1 write, 2 set, 3 clear
    input  logic        csr_no_write,  // set/clear with rs1/zimm field equal to 0
    input  logic        csr_pc1,       // bit 1 of the address of the instruction
    input  logic [63:0] csr_wdata,
    output logic [63:0] csr_rdata,
    output logic        csr_illegal,

    input  logic        trap_valid,
    input  logic        trap_intr,
    input  logic [ 3:0] trap_cause,
    input  logic [63:0] trap_pc,
    input  logic [63:0] trap_tval,
    output logic [63:0] trap_vector,
    input  logic        mret,
    input  logic        sret,
    output logic [63:0] mepc,
    output logic [63:0] sepc,
    input  logic [ 2:0] retire,
    input  logic [ 4:0] fflags_set,  // floating-point exceptions of these instructions
    input  logic        fs_dirty,    // they changed the floating-point state

    // Interrupt lines, and the time from the platform
    input  logic        irq_m_soft,
    input  logic        irq_m_timer,
    input  logic        irq_m_ext,
    input  logic        irq_s_ext,
    input  logic [63:0] mtime,
    output logic        irq_valid,  // an interrupt should be taken now
    output logic [ 3:0] irq_cause,
    output logic        wfi_wake,   // an enabled interrupt is pending

    output priv_e       prv,
    output priv_e       data_prv,  // mode that loads and stores are checked with
    output logic        sum,
    output logic        mxr,
    output logic        sv39,      // translation is on for S and U mode
    output logic [55:12] satp_ppn,
    output logic        tvm,
    output logic        tw,
    output logic        tsr,
    output logic        rvc_en,    // misa.C
    output logic        fs_off,    // floating-point instructions are illegal
    output logic [2:0]  frm,
    output pmp_t [PMP_ENTRIES-1:0] pmp
);
  localparam logic [11:0] MIDELEG_MASK = 12'h222;
  localparam logic [11:0] MIE_MASK     = 12'haaa;
  // Everything except ECALL from M and the reserved causes. With compressed
  // instructions no jump is misaligned, and bit 0 cannot be set.
  localparam logic [15:0] MEDELEG_MASK = 16'hb3ff;

  // ------------------------------------------------------------------- state
  logic mie_g, sie_g, mpie, spie, mprv, tvm_q, tw_q, tsr_q;
  priv_e mpp, spp;  // spp is only ever U or S
  logic [1:0] fs;
  logic [15:0] medeleg;
  logic [11:0] mideleg, mie, mip, mip_sw;
  logic [63:0] mtvec, stvec, mscratch, sscratch, mcause, scause, mtval, stval;
  logic [63:0] mcycle, minstret;
  logic [2:0] mcounteren, scounteren;
  logic mfiom, sfiom, inhibit_cy, inhibit_ir;
  logic [63:1] mepc_q, sepc_q;
  logic misa_c;
  logic [4:0] fflags;
  logic [15:0] asid;  // stored only: the TLBs are emptied instead

  // Without compressed instructions the return addresses are 4-byte aligned.
  assign rvc_en = MISA_EXT[2] && misa_c;
  assign mepc = {mepc_q[63:2], mepc_q[1] && rvc_en, 1'b0};
  assign sepc = {sepc_q[63:2], sepc_q[1] && rvc_en, 1'b0};
  assign fs_off = fs == 2'b00;
  assign tvm  = tvm_q;
  assign tw   = tw_q;
  assign tsr  = tsr_q;
  assign data_prv = mprv ? mpp : prv;

  // mip_sw holds the software-writable bits of mip.
  always_comb begin
    mip     = mip_sw;
    mip[3]  = irq_m_soft;
    mip[7]  = irq_m_timer;
    mip[11] = irq_m_ext;
    mip[9]  = mip_sw[9] || irq_s_ext;
  end

  // --------------------------------------------------------------- interrupts
  logic [11:0] m_pend, s_pend, take;
  assign m_pend    = prv != PRV_M || mie_g ? mip & mie & ~mideleg : '0;
  assign s_pend    = prv == PRV_U || (prv == PRV_S && sie_g) ? mip & mie & mideleg : '0;
  assign take      = m_pend != '0 ? m_pend : s_pend;
  assign irq_valid = take != '0;
  assign wfi_wake  = (mip & mie) != '0;
  always_comb begin
    if (take[11]) irq_cause = 4'd11;
    else if (take[3]) irq_cause = 4'd3;
    else if (take[7]) irq_cause = 4'd7;
    else if (take[9]) irq_cause = 4'd9;
    else if (take[1]) irq_cause = 4'd1;
    else irq_cause = 4'd5;
  end

  // --------------------------------------------------------------- trap entry
  logic to_s, use_table;
  logic [63:2] base;
  assign to_s = prv != PRV_M && (trap_intr ? mideleg[trap_cause] : medeleg[trap_cause]);
  assign base = to_s ? stvec[63:2] : mtvec[63:2];
  assign use_table = trap_intr && (to_s ? stvec[0] : mtvec[0]);
  assign trap_vector = {base + (use_table ? 62'(trap_cause) : '0), 2'b00};

  // --------------------------------------------------------------------- read
  logic known, write, we, pmp_cfg_sel, pmp_addr_sel;
  logic [63:0] mstatus, sstatus, rdata, old, wdata, pmp_rdata;

  assign mstatus = {fs == 2'b11, 27'b0, 4'b1010, 9'b0, tsr_q, tw_q, tvm_q, mxr, sum, mprv, 2'b0,
                    fs, mpp, 2'b0, spp[0], mpie, 1'b0, spie, 1'b0, mie_g, 1'b0, sie_g, 1'b0};
  // UXL, SD, MXR, SUM, FS, SPP, SPIE, SIE
  assign sstatus = mstatus & 64'h8000_0003_000c_6122;

  assign pmp_cfg_sel  = csr_addr[11:4] == 8'h3a && !csr_addr[0];
  assign pmp_addr_sel = csr_addr[11:4] >= 8'h3b && csr_addr[11:4] <= 8'h3e;
  always_comb begin
    pmp_rdata = '0;
    for (int i = 0; i < PMP_ENTRIES; i++) begin
      if (pmp_cfg_sel && int'(csr_addr[3:1]) == i / 8)
        pmp_rdata[8*(i%8)+:8] = {pmp[i].l, 2'b0, pmp[i].a, pmp[i].x, pmp[i].w, pmp[i].r};
      // Address bits below the granularity depend on the mode.
      if (pmp_addr_sel && int'(csr_addr[6:0]) - 'h30 == i)
        pmp_rdata = {10'b0, pmp[i].addr[53:4],
                     pmp[i].a[1] ? {pmp[i].addr[3], 3'b111} : 4'b0000};
    end
  end

  always_comb begin
    known = 1'b1;
    rdata = '0;
    case (csr_addr)
      CSR_MSTATUS:       rdata = mstatus;
      CSR_SSTATUS:       rdata = sstatus;
      CSR_FFLAGS:        rdata = {59'b0, fflags};
      CSR_FRM:           rdata = {61'b0, frm};
      CSR_FCSR:          rdata = {56'b0, frm, fflags};
      CSR_MISA:          rdata = {2'd2, 36'b0, MISA_EXT[25:3], rvc_en, MISA_EXT[1:0]};
      CSR_MEDELEG:       rdata = {48'b0, medeleg};
      CSR_MIDELEG:       rdata = {52'b0, mideleg};
      CSR_MIE:           rdata = {52'b0, mie};
      CSR_MIP:           rdata = {52'b0, mip};
      CSR_SIE:           rdata = {52'b0, mie & mideleg};
      CSR_SIP:           rdata = {52'b0, mip & mideleg};
      CSR_MTVEC:         rdata = mtvec;
      CSR_STVEC:         rdata = stvec;
      CSR_MCOUNTEREN:    rdata = {61'b0, mcounteren};
      CSR_SCOUNTEREN:    rdata = {61'b0, scounteren};
      CSR_MCOUNTINHIBIT: rdata = {61'b0, inhibit_ir, 1'b0, inhibit_cy};
      CSR_MENVCFG:       rdata = {63'b0, mfiom};
      CSR_SENVCFG:       rdata = {63'b0, sfiom};
      CSR_MSCRATCH:      rdata = mscratch;
      CSR_SSCRATCH:      rdata = sscratch;
      CSR_MEPC:          rdata = mepc;
      CSR_SEPC:          rdata = sepc;
      CSR_MCAUSE:        rdata = mcause;
      CSR_SCAUSE:        rdata = scause;
      CSR_MTVAL:         rdata = mtval;
      CSR_STVAL:         rdata = stval;
      CSR_SATP:          rdata = {sv39, 3'b0, asid, satp_ppn};
      CSR_MCYCLE, CSR_CYCLE:     rdata = mcycle;
      CSR_MINSTRET, CSR_INSTRET: rdata = minstret;
      CSR_TIME:          rdata = mtime;
      CSR_MHARTID:       rdata = HART_ID;
      CSR_MVENDORID, CSR_MARCHID, CSR_MIMPID, CSR_MCONFIGPTR: rdata = '0;
      // No debug triggers: the registers exist and always read as zero.
      CSR_TSELECT, CSR_TDATA1, CSR_TDATA2, CSR_TDATA3, CSR_TINFO: rdata = '0;
      default: begin
        // mhpmcounter3-31 and mhpmevent3-31 exist but are hardwired to zero.
        known = pmp_cfg_sel || pmp_addr_sel
             || ((csr_addr[11:5] == 7'h58 || csr_addr[11:5] == 7'h19) && csr_addr[4:0] >= 5'd3);
        rdata = pmp_rdata;
      end
    endcase
  end

  logic user_counter, counter_ok, fp_csr;
  assign fp_csr       = csr_addr == CSR_FFLAGS || csr_addr == CSR_FRM || csr_addr == CSR_FCSR;
  assign user_counter = csr_addr[11:2] == 10'h300;
  assign counter_ok   = (prv == PRV_M || mcounteren[csr_addr[1:0] & {2{user_counter}}])
                     && (prv != PRV_U || scounteren[csr_addr[1:0] & {2{user_counter}}]);

  assign write       = !csr_no_write;
  assign csr_illegal = !known || prv < csr_addr[9:8] || (write && csr_addr[11:10] == 2'b11)
                    || (user_counter && !counter_ok) || (fp_csr && fs_off)
                    || (csr_addr == CSR_SATP && prv == PRV_S && tvm_q);
  assign csr_rdata   = rdata;
  assign we          = csr_valid && write && !csr_illegal;

  // -------------------------------------------------------------------- write
  always_comb begin
    old = rdata;
    // The external interrupt line must not leak into the software bit.
    if (csr_addr == CSR_MIP) old[9] = mip_sw[9];
    case (csr_op)
      2'd2:    wdata = old | csr_wdata;
      2'd3:    wdata = old & ~csr_wdata;
      default: wdata = csr_wdata;
    endcase
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      prv        <= PRV_M;
      mie_g      <= 1'b0;
      sie_g      <= 1'b0;
      mpie       <= 1'b0;
      spie       <= 1'b0;
      mpp        <= PRV_U;
      spp        <= PRV_U;
      fs         <= 2'b00;
      mprv       <= 1'b0;
      sum        <= 1'b0;
      sv39       <= 1'b0;
      asid       <= '0;
      satp_ppn   <= '0;
      mxr        <= 1'b0;
      tvm_q      <= 1'b0;
      tw_q       <= 1'b0;
      tsr_q      <= 1'b0;
      medeleg    <= '0;
      mideleg    <= '0;
      mie        <= '0;
      mip_sw     <= '0;
      mtvec      <= '0;
      stvec      <= '0;
      mscratch   <= '0;
      sscratch   <= '0;
      misa_c     <= 1'b1;
      fflags     <= '0;
      frm        <= '0;
      mepc_q     <= '0;
      sepc_q     <= '0;
      mcause     <= '0;
      scause     <= '0;
      mtval      <= '0;
      stval      <= '0;
      mcycle     <= '0;
      minstret   <= '0;
      mcounteren <= '0;
      scounteren <= '0;
      mfiom      <= 1'b0;
      sfiom      <= 1'b0;
      inhibit_cy <= 1'b0;
      inhibit_ir <= 1'b0;
      for (int i = 0; i < PMP_ENTRIES; i++) pmp[i] <= '0;
    end else begin
      // An explicit write below overrides the increment of the same cycle.
      if (!inhibit_cy) mcycle <= mcycle + 64'd1;
      if (!inhibit_ir) minstret <= minstret + 64'(retire);

      fflags <= fflags | fflags_set;
      if (fs_dirty) fs <= 2'b11;

      if (trap_valid && to_s) begin
        prv    <= PRV_S;
        spp    <= prv;
        spie   <= sie_g;
        sie_g  <= 1'b0;
        sepc_q <= trap_pc[63:1];
        scause <= {trap_intr, 59'b0, trap_cause};
        stval  <= trap_tval;
      end else if (trap_valid) begin
        prv    <= PRV_M;
        mpp    <= prv;
        mpie   <= mie_g;
        mie_g  <= 1'b0;
        mepc_q <= trap_pc[63:1];
        mcause <= {trap_intr, 59'b0, trap_cause};
        mtval  <= trap_tval;
      end else if (mret) begin
        prv   <= mpp;
        mie_g <= mpie;
        mpie  <= 1'b1;
        mpp   <= PRV_U;
        if (mpp != PRV_M) mprv <= 1'b0;
      end else if (sret) begin
        prv   <= spp;
        sie_g <= spie;
        spie  <= 1'b1;
        spp   <= PRV_U;
        mprv  <= 1'b0;
      end else if (we) begin
        if (fp_csr) fs <= 2'b11;
        case (csr_addr)
          CSR_FFLAGS:        fflags <= wdata[4:0];
          CSR_FRM:           frm <= wdata[2:0];
          CSR_FCSR:          {frm, fflags} <= wdata[7:0];
          CSR_MSTATUS, CSR_SSTATUS: begin
            sie_g <= wdata[1];
            spie  <= wdata[5];
            spp   <= wdata[8] ? PRV_S : PRV_U;
            fs    <= wdata[14:13];
            sum   <= wdata[18];
            mxr   <= wdata[19];
            if (csr_addr == CSR_MSTATUS) begin
              mie_g <= wdata[3];
              mpie  <= wdata[7];
              mpp   <= wdata[12:11] == 2'b10 ? PRV_U : priv_e'(wdata[12:11]);
              mprv  <= wdata[17];
              tvm_q <= wdata[20];
              tw_q  <= wdata[21];
              tsr_q <= wdata[22];
            end
          end
          // C cannot go away where the next instruction would be misaligned.
          CSR_MISA:          misa_c <= wdata[2] || (misa_c && csr_pc1);
          // A mode other than Bare and Sv39 leaves satp unchanged.
          CSR_SATP: if (wdata[62:60] == 3'b0) {sv39, asid, satp_ppn} <= {wdata[63], wdata[59:0]};
          CSR_MEDELEG:       medeleg <= wdata[15:0] & {MEDELEG_MASK[15:1], !rvc_en};
          CSR_MIDELEG:       mideleg <= wdata[11:0] & MIDELEG_MASK;
          CSR_MIE:           mie <= wdata[11:0] & MIE_MASK;
          CSR_MIP:           mip_sw <= wdata[11:0] & MIDELEG_MASK;
          CSR_SIE:           mie <= (mie & ~mideleg) | (wdata[11:0] & mideleg);
          // From S mode only the software interrupt can be changed.
          CSR_SIP:           if (mideleg[1]) mip_sw[1] <= wdata[1];
          CSR_MTVEC:         mtvec <= {wdata[63:2], 1'b0, wdata[0]};
          CSR_STVEC:         stvec <= {wdata[63:2], 1'b0, wdata[0]};
          CSR_MCOUNTEREN:    mcounteren <= wdata[2:0];
          CSR_SCOUNTEREN:    scounteren <= wdata[2:0];
          CSR_MCOUNTINHIBIT: {inhibit_ir, inhibit_cy} <= {wdata[2], wdata[0]};
          CSR_MENVCFG:       mfiom <= wdata[0];
          CSR_SENVCFG:       sfiom <= wdata[0];
          CSR_MSCRATCH:      mscratch <= wdata;
          CSR_SSCRATCH:      sscratch <= wdata;
          CSR_MEPC:          mepc_q <= wdata[63:1];
          CSR_SEPC:          sepc_q <= wdata[63:1];
          CSR_MCAUSE:        mcause <= wdata;
          CSR_SCAUSE:        scause <= wdata;
          CSR_MTVAL:         mtval <= wdata;
          CSR_STVAL:         stval <= wdata;
          CSR_MCYCLE:        mcycle <= wdata;
          CSR_MINSTRET:      minstret <= wdata;
          default: ;
        endcase

        for (int i = 0; i < PMP_ENTRIES; i++) begin
          if (pmp_cfg_sel && int'(csr_addr[3:1]) == i / 8 && !pmp[i].l) begin
            pmp[i].l <= wdata[8*(i%8)+7];
            // NA4 is smaller than the granularity and becomes NAPOT.
            pmp[i].a <= wdata[8*(i%8)+3+:2] == 2'b10 ? PMP_NAPOT : wdata[8*(i%8)+3+:2];
            pmp[i].x <= wdata[8*(i%8)+2];
            pmp[i].w <= wdata[8*(i%8)+1] && wdata[8*(i%8)];  // W without R is reserved
            pmp[i].r <= wdata[8*(i%8)];
          end
          // The address of a locked TOR entry includes the one before it.
          if (pmp_addr_sel && int'(csr_addr[6:0]) - 'h30 == i && !pmp[i].l
              && !(i != PMP_ENTRIES - 1 && pmp[(i+1)%PMP_ENTRIES].l
                   && pmp[(i+1)%PMP_ENTRIES].a == PMP_TOR))
            pmp[i].addr <= wdata[53:0];
        end
      end
    end
  end

  logic unused;
  assign unused = &{1'b0, trap_pc[0]};
endmodule
