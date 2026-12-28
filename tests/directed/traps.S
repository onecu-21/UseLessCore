# Precise exceptions: cause, tval and epc must be right, the trapping
# instruction must not write its register, and nothing after it may execute.
#include "riscv_test.h"
#include "test_macros.h"

RVTEST_RV64M
RVTEST_CODE_BEGIN

  # s9 must stay 0; s4 holds the expected mtval, set up before the macro.
#define TRAP(testnum, cause, ...)     \
  li TESTNUM, testnum;                \
  la s11, 1f;                         \
  la s10, 9f;                         \
  li s9, 0;                           \
  li s2, -1;                          \
9:__VA_ARGS__;                        \
  addi s9, s9, 1;                     \
  sd s11, scratch, s8;                \
  j fail;                             \
1:li t0, cause;                       \
  bne s2, t0, fail;                   \
  bne s3, s4, fail;                   \
  bne s5, s10, fail;                  \
  bnez s9, fail;                      \
  ld t0, scratch;                     \
  bnez t0, fail

  li s4, 0
  TRAP(2, CAUSE_ILLEGAL_INSTRUCTION, .word 0)
  li s4, 0xffffffff
  TRAP(3, CAUSE_ILLEGAL_INSTRUCTION, .word 0xffffffff)
  la s4, 9f
  TRAP(4, CAUSE_BREAKPOINT, ebreak)

  # Without compressed instructions, jump targets that are not 4-byte aligned
  # trap on the jump itself.
  csrci misa, 1 << ('c' - 'a')
  la s7, fail
  addi s4, s7, 2
  TRAP(5, CAUSE_MISALIGNED_FETCH, jalr s9, 2(s7))
  la s4, 9f + 6
  TRAP(6, CAUSE_MISALIGNED_FETCH, .word 0x00600cef)   # jal s9, .+6
  la s4, 9f + 6
  TRAP(7, CAUSE_MISALIGNED_FETCH, .word 0x00000363)   # beq x0, x0, .+6
  csrsi misa, 1 << ('c' - 'a')

  # No memory at this address.
  li s4, 0x40000000
  TRAP(8, CAUSE_LOAD_ACCESS, ld s9, 0(s4))
  TRAP(9, CAUSE_STORE_ACCESS, sd s4, 0(s4))
  li s7, 0x40000000
  addi s4, s7, 8
  TRAP(10, CAUSE_LOAD_ACCESS, lbu s9, 8(s7))

  # Unknown CSR, and a write to a read-only CSR.
  li s4, 0x5c002cf3
  TRAP(11, CAUSE_ILLEGAL_INSTRUCTION, .word 0x5c002cf3)  # csrr s9, 0x5c0
  li s4, 0xf14b1cf3
  TRAP(12, CAUSE_ILLEGAL_INSTRUCTION, .word 0xf14b1cf3)  # csrrw s9, mhartid, s6

  # MULHW does not exist.
  li s4, 0x036b1cbb
  TRAP(13, CAUSE_ILLEGAL_INSTRUCTION, .word 0x036b1cbb)

  # A not-taken branch to a misaligned target must not trap.
  li TESTNUM, 14
  li s2, -1
  .word 0x00001363                                       # bne x0, x0, .+6
  li t0, -1
  bne s2, t0, fail

  TEST_PASSFAIL

  .align 2
  .globl mtvec_handler
mtvec_handler:
  csrr s2, mcause
  csrr s3, mtval
  csrr s5, mepc
  csrw mepc, s11
  mret

RVTEST_CODE_END

  .data
RVTEST_DATA_BEGIN
  TEST_DATA
  .align 3
scratch: .dword 0
RVTEST_DATA_END
