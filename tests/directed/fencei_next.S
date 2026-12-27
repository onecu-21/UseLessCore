# FENCE.I must refetch the instructions right after it. The official fence_i
# test jumps to the modified code, which hides a missing pipeline flush.
#include "riscv_test.h"
#include "test_macros.h"

RVTEST_RV64M
RVTEST_CODE_BEGIN

  # Each round patches a different distance after the FENCE.I.
#define PATCH(testnum, before)        \
  li TESTNUM, testnum;                \
  la t0, 1f;                          \
  lw t1, new_instr;                   \
  li a0, 0;                           \
  .rept 8; nop; .endr;                \
  sw t1, 0(t0);                       \
  fence.i;                            \
  .rept before; nop; .endr;           \
1:addi a0, a0, 1;                     \
  li t2, 2;                           \
  bne a0, t2, fail

  PATCH(2, 0)
  PATCH(3, 1)
  PATCH(4, 2)
  PATCH(5, 3)
  PATCH(6, 5)

  TEST_PASSFAIL
RVTEST_CODE_END

  .align 2
new_instr:
  addi a0, a0, 2

  .data
RVTEST_DATA_BEGIN
  TEST_DATA
RVTEST_DATA_END
