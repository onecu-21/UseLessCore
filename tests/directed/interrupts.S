# Timer and software interrupts from the CLINT, WFI, and device accesses. The
# test checks itself: its timing is not comparable with Spike.
#include "riscv_test.h"
#include "test_macros.h"

#define CLINT    0x02000000
#define MTIMECMP 0x4000
#define MTIME    0xbff8
#define INTR(n)  ((1 << 63) + (n))

# s0 CLINT, s1 trap count, s2 mcause, s3 mepc, s4 mtval,
# s5 where to continue after an exception (in M mode)
#define EXPECT(testnum, reg, value)                            \
  li TESTNUM, testnum; li t6, value; bne reg, t6, fail
#define EXPECT_PC(testnum, reg, label)                         \
  li TESTNUM, testnum; la t6, label; bne reg, t6, fail
#define FAULT(testnum, cause, tval, ...)                       \
  la s5, 8f; li s2, 0; li s4, -1;                              \
7:__VA_ARGS__;                                                 \
8:EXPECT(testnum, s2, cause);                                  \
  li t6, tval; bne s4, t6, fail;                               \
  EXPECT_PC(testnum, s3, 7b)
#define TIMER(delta)                                           \
  li t0, MTIME; add t0, t0, s0; ld t0, 0(t0);                  \
  addi t0, t0, delta; li t1, MTIMECMP; add t1, t1, s0; sd t0, 0(t1)
#define ENTER(mode, label)                                     \
  li t0, MSTATUS_MPP | MSTATUS_MIE | MSTATUS_MPIE; csrc mstatus, t0; \
  li t0, (mode) << 11; csrs mstatus, t0;                       \
  la t0, label; csrw mepc, t0; mret

RVTEST_RV64M
RVTEST_CODE_BEGIN
  li s0, CLINT
  li s1, 0
  la t0, handler
  csrw mtvec, t0
  li t0, -1
  csrw pmpaddr0, t0
  li t0, 0x1f
  csrw pmpcfg0, t0
  csrwi mideleg, 0
  csrw medeleg, zero

  # Software interrupt: visible in mip, readable, taken once enabled
  li t0, 1
  sw t0, 0(s0)
  lw t1, 0(s0)
  EXPECT(2, t1, 1)
  ld t1, 0(s0)
  EXPECT(3, t1, 1)
  li t2, 100
1:
  csrr t1, mip
  andi t1, t1, MIP_MSIP
  bnez t1, 2f
  addi t2, t2, -1
  bnez t2, 1b
2:
  EXPECT(4, t1, MIP_MSIP)
  EXPECT(5, s1, 0)
  csrwi mie, MIP_MSIP
  EXPECT(6, s1, 0)
  csrsi mstatus, MSTATUS_MIE
after_msi:
  EXPECT(7, s1, 1)
  EXPECT(8, s2, INTR(IRQ_M_SOFT))
  EXPECT_PC(9, s3, after_msi)
  EXPECT(10, s4, 0)

  # WFI with interrupts off: sleeps until the timer fires, takes no trap
  csrci mstatus, MSTATUS_MIE
  li t0, MIP_MTIP
  csrw mie, t0
  csrr s6, mcycle
  TIMER(300)
  wfi
  csrr s7, mcycle
  csrr t1, mip
  EXPECT(11, t1, MIP_MTIP)
  EXPECT(12, s1, 1)
  sub s7, s7, s6
  li TESTNUM, 13
  li t0, 300
  bltu s7, t0, fail
  li t0, 500
  bgtu s7, t0, fail
  csrsi mstatus, MSTATUS_MIE
after_mti:
  EXPECT(14, s1, 2)
  EXPECT(15, s2, INTR(IRQ_M_TIMER))
  EXPECT_PC(16, s3, after_mti)

  # WFI with interrupts on: the handler returns behind it
  TIMER(200)
  wfi
after_wfi:
  EXPECT(17, s1, 3)
  EXPECT_PC(18, s3, after_wfi)

  # Timer interrupts in the middle of loads, stores, branches, AMOs, divides
  # and device reads must not lose or repeat anything.
  li s8, 0
  li s9, 0
  li s10, 400
  la a0, tdat
  sd zero, 0(a0)
  sd zero, 8(a0)
  li a4, 1
  li a5, MTIME
  add a5, a5, s0
  ld a6, 0(a5)
  la s11, 5f               # The handler sets the timer again while s11 != 0.
  TIMER(50)
1:
  ld t2, 0(a0)
  addi t2, t2, 3
  sd t2, 0(a0)
  addi t3, a0, 8
  amoadd.d t2, a4, (t3)
  bne t2, s8, 4f
  addi s8, s8, 1
  ld a7, 0(a5)
  bltu a7, a6, 4f          # Time never runs backwards.
  mv a6, a7
  andi t2, s8, 5
  beqz t2, 2f
  addi s9, s9, 2
2:
  divu t2, s10, a4
  addi s10, t2, -1
  bnez s10, 1b
  j 5f
4:
  li TESTNUM, 19
  j fail
