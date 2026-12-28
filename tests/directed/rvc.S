# Compressed instructions where the hardware has to be careful: jumps that were
# predicted for code that has changed since, instructions that lie across two
# pages or protected regions, and switching the extension off.
#include "riscv_test.h"
#include "test_macros.h"

#define ALL       0xcf                  /* D A X W R V */
#define MISA_C    (1 << ('c' - 'a'))

RVTEST_RV64M
  .option norelax
RVTEST_CODE_BEGIN
  la t0, handler
  csrw mtvec, t0
  li TESTNUM, 2

  # ------------------------------------------------- stale predictions
  # Each function in `old` is run until its jump is predicted. Then the
  # function in `new` replaces it, whose instructions are cut differently.
  li s1, 0
  la s2, old
  la s3, new
1:
  li s4, 4
2:
  jalr s2
  addi s4, s4, -1
  bnez s4, 2b
  .set i, 0
  .rept 4
  ld t0, i(s3)
  sd t0, i(s2)
  .set i, i + 8
  .endr
  fence.i
  li s4, 3
2:
  jalr s2
  addi s4, s4, -1
  bnez s4, 2b
  addi s2, s2, 32
  addi s3, s3, 32
  la t0, old_end
  bltu s2, t0, 1b

  # ------------------------------------- an instruction across two pages
#define PTE(table, index, label, flags)                        \
  la t0, label;                                                \
  srli t0, t0, 2;                                              \
  ori t0, t0, flags;                                           \
  la t1, table + 8 * (index);                                  \
  sd t0, 0(t1)
# Run in S mode at an address; the code ends with a trap.
#define RUN(address)                                           \
  li s2, address;                                              \
  li s3, 0x1800;                                               \
  csrc mstatus, s3;                                            \
  li s3, 0x0800;                                               \
  csrs mstatus, s3;                                            \
  csrw mepc, s2;                                               \
  la s11, 7f;                                                  \
  li a0, 0;                                                    \
  mret;                                                        \
  .align 2;                                                    \
7:mv a1, a0

  li t0, -1
  csrw pmpaddr8, t0
  li t0, 0x1f
  csrw pmpcfg2, t0
  PTE(root, 0, mid, PTE_V)
  PTE(mid, 0, leaf, PTE_V)
  PTE(leaf, 1, page_1, ALL)
  PTE(leaf, 2, page_3, ALL)             # not the page behind page_1 in memory
  la t0, root
  srli t0, t0, 12
  li t1, 8 << 60
  or t0, t0, t1
  csrw satp, t0
  sfence.vma
  RUN(0x1ffe)                           # good
  RUN(0x1ffc)
  li t0, 0
  la t1, leaf + 16
  sd t0, 0(t1)
  sfence.vma
  RUN(0x1ffe)                           # no second half: tval is 0x2000
  RUN(0x1ffc)
  RUN(0x1ffa)
  la t1, leaf + 8
  sd t0, 0(t1)
  PTE(leaf, 2, page_3, ALL)
  sfence.vma
  RUN(0x1ffe)                           # no first half
  RUN(0x2002)
  csrw satp, x0

  # ------------------------------------------ across a protected region
  la s5, page_1 + 4096
  srli t0, s5, 2
  ori t0, t0, 7
  csrw pmpaddr0, t0
  li t0, 0x1b                           # 64 bytes, no execute
  csrw pmpcfg0, t0
  .macro RUN_AT offset
  addi s2, s5, \offset
  li s3, 0x1800
  csrc mstatus, s3
  li s3, 0x0800
  csrs mstatus, s3
  csrw mepc, s2
  la s11, 7f
  li a0, 0
  mret
  .align 2
7:mv a1, a0
  .endm
  RUN_AT -2
  RUN_AT -4
  RUN_AT -6
  csrw pmpcfg0, x0
  RUN_AT -2

  # -------------------------------------------------- without extension C
  # It holds from the very next instruction on.
  la s11, 1f
  .option push
  .option rvc
  .align 2
  csrci misa, MISA_C
  c.addi a0, 1                          # illegal
  c.addi a0, 2
