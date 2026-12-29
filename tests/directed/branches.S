# Many branches in flight: a slow divide holds back commit while branches come
# in pairs, more of them than the P-core has checkpoints. Then branches on the
# wrong path of an older one, with both resolved at nearly the same time.
#include "riscv_test.h"

RVTEST_RV64U
RVTEST_CODE_BEGIN
  li s0, 0
  li s1, 20
  li s2, 0
1:
  # An odd number of branches first, so that a pair meets the last free place
  .macro crowd first
  li t0, 0x7fffffffffffff
  li t1, 3
  div t2, t0, t1
  div t2, t2, t1
  # The instructions after it keep it from being dispatched with another branch.
  .rept \first
  bnez zero, fail
  .rept 7
  addi s2, s2, 1
  .endr
  .endr
  addi s2, s2, 1
  .rept 24
  bnez zero, fail
  bltz zero, fail
  .endr
  add s2, s2, t2
  .endm
  crowd 0
  crowd 1
  crowd 2
  crowd 3

  # Direction depends on bits that change every round; the second branch of each
  # pair is on the path that is only right for one outcome of the first.
  li a1, 0x9e3779b97f4a7c15
  mul a0, s1, a1
  srli a2, a0, 32
  .macro pair bit
  srli a3, a2, \bit
  andi a4, a3, 1
  andi a5, a3, 2
  beqz a4, 2f
  beqz a5, 3f
  addi s2, s2, 5
  j 4f
2:
  bnez a5, 3f
  addi s2, s2, 7
  j 4f
3:
  xor s2, s2, a3
  slli s2, s2, 1
4:
  .endm
  .irp bit, 0, 2, 4, 6, 8, 10, 12, 14, 16, 18, 20, 22, 24, 26, 28
  pair \bit
  .endr
  addi s1, s1, -1
  beqz s1, 5f
  j 1b
5:
  RVTEST_PASS
fail:
  RVTEST_FAIL
RVTEST_CODE_END

  .data
RVTEST_DATA_BEGIN
RVTEST_DATA_END
