# Sv39 cases that random programs do not reach: page tables out of reach, code
# that changes its own mapping, and faults in one half of an access. All results
# end up in registers, and the comparison with Spike checks them.
#include "riscv_test.h"
#include "test_macros.h"

#define ALL       (PTE_V | PTE_R | PTE_W | PTE_X | PTE_A | PTE_D)
#define CODE_VA   0x5000
#define SATP(reg, root) \
  la reg, root; srli reg, reg, 12; li t0, SATP_MODE_SV39 << 60; or reg, reg, t0
# table[index] = the page at `label` with these flags
#define PTE(table, index, label, flags)                        \
  li t0, MSTATUS_MPRV; csrc mstatus, t0;                       \
  la t0, label; srli t0, t0, 2; li t1, flags; or t0, t0, t1;   \
  la t1, table + 8 * (index); sd t0, 0(t1)
# The same for a page where there is no memory
#define PTE_NOWHERE(table, index)                              \
  li t0, MSTATUS_MPRV; csrc mstatus, t0;                       \
  li t0, 0x50000000 >> 2 | ALL; la t1, table + 8 * (index); sd t0, 0(t1)
# Run a load or store with the mapping and the rights of S mode.
#define ACCESS(...)                                            \
  li t0, MSTATUS_MPP; csrc mstatus, t0;                        \
  li t0, MSTATUS_MPRV | (PRV_S << 11); csrs mstatus, t0; __VA_ARGS__
# Jump to an address in S mode; the next trap leads back here.
#define ENTER_S(reg)                                           \
  la s5, 9f; li t0, MSTATUS_MPP | MSTATUS_MPRV; csrc mstatus, t0; \
  li t0, PRV_S << 11; csrs mstatus, t0; csrw mepc, reg; mret; 9:
# Loads and stores across the border between pages 1 and 2
#define CROSS                                                  \
  li a0, 0x2000;                                               \
  ACCESS(ld a1, -3(a0)); ACCESS(lw a1, -1(a0)); ACCESS(lh a1, -1(a0)); \
  ACCESS(sd a0, -5(a0)); ACCESS(sh a0, -1(a0)); ACCESS(ld a1, -8(a0)); \
  ACCESS(ld a1, 0(a0))

#define RACES     32

