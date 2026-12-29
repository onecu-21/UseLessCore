# Loads that run before the address of an older store is known. A divide makes
# the address late. The core remembers loads that were too early, so every case
# has many copies, each with its own address in the code.
#include "riscv_test.h"

RVTEST_RV64U
RVTEST_CODE_BEGIN
  li gp, 1
  la s0, buf
  li s1, 7
  li s2, 0
  li s3, 0x1122334455667788
  li s5, 3
round:
  # a0 = s0 + offset, late
  .macro late off
  li t0, 7 * (\off)
  div t0, t0, s1
  add a0, s0, t0
  .endm
  .macro mix reg
  slli t6, s2, 5
  add s2, s2, t6
  xor s2, s2, \reg
  .endm

  .macro cases o
  # Same bytes, whole and part, and a load that needs more than the store wrote
  late \o
  addi s3, s3, 0x71
  sd s3, 0(a0)
  ld a1, \o(s0)
  lbu a2, \o+5(s0)
  sd s2, 64(s0)
  mix a1
  mix a2
  late \o+2
  sh s2, 0(a0)
  ld a1, \o(s0)
  lw a2, \o+4(s0)
  mix a1
  mix a2
  # Two late stores to the same place: the younger one counts
  late \o
  sw s3, 0(a0)
  sw s2, 0(a0)
  lwu a1, \o(s0)
  mix a1
  # The store with the known address is younger than the late one
  late \o
  sd s3, 0(a0)
  sd s2, \o(s0)
  ld a1, \o(s0)
  mix a1
  # Stores across an 8-byte boundary: both halves
  late \o+5
  sd s3, 0(a0)
  lbu a1, \o+6(s0)
  lbu a2, \o+9(s0)
  ld a3, \o+8(s0)
  mix a1
  mix a2
  mix a3
  # Another place: nothing must change
  late \o+16
  sd s2, 0(a0)
  ld a1, \o(s0)
  ld a2, \o+16(s0)
  mix a1
  mix a2
  # Atomics between a late address and a load
  late \o
  amoadd.d a1, s3, (a0)
  ld a2, \o(s0)
  mix a1
  mix a2
  late \o
  amoswap.w a1, s2, (a0)
  lhu a2, \o+2(s0)
  mix a1
  mix a2
  # A branch that depends on an early load, with loads behind it
  late \o
  sd s2, 0(a0)
  ld a1, \o(s0)
  andi a2, a1, 1
  beqz a2, 1f
  ld a3, \o+8(s0)
  sd a3, \o+24(s0)
1:
  ld a4, \o+24(s0)
  mix a4
  # The branch is older than the late store and is resolved at about that time
  div t1, s2, s1
  andi t1, t1, 1
  late \o+8
  beqz t1, 2f
  sd s3, 0(a0)
2:
  ld a1, \o+8(s0)
  mix a1
  .endm

  .irp o, 0, 128, 256, 384, 512, 640, 768, 896
  cases \o
  .endr
  addi s5, s5, -1
  beqz s5, done
  j round
done:
  # The value from Spike and from both cores
  li t0, 0xfc772f4d59a7cea1
  bne s2, t0, fail
  RVTEST_PASS
fail:
  RVTEST_FAIL
RVTEST_CODE_END

  .data
  .align 12
buf:
  .zero 4096
RVTEST_DATA_BEGIN
RVTEST_DATA_END