1:
  csrsi misa, MISA_C
  c.addi a0, 3
  c.addi a0, 4
  .option pop
  .align 2
  csrci misa, MISA_C
  csrr a1, misa
  li t0, -1
  csrw mepc, t0
  csrr a1, mepc                         # bit 1 reads as 0 now,
  csrw sepc, t0
  csrr a1, sepc
  li t1, 0xffff
  csrw medeleg, t1
  csrr a1, medeleg                      # and a misaligned jump can trap
  la s11, 1f
  .option push
  .option rvc
  c.addi a0, 1                          # illegal
  c.nop
  .option pop
1:
  la s11, 1f
  .word 0x00600cef                      # jal s9, .+6
1:
  la s11, 1f
  .word 0x00000363                      # beq x0, x0, .+6
1:
  .word 0x00001363                      # bne x0, x0, .+6
  li t0, -1
  csrw mepc, t0
  csrsi misa, MISA_C
  csrr a1, misa
  csrr a1, mepc                         # but it was kept
  csrr a1, sepc
  csrw medeleg, t1
  csrr a1, medeleg
  # Not possible in front of a misaligned instruction
  .option push
  .option rvc
  .align 2
  c.nop
  .option norvc
  csrci misa, MISA_C
  csrr a1, misa
  .option rvc
  c.nop
  .option pop
  csrr a1, misa
  li t0, MISA_C
  and a1, a1, t0
  bne a1, t0, fail

  # Illegal encodings: tval has 16 bits.
  .macro ILLEGAL code
  la s11, 1f
  .half \code
  .half \code
1:
  .endm
  ILLEGAL 0x0000
  ILLEGAL 0x6101                        # c.addi16sp 0
  ILLEGAL 0x6501                        # c.lui a0, 0
  ILLEGAL 0x2005                        # c.addiw x0, 1
  ILLEGAL 0x4006                        # c.lwsp x0
  ILLEGAL 0x6006                        # c.ldsp x0
  ILLEGAL 0x8002                        # c.jr x0
  ILLEGAL 0x8000
  ILLEGAL 0x9c41
  ILLEGAL 0x9c61
  ILLEGAL 0x9002                        # c.ebreak

  la t0, trap_vector
  csrw mtvec, t0
  j pass
  TEST_PASSFAIL

  # Keeps cause, address and value in the trace, then goes to s11 in M mode.
  .align 2
handler:
  csrr s6, mcause
  csrr s7, mtval
  csrr s8, mepc
  li s9, 0x1800
  csrs mstatus, s9
  csrw mepc, s11
  mret

  # ------------------------------------- code for the stale predictions
  .align 5
  .option rvc
old:
  # A short jump that ends with parcel 0 to 3
  .set i, 0
  .rept 4
  .align 5
  .rept i
  c.nop
  .endr
  c.j 1f
  .rept 7 - i
  c.nop
  .endr
1:
  c.addi s1, 1
  c.jr ra
  .set i, i + 1
  .endr
  # A long one
  .set i, 0
  .rept 4
  .align 5
  .rept i
  c.nop
  .endr
  .option norvc
  j 1f
  .option rvc
  .rept 6 - i
  c.nop
  .endr
1:
  c.addi s1, 1
  c.jr ra
  .set i, i + 1
  .endr
  .align 5
old_end:
new:
  # A long instruction begins where the short jump was,
  .set i, 0
  .rept 4
  .align 5
  .rept i
  c.nop
  .endr
  .option norvc
  addi s1, s1, 256
  addi s1, s1, 512
  .option rvc
  c.jr ra
  .set i, i + 1
  .endr
  # or one parcel later than the long jump.
  .set i, 0
  .rept 4
  .align 5
  .rept i + 1
  c.nop
  .endr
  .option norvc
  addi s1, s1, 256
  addi s1, s1, 512
  .option rvc
  c.jr ra
  .set i, i + 1
  .endr
  .align 5
  .option norvc

RVTEST_CODE_END

  .data
RVTEST_DATA_BEGIN
  TEST_DATA
  .align 12
page_1:
  .fill 2043, 2, 0x0001                 # c.nop
  .option rvc
  c.addi a0, 1                          # at 0xff6
  c.addi a0, 2
  c.addi a0, 4
  c.addi a0, 8                          # at 0xffc
  .half 0x0513                          # at 0xffe: first half of an addi a0, a0
page_2:
  .half 0x0205                          # 32
  ecall
  .align 12
page_3:
  .half 0x0405                          # 64
  ecall
  .align 12
root: .fill 512, 8, 0
mid:  .fill 512, 8, 0
leaf: .fill 512, 8, 0
RVTEST_DATA_END