RVTEST_RV64M
RVTEST_CODE_BEGIN
  la t0, handler
  csrw mtvec, t0
  csrw medeleg, zero
  li s5, 0
  li t0, -1
  csrw pmpaddr1, t0
  li t0, (PMP_NAPOT | PMP_R | PMP_W | PMP_X) << 8
  csrw pmpcfg0, t0

  # 1 GiB identity mapping, and 4 KiB pages at address 0
  li t0, 0x80000000 >> 2 | ALL
  la t1, root_a + 2 * 8
  sd t0, 0(t1)
  la t1, root_b + 2 * 8
  sd t0, 0(t1)
  PTE(root_a, 0, mid_a, PTE_V)
  PTE(root_b, 0, mid_b, PTE_V)
  PTE(mid_a, 0, leaf_a, PTE_V)
  PTE(mid_b, 0, leaf_b, PTE_V)
  PTE(leaf_a, 1, data_1, ALL)
  PTE(leaf_a, 2, data_2, ALL)
  PTE(leaf_a, 5, code_1, ALL)
  PTE(leaf_b, 5, code_2, ALL)

  # The root table is not in memory.
  li t0, SATP_MODE_SV39 << 60 | 0x50000
  csrw satp, t0
  li a0, 0x1000
  ACCESS(ld a1, 8(a0))
  ACCESS(sd a1, 8(a0))
  ACCESS(amoadd.d a1, a0, (a0))
  ENTER_S(a0)

  # PMP hides a table in the middle of the walk.
  SATP(t2, root_a)
  csrw satp, t2
  sfence.vma
  li a0, 0x1000
  ACCESS(ld a1, 8(a0))
  la t0, leaf_a
  srli t0, t0, 2
  ori t0, t0, 0x1ff
  csrw pmpaddr0, t0
  li t0, (PMP_NAPOT | PMP_R | PMP_W | PMP_X) << 8 | PMP_NAPOT
  csrw pmpcfg0, t0
  sfence.vma
  ACCESS(ld a1, 8(a0))
  ACCESS(sd a1, 8(a0))
  ENTER_S(a0)
  ACCESS(ld a1, 0(sp))
  li t0, (PMP_NAPOT | PMP_R | PMP_W | PMP_X) << 8
  csrw pmpcfg0, t0
  sfence.vma
  ACCESS(ld a1, 8(a0))

  # An access across two pages that are not neighbours in memory
  CROSS
  PTE(leaf_a, 2, data_2, ALL & ~PTE_D)
  sfence.vma
  CROSS
  PTE(leaf_a, 2, data_2, 0)
  sfence.vma
  CROSS
  PTE_NOWHERE(leaf_a, 2)
  sfence.vma
  CROSS
  PTE_NOWHERE(leaf_a, 1)                # the fault of the first page counts
  PTE(leaf_a, 2, data_2, 0)
  sfence.vma
  CROSS
  PTE(leaf_a, 1, data_1, ALL & ~PTE_A)
  sfence.vma
  CROSS
  PTE(leaf_a, 1, data_1, ALL)
  PTE(leaf_a, 2, data_2, ALL)
  sfence.vma
  # Loads behind a store that is still in the queue and covers the first bytes
  # of the second page
  li a0, 0x2000
  li a2, 0x0123456789abcdef
  ACCESS(sd a2, -5(a0))
  ld a1, 0(a0)
  sd a0, -3(a0)
  lbu a1, 0(a0)
  lwu a1, 1(a0)
  ld a1, -8(a0)
  # Both ends of the address space, where the second half is not canonical or
  # starts again at zero
  li a0, 0x4000000000
  ACCESS(ld a1, -4(a0))
  ACCESS(ld a1, 0(a0))
  li a0, 0
  ACCESS(ld a1, -4(a0))

  # The walker must see a table entry that waits behind many other stores.
  li a0, 0x2000
  la a2, data_2 + 64
  ACCESS(ld a1, 0(a0))
  li t2, 0x80000000 >> 2 | ALL
  la t1, root_a + 11 * 8                # one level only, for the fastest walk
  la a0, data_1
  li a3, (11 << 30) - 0x80000000
  add a0, a0, a3
  .set i, 0
  .rept 14
  sd zero, 4 + 8 * i(a2)
  .set i, i + 1
  .endr
  sd t2, 0(t1)
  sfence.vma
  ld a1, 0(a0)

  # Code in S mode that maps another page over itself. The instruction after
  # the fence has to come from the new page, and so for a new root table.
  la t2, code_2
  srli t2, t2, 2
  ori t2, t2, ALL
  la t1, leaf_a + 5 * 8
  li a4, 0
  li a0, CODE_VA
  ENTER_S(a0)
  mv a5, a4
  PTE(leaf_a, 5, code_1, ALL)
  sfence.vma
  li a4, 0
  SATP(t2, root_b)
  li a0, CODE_VA + 64
  ENTER_S(a0)
  mv a5, a4

  # 1 GiB pages: inside the memory, behind its end, and misaligned
  SATP(t2, root_a)
  csrw satp, t2
  li a0, MSTATUS_MPRV
  csrc mstatus, a0
  li t0, 0x80000000 >> 2 | ALL
  la t1, root_a
  sd t0, 4 * 8(t1)
  li t0, 0x80200000 >> 2 | ALL
  sd t0, 5 * 8(t1)
  # Pointers to a table must not have the A, D or U bit.
  la t0, mid_a
  srli t0, t0, 2
  addi t2, t0, PTE_V
  sd t2, 6 * 8(t1)
  addi t2, t0, PTE_V | PTE_A
  sd t2, 7 * 8(t1)
  addi t2, t0, PTE_V | PTE_D
  sd t2, 8 * 8(t1)
  addi t2, t0, PTE_V | PTE_U
  sd t2, 9 * 8(t1)
  # A pointer at the last level, to something that looks like a good entry
  PTE(leaf_a, 8, leaf_b, PTE_V)
  li t0, 0x80000000 >> 2 | ALL
  la t1, leaf_b + 8 * 8
  sd t0, 0(t1)
  sfence.vma
  la a0, data_1
  li a2, 0x80000000
  add a0, a0, a2
  ACCESS(ld a1, 0(a0))
  li a0, 0x100200000
  ACCESS(ld a1, 0(a0))
  li a0, 0x140000000
  ACCESS(ld a1, 0(a0))
  li a0, (6 << 30) + 0x1000
  ACCESS(ld a1, 0(a0))
  li a0, (7 << 30) + 0x1000
  ACCESS(ld a1, 0(a0))
  li a0, (8 << 30) + 0x1000
  ACCESS(ld a1, 0(a0))
  li a0, (9 << 30) + 0x1000
  ACCESS(ld a1, 0(a0))
  li a0, 0x8000
  ACCESS(ld a1, 0(a0))

  # A fence while the walker looks up the page that is fetched next. Code in
  # page 9 changes the mapping of page 10 and runs into it, with the fence at
  # different distances from the border.
  la s6, races
  li s7, RACES
  li s8, 0xa000 - 8
  PTE(leaf_b, 10, code_4, ALL)
