# The first code of every hart. Hart 0 sets up the serial port and says hello. Then all
# go to the start of the memory, as the SBI firmware expects it: a0 is the number of the
# hart, a1 the address of the device tree.
#
# The others sleep until hart 0 goes. The firmware lets the first one do the work of starting
# the system, and that should be a P-core.
#
# The device tree is copied to the memory first, for the firmware reads it many times and the
# ROM has no cache.
#
# tools/bootrom.py makes s_bootrom.sv from this. The code has 488 bytes. Then come three
# words from the parameters of the chip: where to copy the device tree (0: nowhere), where it is,
# and the divisor of the serial port. At 0x200 there is the device tree.
#define UART 0x10000000
#define CLINT 0x02000000
  .option norvc
  .globl _start
_start:
  la t0, _start
  csrr a0, mhartid
  ld a1, 0x1f0(t0)
  li s1, CLINT
  bnez a0, others
  li s0, UART
  ld t1, 0x1f8(t0)       # the divisor for the baud rate
  li t2, 0x83           # 8 data bits, no parity, 1 stop bit; and the divisor
  sb t2, 3(s0)
  sb t1, 0(s0)
  srli t1, t1, 8
  sb t1, 1(s0)
  li t2, 0x03
  sb t2, 3(s0)
  li t2, 0x07           # FIFOs on and empty
  sb t2, 2(s0)
  ld t1, hello          # 16 bytes: they fit in the FIFO
  ld t2, hello + 8
1:beqz t1, 2f
  sb t1, 0(s0)
  srli t1, t1, 8
  j 1b
2:mv t1, t2
  li t2, 0
  bnez t1, 1b
  ld t2, 0x1e8(t0)
  beqz t2, 6f
  li t1, DTB_WORDS
7:ld t3, 0(a1)
  sd t3, 0(t2)
  addi a1, a1, 8
  addi t2, t2, 8
  addi t1, t1, -1
  bnez t1, 7b
  fence
6:li t1, 15             # software interrupts for harts 1 to 8, those that exist
  addi t2, s1, 4
3:sw t1, 0(t2)          # only bit 0 counts
  addi t2, t2, 4
  addi t1, t1, -2
  bgtz t1, 3b
go:
  ld t1, 0x1e8(t0)
  beqz t1, 8f
  mv a1, t1
8:
  li t0, 1
  slli t0, t0, 31
  jr t0
others:
  csrwi mie, 8
4:wfi
  csrr t1, mip
  andi t1, t1, 8
  beqz t1, 4b
  slli t1, a0, 2
  add t1, t1, s1
  sw zero, 0(t1)
  lw zero, 0(t1)        # it is gone
  csrwi mie, 0
  li t1, 1024           # hart 0 is still waking up the rest: do not overtake it
5:addi t1, t1, -1
  bnez t1, 5b
  j go
  .balign 8
hello:
  .asciz "S1-5 Henosis\r\n"
  .balign 8
