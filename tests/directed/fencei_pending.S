# FENCE.I must wait for older stores that have not reached memory yet. A
# wrong-path load that misses keeps the data cache busy, so in an out-of-order
# core the store is still queued when the FENCE.I executes. The code from the
# first load on fits in one cache line, and the wrong path stays in it, so that
# instruction fetch does not delay the FENCE.I.
#include "riscv_test.h"
#include "test_macros.h"

RVTEST_RV64M
RVTEST_CODE_BEGIN
  la s0, cold

  # Every round uses new cache lines and a branch that was never seen before.
#define ROUND(testnum, delay)         \
  li TESTNUM, testnum;                \
  la t0, 1f;                          \
  lw t1, new_instr;                   \
  li a0, 0;                           \
  fence.i;                            \
  .align 6;                           \
  ld t3, 0(s0);          /* miss */   \
  sw t1, 0(t0);                       \
  .rept delay; addi t3, t3, 0; .endr; \
  beqz t3, 2f;           /* taken */  \
  ld t4, 64(s0);         /* wrong path, miss */ \
  ld t5, 128(s0);                     \
3:j 3b;                               \
2:fence.i;                            \
1:addi a0, a0, 1;                     \
  addi s0, s0, 192;                   \
  li t2, 2;                           \
  bne a0, t2, fail

  ROUND(2, 0)
  ROUND(3, 1)
  ROUND(4, 2)
  ROUND(5, 3)
  ROUND(6, 4)
  ROUND(7, 6)
  ROUND(8, 8)

  TEST_PASSFAIL
RVTEST_CODE_END

  .align 2
new_instr:
  addi a0, a0, 2

  .data
RVTEST_DATA_BEGIN
  TEST_DATA
  .align 6
cold: .zero 2048
RVTEST_DATA_END
