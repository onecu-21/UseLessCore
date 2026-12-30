# Start of the programs for several harts: a stack for each, then main(hart).
  .section .text.init, "ax"
  .globl _start, tohost, fromhost
_start:
  csrr a0, mhartid
  li t0, HARTS
1:bgeu a0, t0, 1b
  la t0, trap
  csrw mtvec, t0
  li t0, 0x2000        # floating point on
  csrs mstatus, t0
  .option push
  .option norelax
  la gp, __global_pointer$
  .option pop
  mv tp, a0
  la sp, stacks
  addi t0, a0, 1
  slli t0, t0, STACK_BITS
  add sp, sp, t0
  call main
1:j 1b

# A software interrupt calls irq(); anything else is a failure.
  .align 2
trap:
  addi sp, sp, -128
  sd ra, 0(sp)
  sd t0, 8(sp)
  sd t1, 16(sp)
  sd t2, 24(sp)
  sd a0, 32(sp)
  sd a1, 40(sp)
  sd a2, 48(sp)
  sd a3, 56(sp)
  sd a4, 64(sp)
  sd a5, 72(sp)
  sd a6, 80(sp)
  sd a7, 88(sp)
  sd t3, 96(sp)
  sd t4, 104(sp)
  sd t5, 112(sp)
  sd t6, 120(sp)
  csrr a0, mcause
  csrr a1, mepc
  call irq
  ld ra, 0(sp)
  ld t0, 8(sp)
  ld t1, 16(sp)
  ld t2, 24(sp)
  ld a0, 32(sp)
  ld a1, 40(sp)
  ld a2, 48(sp)
  ld a3, 56(sp)
  ld a4, 64(sp)
  ld a5, 72(sp)
  ld a6, 80(sp)
  ld a7, 88(sp)
  ld t3, 96(sp)
  ld t4, 104(sp)
  ld t5, 112(sp)
  ld t6, 120(sp)
  addi sp, sp, 128
  mret

  .section .tohost, "aw"
  .align 6
tohost: .dword 0
  .align 6
fromhost: .dword 0
  .bss
  .align 6
stacks: .space HARTS << STACK_BITS
