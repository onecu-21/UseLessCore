# Physical memory protection and MPRV in cases that random programs rarely hit.
# Everything ends up in a register, and the comparison with Spike checks it.
#include "riscv_test.h"
#include "test_macros.h"

#define CFG(perm)      (PMP_NAPOT | (perm))
#define RW             (PMP_R | PMP_W)
#define PAGE(csr, addr) \
  la t0, addr; srli t0, t0, 2; ori t0, t0, 0x1ff; csrw csr, t0
#define GRAIN(csr, addr) \
  la t0, addr; srli t0, t0, 2; ori t0, t0, 0x7; csrw csr, t0
#define CFGS(a, b, c)  li t0, (a) | (b) << 8 | (c) << 16; csrw pmpcfg0, t0
# Loads and stores of every size across the border between two pages
#define CROSS(base)                                            \
  la a0, base + 4096;                                          \
  lw a1, -3(a0); ld a1, -1(a0); lh a1, -1(a0); ld a1, -8(a0);  \
  lw a1, 0(a0); sw a0, -1(a0); sd a0, -5(a0); sd a0, -8(a0); sb a0, 0(a0)

RVTEST_RV64M
RVTEST_CODE_BEGIN
  la t0, handler
  csrw mtvec, t0
  csrw medeleg, zero
  csrw pmpcfg0, zero
  csrw pmpcfg2, zero

  # From here on, loads and stores have the permissions of U mode.
  li t0, MSTATUS_MPP
  csrc mstatus, t0
  li t0, MSTATUS_MPRV
  csrs mstatus, t0
  CROSS(page0)                          # no entry matches
  PAGE(pmpaddr0, page0)
  PAGE(pmpaddr1, page1)
  CFGS(CFG(RW), 0, 0)                   # only the first page
  CROSS(page0)
  CFGS(0, CFG(RW), 0)                   # only the second page
  CROSS(page0)
  CFGS(CFG(RW), CFG(PMP_R), 0)          # second page read-only
  CROSS(page0)
  CFGS(CFG(RW), CFG(RW), 0)             # two entries, both fine
  CROSS(page0)
  # The start of the first page belongs to another entry. An access that only
  # crosses the end of the page does not touch it.
  GRAIN(pmpaddr0, page0)
  PAGE(pmpaddr1, page0)
  PAGE(pmpaddr2, page1)
  CFGS(CFG(0), CFG(RW), CFG(RW))
  CROSS(page0)

  # Two entries inside a page: an access may not touch both.
  GRAIN(pmpaddr0, page0 + 64)
  PAGE(pmpaddr1, page0)
  CFGS(CFG(RW), CFG(RW), 0)
  la a0, page0 + 64
  ld a1, -8(a0)
  ld a1, -4(a0)
  sd a1, -1(a0)
  ld a1, 0(a0)
  ld a1, 60(a0)

  # The lowest entry decides, also when it forbids more.
  CFGS(CFG(0), CFG(RW), 0)
  ld a1, 0(a0)
  sd a1, 0(a0)
  ld a1, -8(a0)
  CFGS(CFG(PMP_R), CFG(RW), 0)
  ld a1, 0(a0)
  sd a1, 0(a0)

  # TOR regions: both ends, and an empty one
  la t0, page0 + 128
  srli t0, t0, 2
  csrw pmpaddr0, t0
  la t0, page0 + 256
  srli t0, t0, 2
  csrw pmpaddr1, t0
  CFGS(0, PMP_TOR | PMP_R, 0)
  la a0, page0
  lb a1, 127(a0)
  lb a1, 128(a0)
  lb a1, 255(a0)
  lb a1, 256(a0)
  csrw pmpaddr0, t0
  lb a1, 128(a0)

  # A trap return to a mode below M clears MPRV, one to M keeps it.
  li t0, -1
  csrw pmpaddr2, t0
  CFGS(0, 0, CFG(RW | PMP_X))
  li t0, MSTATUS_MPRV | MSTATUS_MPP
  csrs mstatus, t0
  la t0, 1f
  csrw mepc, t0
  mret
1:
  csrr a1, mstatus
  la t0, 1f
  csrw mepc, t0
  mret                                  # to U mode
1:
  ecall
  csrr a1, mstatus
  li t0, MSTATUS_MPRV | MSTATUS_MPP | MSTATUS_SPP
  csrs mstatus, t0
  la t0, 1f
  csrw sepc, t0
  sret                                  # from M to S mode
1:
  ecall
  csrr a1, mstatus

  # A new setting applies to the very next instruction, which the core has
  # already fetched. The locked entry forbids M mode to execute it.
  GRAIN(pmpaddr0, locked)
  li t0, CFG(PMP_L | PMP_R) | CFG(RW | PMP_X) << 16
  la s5, 1f
  j 2f
  .align 6
  .skip 60
2:
  csrw pmpcfg0, t0
locked:
  li a2, 1
  li a2, 2
  .align 6
1:
  csrw pmpaddr0, zero                   # ignored: the entry is locked
  csrr a1, pmpaddr0
  la t0, trap_vector
  csrw mtvec, t0
  RVTEST_PASS

  # Skip the faulting instruction; after a fetch fault go to s5.
  .align 2
handler:
  csrr s2, mcause
  csrr s3, mtval
  csrr s4, mepc
  li t6, CAUSE_FETCH_ACCESS
  beq s2, t6, 1f
  addi s4, s4, 4
  csrw mepc, s4
  li t6, CAUSE_USER_ECALL
  beq s2, t6, 2f
  li t6, CAUSE_SUPERVISOR_ECALL
  beq s2, t6, 2f
  mret                                  # MPP is M: MPRV stays, but MPP does not
1:
  csrw mepc, s5
2:
  li t6, MSTATUS_MPP
  csrs mstatus, t6
  mret
RVTEST_CODE_END

  .data
RVTEST_DATA_BEGIN
  TEST_DATA
  .align 12
page0:
  .fill 512, 8, 0x0123456789abcdef
page1:
  .fill 512, 8, 0x1122334455667788
RVTEST_DATA_END