5:
  li s11, 0
  csrci mstatus, MSTATUS_MIE
  ld t2, 0(a0)
  EXPECT(20, t2, 1200)
  ld t2, 8(a0)
  EXPECT(21, t2, 400)
  EXPECT(22, s9, 600)
  li TESTNUM, 23
  li t0, 20
  bltu s1, t0, fail

  # The registers are writable in halves.
  li t1, MTIMECMP
  add t1, t1, s0
  li t0, 0x123
  sw t0, 4(t1)
  li t0, 0x456
  sw t0, 0(t1)
  ld t2, 0(t1)
  EXPECT(24, t2, 0x12300000456)
  li t0, -1
  sd t0, 0(t1)

  # Device registers take aligned loads and stores only.
  FAULT(25, CAUSE_LOAD_ACCESS, CLINT + 1, lw t2, 1(s0))
  FAULT(26, CAUSE_STORE_ACCESS, CLINT + 4, sd t2, 4(s0))
  FAULT(27, CAUSE_STORE_ACCESS, CLINT, amoadd.w t2, t2, (s0))
  FAULT(28, CAUSE_LOAD_ACCESS, CLINT, lr.w t2, (s0))
  FAULT(29, CAUSE_LOAD_ACCESS, CLINT - 8, ld t2, -8(s0))
  li s6, CLINT + 0x10000
  FAULT(30, CAUSE_STORE_ACCESS, CLINT + 0x10000, sb t2, 0(s6))
  la s5, 1f
  jr s0
1:
  EXPECT(31, s2, CAUSE_FETCH_ACCESS)
  EXPECT(32, s4, CLINT)
  EXPECT(33, s3, CLINT)

  # S mode: M interrupts are taken although mstatus.MIE is off, and WFI wakes.
  li s1, 0
  TIMER(200)
  la s5, 2f
  ENTER(1, 1f)
1:
  wfi
s_wfi:
  ecall
2:
  EXPECT(34, s1, 2)
  EXPECT(35, s2, CAUSE_SUPERVISOR_ECALL)
  EXPECT_PC(36, s3, s_wfi)

  # With TW set, WFI in S mode is illegal.
  li t0, MSTATUS_TW
  csrs mstatus, t0
  la s5, 2f
  ENTER(1, 1f)
1:
  wfi
2:
  EXPECT(37, s2, CAUSE_ILLEGAL_INSTRUCTION)
  EXPECT(38, s4, 0x10500073)
  li t0, MSTATUS_TW
  csrc mstatus, t0

  # U mode: a loop without system instructions is interrupted.
  li s1, 0
  la s5, 2f
  TIMER(200)
  ENTER(0, 1f)
1:
  beqz s1, 1b
  ecall
2:
  EXPECT(39, s2, CAUSE_USER_ECALL)
  EXPECT(40, s1, 2)

  # The handler clears the interrupt with a store that waits behind many others.
  # MRET must wait for it, or the same interrupt is taken again.
  li s1, 0
  li t0, MIP_MSIP
  csrw mie, t0
  la s11, tdat
  li t0, 1
  csrsi mstatus, MSTATUS_MIE
  sw t0, 0(s0)
  li t0, 200
1:
  addi t0, t0, -1
  bnez t0, 1b
  li s11, 0
  EXPECT(44, s1, 1)

  # Both pending at once: the software interrupt comes first.
  csrci mstatus, MSTATUS_MIE
  li s1, 0
  li t0, 1
  sw t0, 0(s0)
  li t0, MIP_MTIP | MIP_MSIP
  csrw mie, t0
  TIMER(0)
  lw t0, 0(s0)
  li s6, 0
  csrsi mstatus, MSTATUS_MIE
  EXPECT(41, s1, 2)
  EXPECT(42, s2, INTR(IRQ_M_TIMER))
  EXPECT(43, s6, INTR(IRQ_M_SOFT))
  csrci mstatus, MSTATUS_MIE
  TEST_PASSFAIL

  .align 2
handler:
  addi s1, s1, 1
  mv s6, s2
  csrr s2, mcause
  csrr s3, mepc
  csrr s4, mtval
  bgez s2, 3f
  andi t5, s2, 0xf
  li t4, IRQ_M_SOFT
  bne t5, t4, 1f
  beqz s11, 4f
  .set i, 0
  .rept 14             # each one needs two writes
  sd zero, 68 + 8 * i(s11)
  .set i, i + 1
  .endr
4:
  sw zero, 0(s0)
  mret
1:
  li t4, MTIMECMP
  add t4, t4, s0
  li t5, -1
  beqz s11, 2f
  li t5, MTIME
  add t5, t5, s0
  ld t5, 0(t5)
  addi t5, t5, 97
2:
  sd t5, 0(t4)
  mret
3:
  li t4, CAUSE_MACHINE_ECALL  # the end of the test
  beq s2, t4, trap_vector
  csrw mepc, s5
  li t4, MSTATUS_MPP
  csrs mstatus, t4
  mret
RVTEST_CODE_END

  .data
RVTEST_DATA_BEGIN
  TEST_DATA
  .align 3
tdat:
  .fill 128, 8, 0
RVTEST_DATA_END
