# PMP checks of loads, stores, instruction fetch and page table walks that happen
# at the same time and have different answers. The E-core has one checker for all.
# The comparison with Spike shows every trap.
#include "riscv_test.h"

#define PTE(ppn_of, bits) srli t1, ppn_of, 12; slli t1, t1, 10; ori t1, t1, bits
#define GRAIN(csr, addr) \
  la t0, addr; srli t0, t0, 2; ori t0, t0, 0x7; csrw csr, t0

RVTEST_RV64M
RVTEST_CODE_BEGIN
  la t0, handler
  csrw mtvec, t0
  csrw medeleg, zero

  # The lowest 2 MiB of the RAM in pages of 4 KiB, mapped to themselves
  la a0, root
  la a1, mid
  la a2, leafs
  PTE(a1, 0x01)
  sd t1, 16(a0)
  PTE(a2, 0x01)
  sd t1, 0(a1)
  li t2, 0x80000000
  li t3, 512
1:
  PTE(t2, 0xcf)                         # D, A, X, W, R, V
  sd t1, 0(a2)
  addi a2, a2, 8
  li t4, 4096
  add t2, t2, t4
  addi t3, t3, -1
  bnez t3, 1b
  # The last page is another name for `edge`, and the table for what follows it
  # may not be read.
  la t2, edge
  PTE(t2, 0xcf)
  sd t1, -8(a2)
  la a2, no_table
  PTE(a2, 0x01)
  sd t1, 8(a1)
  srli a0, a0, 12
  li t0, 8 << 60
  or s8, a0, t0                         # satp

  GRAIN(pmpaddr0, secret)               # the last grain of a page
  GRAIN(pmpaddr1, no_exec)
  GRAIN(pmpaddr2, no_table)
  li t0, -1
  csrw pmpaddr3, t0
  li t0, PMP_NAPOT | (PMP_NAPOT | PMP_R | PMP_W) << 8 | PMP_NAPOT << 16 \
       | (PMP_NAPOT | PMP_R | PMP_W | PMP_X) << 24
  csrw pmpcfg0, t0
  la s0, open_
  la s1, secret
  la s7, no_exec
  li t0, MSTATUS_MPP
  csrc mstatus, t0
  li t0, MSTATUS_MPP & (MSTATUS_MPP >> 1)
  csrs mstatus, t0                      # S mode

  # Without translation, then with it
  li s9, 2
again:
  la s5, cases
next:
  ld s6, 0(s5)
  addi s5, s5, 8
  beqz s6, 2f
  sfence.vma
  csrw mepc, s6
  mret
2:
  csrw satp, s8
  addi s9, s9, -1
  bnez s9, again
  la t0, trap_vector
  csrw mtvec, t0
  RVTEST_PASS

  # Every trap ends a case.
  .align 2
handler:
  csrr s2, mcause
  csrr s3, mtval
  csrr s4, mepc
  li t0, MSTATUS_MPP
  csrc mstatus, t0
  li t0, MSTATUS_MPP & (MSTATUS_MPP >> 1)
  csrs mstatus, t0
  j next
RVTEST_CODE_END
  .option norvc                         # the places of the instructions matter

  # The fetch enters the next page, and walks, at about the time of the access.
  # The first load brings the translation of the data.
  .macro at_end name, gap, op, reg, off
  .align 12
  .skip 4096 - 4 * (\gap + 7)
\name\()_\gap:
  ld a1, -64(s1)
  .rept \gap
  addi a3, a3, 1
  .endr
  \op a1, \off(\reg)
  addi a3, a3, 2
  ld a2, 8(s0)
  ld a2, 16(s0)
  ld a2, 24(s0)
  sd a2, 32(s0)
  .rept 8
  addi a3, a3, 3
  .endr
  ecall
  .endm

  .align 12
  .irp gap, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 14, 16
  at_end load, \gap, ld, s1, 0
  at_end cross, \gap, ld, s1, 60
  .endr
  .irp gap, 0, 2, 4, 6, 8, 10
  at_end store, \gap, sd, s1, 8
  .endr

  # Allowed loads and stores, each in two parts, while the walk for the next page
  # fails
  .align 12
edge:
  .skip 4096 - 4 * 32
  .rept 16
  ld a1, 4(s0)
  sd a1, 52(s0)
  .endr

  # The code runs from an allowed grain into one that it may not execute, in the
  # same page, while loads and stores keep the checker busy.
  .align 12
run_in:
  .rept 7
  ld a1, 0(s0)
  sd a1, 40(s0)
  .endr
  ld a1, 8(s0)
  ld a1, 16(s0)
no_exec:
  .rept 16
  addi a4, a4, 1
  .endr
  .align 12

  .data
RVTEST_DATA_BEGIN
RVTEST_DATA_END
  .align 3
cases:
  .irp gap, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 14, 16
  .dword load_\gap, cross_\gap
  .endr
  .irp gap, 0, 2, 4, 6, 8, 10
  .dword store_\gap
  .endr
  .irp n, 32, 31, 30, 29, 28, 27, 26, 25, 24, 23, 22, 21, 20, 18, 16, 14, 12
  .dword 0x80200000 - 4 * \n
  .endr
  .dword run_in, run_in + 32, run_in + 48, run_in + 56, no_exec, 0
  .align 12
root:
  .zero 4096
mid:
  .zero 4096
leafs:
  .zero 4096
no_table:
  .zero 4096
data0:
  .fill 504, 8, 0x0123456789abcdef
secret:
  .fill 8, 8, 0x1111111111111111
open_:
  .fill 512, 8, 0x1122334455667788
