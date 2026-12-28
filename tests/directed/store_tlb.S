# A store whose address is not known yet because of a TLB miss, and a younger
# load that overlaps it and has its own address at once. The load has to wait.
# Both come with every small delay against each other, so that the load arrives
# before, together with, and right after the first try of the store.
#include "riscv_test.h"
#include "test_macros.h"

#define ALL       (PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D)
# table[index] = the page at `label` with these flags
#define PTE(table, index, label, flags)                        \
  la t0, label; srli t0, t0, 2; li t1, flags; or t0, t0, t1;   \
  la t1, table + 8 * (index); sd t0, 0(t1)

# Empty the TLB, touch the page at `touch`, then store at a0 + soff after some
# steps and load from a6 + loff after others. All addresses depend on the
# first load, so nothing starts before the TLB has that page.
.macro RACE touch, soff, loff, sdelay, ldelay
  add a5, a5, a4
  sfence.vma
  li t0, \touch
  ld t0, 0(t0)
  and t0, t0, zero
  add t1, a0, t0
  add t2, a6, t0
  .rept \sdelay
  addi t1, t1, 0
  .endr
  .rept \ldelay
  addi t2, t2, 0
  .endr
  sd a5, \soff(t1)
  lw a2, \loff(t2)
  ld a3, (\loff - 4)(t2)
  sext.w t0, a5
  bne a2, t0, bad
  srli a3, a3, 32
  sext.w a3, a3
  bne a3, t0, bad
.endm

.macro RACES touch, soff, loff
  .set i, 0
  .rept 7
  .set j, 0
  .rept 7
  RACE \touch, \soff, \loff, i, j
  .set j, j + 1
  .endr
  .set i, i + 1
  .endr
.endm

RVTEST_RV64M
RVTEST_CODE_BEGIN
  la t0, bad
  csrw mtvec, t0
  li TESTNUM, 1
  li t0, -1
  csrw pmpaddr0, t0
  li t0, PMP_NAPOT | PMP_R | PMP_W | PMP_X
  csrw pmpcfg0, t0
  PTE(root, 0, mid, PTE_V)
  PTE(mid, 0, leaf, PTE_V)
  PTE(leaf, 1, data_1, ALL)
  PTE(leaf, 2, data_2, ALL)
  PTE(leaf, 3, data_2, ALL)
  la t1, root
  srli t1, t1, 12
  li t0, SATP_MODE_SV39 << 60
  or t0, t0, t1
  csrw satp, t0
  li t0, MSTATUS_MPP
  csrc mstatus, t0
  li t0, MSTATUS_MPRV | (PRV_S << 11)
  csrs mstatus, t0
  li a4, 0x0123456789abcdef
  li a5, 0

  # The store crosses into a page that is not in the TLB, the load reads from
  # the first page only.
  li TESTNUM, 2
  li a0, 0x2000
  li a6, 0x2000
  RACES 0x1000, -4, -4
  # The load uses another name of the page.
  li TESTNUM, 3
  li a0, 0x2100
  li a6, 0x3100
  RACES 0x3000, 0, 0
  li t0, MSTATUS_MPRV
  csrc mstatus, t0
  la t0, trap_vector
  csrw mtvec, t0
  j pass
  # Translation has to be off before the result is reported.
  .align 2
bad:
  li t0, MSTATUS_MPRV
  csrc mstatus, t0
  la t0, trap_vector
  csrw mtvec, t0
  j fail

  TEST_PASSFAIL
RVTEST_CODE_END

  .data
RVTEST_DATA_BEGIN
  .align 12
root:   .zero 4096
mid:    .zero 4096
leaf:   .zero 4096
data_1: .zero 4096
data_2: .zero 4096
RVTEST_DATA_END
