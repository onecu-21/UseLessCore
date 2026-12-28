# Loads and stores that miss the data cache all the time: 24 pages compete for
# the same few sets, so lines are fetched and replaced while other accesses to
# them, or to their set, are on the way. Addresses come from a random number
# generator. The comparison with Spike checks every loaded value.
#include "riscv_test.h"
#include "test_macros.h"

#define ROUNDS 1200
#define PAGES  24
#define CLINT  0x02000000

# reg = a random address: page, one of 4 lines in it, and a word in the line
#define ADDRESS(reg, shift)                                    \
  srli reg, s0, shift; andi t0, reg, 0xff; remu t0, t0, s3;    \
  slli t0, t0, 12; andi reg, reg, 0xf8; add reg, reg, t0; add reg, reg, s1
#define NEXT                                                   \
  slli t0, s0, 13; xor s0, s0, t0; srli t0, s0, 7; xor s0, s0, t0; \
  slli t0, s0, 17; xor s0, s0, t0

RVTEST_RV64M
RVTEST_CODE_BEGIN
  li s0, 0x2545f4914f6cdd1d
  la s1, pages
  li s3, PAGES
  li s4, ROUNDS
  li s5, CLINT
1:
  NEXT
  ADDRESS(a0, 0)
  ADDRESS(a1, 11)
  ADDRESS(a2, 22)
  ADDRESS(a3, 33)
  ADDRESS(a4, 44)
  # Independent accesses, several misses at once
  ld a5, 0(a0)
  ld a6, 0(a1)
  sd s0, 0(a2)
  ld a7, 0(a3)
  sw s4, 4(a0)
  ld s6, 0(a4)
  lbu s7, 5(a0)
  sb s0, 3(a1)
  ld s8, 0(a1)
  sh s4, 0x100(a3)
  ld s9, 0x100(a4)
  lw s10, 0x104(a3)
  ld s11, 0x100(a3)
  # A branch on loaded data; on the wrong way loads miss too.
  andi t0, a7, 1
  bnez t0, 2f
  ld t1, 0x200(a0)
  sd a5, 0x200(a1)
  j 3f
2:
  ld t1, 0x200(a2)
  sd a6, 0x200(a0)
3:
  ld t2, 0x200(a1)
  # The next address depends on a load.
  andi t3, a5, 0xf8
  add t3, t3, a4
  ld t4, 0(t3)
  sd t4, 0(a3)
  # Every 8th round: across two lines, atomics, and a device
  andi t0, s4, 7
  bnez t0, 4f
  andi t5, a0, -64
  ld t6, 61(t5)
  sd s0, 59(t5)
  ld t6, 58(t5)
  amoadd.d t6, s0, (a2)
  ld t6, 0(a2)
  lr.d t6, (a1)
  sc.d t5, s0, (a1)
  lw t6, 0(s5)
  sd s0, 0(a4)
  lw t6, 0(s5)
  ld t6, 0(a1)
4:
  addi s4, s4, -1
  bnez s4, 1b
  li TESTNUM, 1
  RVTEST_PASS
RVTEST_CODE_END

  .data
RVTEST_DATA_BEGIN
  TEST_DATA
RVTEST_DATA_END
  .align 12
pages:
  .set i, 0
  .rept PAGES * 512
  .dword 0x9e3779b97f4a7c15 * (i + 1)
  .set i, i + 1
  .endr
  .skip 4096
