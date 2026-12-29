# Many fetched blocks with one or two instructions each wait in front of a CSR
# access, which starts only when all before it is done. After the first rounds
# all jumps are predicted. Some indirect jumps change their target.
#include "riscv_test.h"

RVTEST_RV64M
RVTEST_CODE_BEGIN
  .option norvc                         # the places of the instructions matter
  li s0, 0
  li s1, 24
  li s2, 0x7fffffffffffff
  li s3, 3
round:
  div t0, s2, s3
  div t0, t0, s3
  add s0, s0, t0
  csrr t1, mscratch
  add s0, s0, t1
  j 1f
  # Only a jump in each block
  .align 6
  .rept 24
  .align 5
  .skip 12
1:
  j 1f
  .endr
  # With another instruction, at another place in each block
  .irp n, 0, 4, 8, 12, 16, 20, 24, 0, 4, 8, 12, 16, 20, 24, 0, 4
  .align 5
  .if \n
  .skip \n
  .endif
1:
  addi s0, s0, \n + 1
  j 1f
  .endr
  .align 5
1:
  # Pairs of indirect jumps: each goes to one of two places
  div t0, s2, s3
  csrr t1, mscratch
  .rept 6
  la t2, 1f
  andi t3, s0, 1
  slli t3, t3, 6
  add t2, t2, t3
  jr t2
  .align 6
1:
  addi s0, s0, 3
  j 2f
  .align 6
  addi s0, s0, 6
  j 2f
  .align 5
2:
  srli t4, s0, 3
  add s0, s0, t4
  .endr
  # An indirect jump to its own block, or on at once. When the wrong one is
  # predicted, the jump right before it still went to the right one.
  .irp n, 0, 1, 2, 3, 0, 1, 2, 3
  la t5, 1f
  la t6, 2f
  srli t4, s0, \n
  andi t4, t4, 1
  neg t4, t4
  xor t6, t6, t5
  and t4, t4, t6
  xor t2, t5, t4                        # the one or the other
  .rept \n
  addi s0, s0, 1
  .endr
  j 1f
  .align 5
1:
  xor t2, t2, t6
  jr t2
  .align 5
2:
  addi s0, s0, 5
  .endr
  csrw mscratch, s0
  addi s1, s1, -1
  beqz s1, 1f
  j round
1:
  RVTEST_PASS
RVTEST_CODE_END

  .data
RVTEST_DATA_BEGIN
RVTEST_DATA_END
