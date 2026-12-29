# Fills the store queue and the load queue behind a slow divide, with every
# number of instructions before, so that the last free places are taken by full
# and by partly filled groups. Branches are resolved long before they commit.
#include "riscv_test.h"

RVTEST_RV64U
RVTEST_CODE_BEGIN
  la s0, buf
  li s1, 0x7fffffffffffff
  li s2, 3
  li s3, 0
  li s5, 2
round:
  .irp n, 0, 1, 2, 3, 4, 5, 6, 7
  div t0, s1, s2
  div t0, t0, s2
  div t0, t0, s2
  .rept \n
  addi s3, s3, 1
  .endr
  .irp k, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47
  sd s3, 8*\k(s0)
  .endr
  add s3, s3, t0
  div t0, s1, s2
  div t0, t0, s2
  .irp k, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47
  ld t1, 8*\k(s0)
  .endr
  add s3, s3, t1
  # More branches than checkpoints, some of them wrong, behind another divide
  div t0, s1, s2
  div t0, t0, s2
  .irp k, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11
  srli t2, s3, \k
  andi t3, t2, 1
  beqz t3, 1f
  addi s3, s3, \k + 1
1:
  bnez zero, fail
  andi t3, t2, 4
  bnez t3, 1f
  xori s3, s3, 0x55
1:
  .endr
  add s3, s3, t0
  .endr
  addi s5, s5, -1
  beqz s5, 1f
  j round
1:
  RVTEST_PASS
fail:
  RVTEST_FAIL
RVTEST_CODE_END

  .data
  .align 6
buf:
  .zero 512
RVTEST_DATA_BEGIN
RVTEST_DATA_END
