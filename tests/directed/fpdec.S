# Every floating-point encoding: all values of funct7, the rounding mode and,
# where it selects the operation, rs2. The ones that do not exist must trap,
# with their encoding in mtval; the comparison with Spike checks that.
#include "riscv_test.h"
#include "test_macros.h"

RVTEST_RV64M
RVTEST_CODE_BEGIN
  la t0, handler
  csrw mtvec, t0
  li TESTNUM, 2
  li t0, 0x6000
  csrs mstatus, t0
  csrw fcsr, x0
  la x11, tdat
  li t0, 0x4008000000000000
  fmv.d.x f11, t0
  .irp r, 0, 1, 2, 3, 4, 5, 12, 13, 31
  fmv.d.x f\r, t0
  .endr

  # OP-FP with rd = 10 and rs1 = 11; rs2 is 0 to 4 or 31
  .macro OPFP rs2
  .set f7, 0
  .rept 128
  .set rm, 0
  .rept 8
  .word 0x53 | 10 << 7 | rm << 12 | 11 << 15 | \rs2 << 20 | f7 << 25
  .set rm, rm + 1
  .endr
  .set f7, f7 + 1
  .endr
  .endm
  OPFP 0
  OPFP 1
  OPFP 2
  OPFP 3
  OPFP 4
  OPFP 5
  OPFP 31

  # Fused operations, loads and stores: all formats and widths
  .set rm, 0
  .rept 8
  .set fmt, 0
  .rept 4
  .word 0x43 | 10 << 7 | rm << 12 | 11 << 15 | 12 << 20 | fmt << 25 | 13 << 27
  .word 0x47 | 10 << 7 | rm << 12 | 11 << 15 | 12 << 20 | fmt << 25 | 13 << 27
  .word 0x4b | 10 << 7 | rm << 12 | 11 << 15 | 12 << 20 | fmt << 25 | 13 << 27
  .word 0x4f | 10 << 7 | rm << 12 | 11 << 15 | 12 << 20 | fmt << 25 | 13 << 27
  .set fmt, fmt + 1
  .endr
  .word 0x07 | 10 << 7 | rm << 12 | 11 << 15
  .word 0x27 | rm << 12 | 11 << 15 | 12 << 20
  .set rm, rm + 1
  .endr

  la t0, trap_vector
  csrw mtvec, t0
  j pass
  TEST_PASSFAIL

  .align 2
handler:
  csrr s6, mcause
  csrr s7, mtval
  csrr s8, mepc
  addi s8, s8, 4
  csrw mepc, s8
  mret
RVTEST_CODE_END

  .data
RVTEST_DATA_BEGIN
  TEST_DATA
  .align 4
tdat: .dword 0x4000000000000000, 0
RVTEST_DATA_END
