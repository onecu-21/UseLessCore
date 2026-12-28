# Floating-point state: what makes mstatus.FS dirty, what is illegal without it,
# the rounding mode in frm, flags of instructions on a wrong path, and boxing.
#include "riscv_test.h"
#include "test_macros.h"

#define FS        0x6000
#define FS_INIT   0x2000

RVTEST_RV64M
RVTEST_CODE_BEGIN
  la t0, handler
  csrw mtvec, t0
  li TESTNUM, 2
  li t0, FS
  csrs mstatus, t0
  li t0, 0x7ff8000000000000             # quiet NaN
  fmv.d.x f1, t0
  li t0, 0x7ff0000000000001             # signaling NaN
  fmv.d.x f2, t0
  li t0, 0x3ff0000000000000
  fmv.d.x f3, t0
  li t0, 0x4008000000000000
  fmv.d.x f4, t0
  fmv.d.x f5, x0
  la s0, tdat
  li s2, 5

# FS and the flags after an instruction, with FS = Initial before it
#define STATE(...)                                             \
  li t0, FS;                                                   \
  csrc mstatus, t0;                                            \
  li t0, FS_INIT;                                              \
  csrs mstatus, t0;                                            \
  __VA_ARGS__;                                                 \
  csrr a1, sstatus;                                            \
  csrr a2, fflags;                                             \
  csrr a3, fcsr
# The same behind a slow instruction, so that both complete together
#define STATE2(...) STATE(div a4, s0, s2; __VA_ARGS__)
# The same without floating-point state; most of them trap.
#define OFF(...)                                               \
  li t0, FS;                                                   \
  csrc mstatus, t0;                                            \
  __VA_ARGS__;                                                 \
  csrr a1, sstatus

  # Loaded values as each operand of the next instruction
  .irp n, 0, 1, 2
  fld f6, 8*\n(s0)
  fmadd.d f7, f6, f3, f4
  fmv.d.x f6, x0
  fld f6, 8*\n(s0)
  fmadd.d f8, f3, f6, f4
  fmv.d.x f6, x0
  fld f6, 8*\n(s0)
  fmadd.d f9, f3, f4, f6
  fmv.d.x f6, x0
  .endr

  csrw fcsr, x0
#define EACH(H)                                                \
  H(nop);                                                      \
  H(fadd.d f6, f3, f4);                                        \
  H(flt.d a0, f3, f4);                                         \
  H(flt.d a0, f1, f4);                                         \
  H(csrw fflags, x0);                                          \
  H(feq.d a0, f1, f4);                                         \
  H(feq.d a0, f2, f4);                                         \
  H(feq.d a0, f2, f4);                                         \
  H(fclass.d a0, f2);                                          \
  H(fmv.x.d a0, f2);                                           \
  H(fcvt.w.d a0, f3);                                          \
  H(fcvt.w.d a0, f1);                                          \
  H(fcvt.w.d x0, f1);                                          \
  H(fdiv.d f6, f3, f5);                                        \
  H(fsqrt.d f0, f4);                                           \
  H(fmin.d f6, f2, f3);                                        \
  H(fsgnj.d f6, f2, f3);                                       \
  H(fmv.d.x f7, s2);                                           \
  H(fcvt.d.w f7, s2);                                          \
  H(fld f8, 0(s0));                                            \
  H(flw f8, 0(s0));                                            \
  H(fsd f3, 8(s0));                                            \
  H(fsw f3, 8(s0));                                            \
  H(csrr a0, fcsr);                                            \
  H(csrr a0, frm);                                             \
  H(csrrsi a0, fflags, 0);                                     \
  H(csrrsi a0, fflags, 2);                                     \
  H(csrwi frm, 3);                                             \
  H(fadd.d f6, f3, f4, dyn);                                   \
  H(csrwi frm, 5);                                             \
  H(fadd.d f6, f3, f4, dyn);                                   \
  H(fadd.d f6, f3, f4, rtz);                                   \
  H(fmin.d f6, f2, f3);                                        \
  H(csrwi frm, 7);                                             \
  H(fsqrt.d f6, f4, dyn);                                      \
  H(csrwi frm, 0)
  EACH(STATE)
  EACH(STATE2)
  EACH(OFF)
  li t0, FS_INIT
  csrs mstatus, t0
  # Compressed ones trap with their own encoding.
  li t0, FS
  csrc mstatus, t0
  .option push
  .option rvc
  .align 2
  c.fld f8, 0(s0)
  c.nop
  c.fsd f8, 8(s0)
  c.nop
  .option pop
  csrs mstatus, t0

  # infinity - infinity is invalid, but not if a NaN is involved, unless
  # it is a signaling one or the product is infinity * 0
  li t0, 0x7ff0000000000000
  fmv.d.x f26, t0
  fneg.d f27, f26
  .macro INVALID a, b, c
  csrwi fflags, 0
  fmadd.d f6, \a, \b, \c
  csrr a1, fflags
  fmsub.d f6, \a, \b, \c
  csrr a1, fflags
  .endm
  INVALID f26, f3, f27
  INVALID f26, f3, f26
  INVALID f1, f26, f27
  INVALID f1, f26, f26
  INVALID f26, f1, f27
  INVALID f26, f1, f26
  INVALID f26, f2, f27
  INVALID f26, f5, f27
  INVALID f5, f26, f1
  INVALID f3, f26, f1

  # Each rounding mode from frm, with a result that differs between them
  li t0, 0x3ca0000000000001
  fmv.d.x f9, t0
  fneg.d f10, f3
  li s3, 0
