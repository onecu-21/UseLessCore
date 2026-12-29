# Start of every GPU thread: a stack of 4 KiB for each hardware thread, then the
# function of this launch with the number of the thread as its argument.
  .section .text.init, "ax"
  .globl _start
_start:
  csrr  t0, 0xf14
  csrr  t1, 0xcc1
  slli  t0, t0, 12
  la    sp, stack_top
  sub   sp, sp, t0
  csrr  a0, 0xcc0
  lw    t1, 0(t1)
  jalr  t1
  ecall