1:
  PTE(leaf_a, 10, code_3, ALL)
  srli t0, s6, 2
  ori t0, t0, ALL
  sd t0, -8(t1)
  sfence.vma
  la t2, code_4
  srli t2, t2, 2
  ori t2, t2, ALL
  li a4, 0
  ENTER_S(s8)
  mv a5, a4
  li t0, 4096
  add s6, s6, t0
  addi s8, s8, -4
  addi s7, s7, -1
  bnez s7, 1b

  # The same with a new root table instead of a fence
  la s6, races_satp
  li s7, RACES
  li s8, 0xa000 - 4
  PTE(leaf_a, 10, code_3, ALL)
1:
  srli t2, s6, 2
  ori t2, t2, ALL
  la t1, leaf_a + 9 * 8
  sd t2, 0(t1)
  la t1, leaf_b + 9 * 8
  sd t2, 0(t1)
  SATP(t2, root_a)
  csrw satp, t2
  sfence.vma
  SATP(t2, root_b)
  li a4, 0
  ENTER_S(s8)
  mv a5, a4
  li t0, 4096
  add s6, s6, t0
  addi s8, s8, -4
  addi s7, s7, -1
  bnez s7, 1b

  # Fetch faults: not canonical, not mapped, not executable, out of memory
  SATP(t2, root_a)
  csrw satp, t2
  li a0, 0x4000001000
  ENTER_S(a0)
  li a0, 0x3000
  ENTER_S(a0)
  PTE(leaf_a, 5, code_1, ALL & ~PTE_X)
  PTE_NOWHERE(leaf_a, 6)
  sfence.vma
  li a0, CODE_VA
  ENTER_S(a0)
  li a0, 0x6000
  ENTER_S(a0)

  # S mode never executes pages of U mode, whatever SUM says.
  PTE(leaf_a, 6, code_1, ALL | PTE_U)
  sfence.vma
  li t0, MSTATUS_SUM
  csrs mstatus, t0
  ENTER_S(a0)
  li t0, MSTATUS_SUM
  csrc mstatus, t0

  # The same address becomes good after a fault, with a fence in between.
  PTE(leaf_a, 5, code_2, ALL)
  sfence.vma
  li a4, 0
  li a0, CODE_VA + 8
  ENTER_S(a0)
  mv a5, a4

  # satp ignores modes that do not exist, and keeps the ASID.
  csrr a1, satp
  li t0, 3 << 60 | 0x1234
  csrw satp, t0
  csrr a1, satp
  li t0, SATP_MODE_SV39 << 60 | 0xabcd << 44 | 0x80000
  csrw satp, t0
  csrr a1, satp
  csrw satp, zero
  li t0, MSTATUS_MPRV
  csrc mstatus, t0
  la t0, trap_vector
  csrw mtvec, t0
  RVTEST_PASS

  # With s5 set, go there in M mode; otherwise skip the instruction.
  .align 2
handler:
  csrr s2, mcause
  csrr s3, mtval
  csrr s4, mepc
  li t6, MSTATUS_MPP
  csrs mstatus, t6
  beqz s5, 1f
  csrw mepc, s5
  li s5, 0
  mret
1:
  addi s4, s4, 4
  csrw mepc, s4
  mret
RVTEST_CODE_END

  .data
RVTEST_DATA_BEGIN
  TEST_DATA
  .align 12
root_a: .fill 512, 8, 0
root_b: .fill 512, 8, 0
mid_a:  .fill 512, 8, 0
mid_b:  .fill 512, 8, 0
leaf_a: .fill 512, 8, 0
leaf_b: .fill 512, 8, 0
data_2: .fill 512, 8, 0x1122334455667788
code_1:
  sd t2, 0(t1)
  sfence.vma
  li a4, 1
  ecall
  .align 6
  csrw satp, t2
  li a4, 3
  ecall
  .align 12
code_2:
  sd t2, 0(t1)
  sfence.vma
  li a4, 2
  ecall
  .align 6
  csrw satp, t2
  li a4, 4
  ecall
  .align 12
data_1: .fill 512, 8, 0x99aabbccddeeff00
code_3:
  li a4, 1
  ecall
  .align 12
code_4:
  li a4, 2
  ecall
  .align 12
races:
  .set i, 0
  .rept RACES
  .fill 1024 - 2 - i, 4, 0
  sd t2, 0(t1)
  sfence.vma
  .fill i, 4, 0x13                      # nop
  .set i, i + 1
  .endr
races_satp:
  .set i, 0
  .rept RACES
  .fill 1024 - 1 - i, 4, 0
  csrw satp, t2
  .fill i, 4, 0x13
  .set i, i + 1
  .endr
RVTEST_DATA_END
