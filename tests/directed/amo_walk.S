# An AMO, and right behind it a jump to a page that is not in the TLB: the page
# table walker reads memory while the AMO is on its way. The AMO still has to write
# its own word, and nothing else may change. With every small delay between the two.
#include "riscv_test.h"
#include "test_macros.h"

#define ALL       (PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D)
#define PTE(table, index, label, flags)                        \
  la t0, label; srli t0, t0, 2; li t1, flags; or t0, t0, t1;   \
  la t1, table + 8 * (index); sd t0, 0(t1)

# The code runs at its physical address in S mode. The page `far` has only this one
# instruction to come back.
.macro RACE op, delay, direct=0
  sfence.vma
  ld a4, 0(s0)          # the page of the data is in the TLB, that of `far` is not
  la t2, far
  la ra, 1f
  add s1, s1, s2
  .rept \delay
  addi t2, t2, 0
  .endr
  \op a5, s2, (s0)
  .if \direct
  j far                 # the E-core follows this one before the AMO is done
  .else
  jr t2
  .endif
1:
  bne a5, a4, bad
  ld a5, 0(s0)
  .ifc \op, amoadd.d
  bne a5, s1, bad
  .else
  bne a5, s2, bad
  mv s1, s2
  .endif
.endm

RVTEST_RV64S
RVTEST_CODE_BEGIN
  # Map 0x80000000 and the 2 MiB behind it: 4 KiB pages, so that each needs a walk.
  la t0, leaf
  li t1, (0x80000000 >> 2) | ALL
  li t2, 512
1:sd t1, 0(t0)
  addi t0, t0, 8
  addi t1, t1, 1024
  addi t2, t2, -1
  bnez t2, 1b
  PTE(root, 2, mid, PTE_V)
  PTE(mid, 0, leaf, PTE_V)
  la t1, root
  srli t1, t1, 12
  li t0, SATP_MODE_SV39 << 60
  or t0, t0, t1
  csrw satp, t0
  sfence.vma

  la s0, data
  li s1, 0
  li s2, 0x100000003
  li s4, 5
again:
  .set i, 0
  .rept 12
  li TESTNUM, 2
  RACE amoadd.d, i
  li TESTNUM, 3
  RACE amoswap.d, i
  RACE amoadd.d, i, 1
  .set i, i + 1
  .endr
  addi s4, s4, -1
  bnez s4, again

  # The tables are as they were.
  li TESTNUM, 4
  la t0, leaf
  li t1, (0x80000000 >> 2) | ALL
  li t2, 512
1:ld t3, 0(t0)
  bne t3, t1, bad
  addi t0, t0, 8
  addi t1, t1, 1024
  addi t2, t2, -1
  bnez t2, 1b
  j pass
bad:
  j fail

  .align 12
far:
  jr ra
  .align 12

  TEST_PASSFAIL
RVTEST_CODE_END

  .data
RVTEST_DATA_BEGIN
  .align 12
root:   .zero 4096
mid:    .zero 4096
leaf:   .zero 4096
data:   .zero 4096
RVTEST_DATA_END