1:
  csrw frm, s3
  fadd.d f11, f3, f9
  fsub.d f12, f10, f9
  fdiv.d f13, f3, f4
  fcvt.w.d a0, f13
  fmadd.d f14, f13, f4, f10
  csrr a1, fcsr
  addi s3, s3, 1
  li t0, 5
  bne s3, t0, 1b
  csrwi frm, 0

  # A branch depends on a slow division; the code behind it raises flags but is
  # never executed. Both directions are predicted wrongly at some time.
  li s3, 20
  csrwi fflags, 0
1:
  fdiv.d f6, f3, f4
  andi t1, s3, 5
  fcvt.d.w f7, t1
  fmul.d f6, f6, f7
  feq.d a0, f6, f5
  bnez a0, 2f
  fdiv.d f15, f3, f5
  fadd.d f15, f2, f2
2:
  csrrwi a1, fflags, 0
  addi s3, s3, -1
  bnez s3, 1b

  # The same with a slow division on both sides of a branch, so that a wrong
  # prediction always leaves one running. The adds in front of the branch move
  # the moment of the flush across all steps of the division. A result that
  # arrives after all would hit one of the registers written behind the branch.
  li s3, 320
  li s4, 0xace1
  li s7, 1
  fcvt.d.w f24, s2
1:
  andi t0, s4, 1
  srli s4, s4, 1
  beqz t0, 2f
  li t1, 0xb400
  xor s4, s4, t1
2:
  andi t1, s4, 1
  div t2, t1, s7
  div t2, t2, s7
  andi t0, s3, 31
  slli t0, t0, 2
  la t1, 3f
  add t1, t1, t0
  jr t1
  .option push
  .option norvc
3:
  .rept 32
  add t2, t2, x0
  .endr
  .option pop
  bnez t2, 4f
  fdiv.d f25, f24, f4
  .set i, 0
  .rept 12
  addi a0, s3, i
  addi a1, a0, 1
  addi a2, a1, 1
  addi a3, a2, 1
  .set i, i + 1
  .endr
  j 5f
4:
  fsqrt.d f25, f24
  .set i, 100
  .rept 12
  addi a3, s3, i
  addi a2, a3, 1
  addi a1, a2, 1
  addi a0, a1, 1
  .set i, i + 1
  .endr
5:
  add a0, a0, a1
  add a0, a0, a2
  add a0, a0, a3
  addi s3, s3, -1
  bnez s3, 1b

  # Single precision in a register that is not boxed is a NaN,
  li t0, 0x3f800000
  fmv.d.x f16, t0
  fadd.s f17, f16, f16
  fmv.x.w a0, f16                       # except for moves
  fsw f16, 16(s0)
  lw a0, 16(s0)
  fsgnj.s f17, f16, f16
  fclass.s a0, f16
  fcvt.d.s f17, f16
  flw f17, 16(s0)                       # and loads box it.
  fsd f17, 24(s0)
  ld a0, 24(s0)
  fmv.x.d a0, f17

  # Store to load forwarding between the register files
  fsd f4, 32(s0)
  ld a0, 32(s0)
  sd a0, 40(s0)
  fld f18, 40(s0)
  fsw f18, 40(s0)
  flw f18, 40(s0)
  lwu a0, 40(s0)
  fmv.x.d a0, f18

  # More instructions in flight than physical registers
  .rept 6
  .set i, 0
  .rept 8
  fdiv.d f20, f4, f3
  fadd.d f21, f20, f3
  fcvt.l.d a0, f21
  fmadd.d f22, f21, f20, f20
  add a1, a0, a0
  fcvt.d.l f23, a1
  .endr
  .endr
  fmv.x.d a0, f22
  fmv.x.d a0, f23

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
tdat: .dword 0x4000000000000000, 0, 0, 0, 0, 0, 0, 0
RVTEST_DATA_END
