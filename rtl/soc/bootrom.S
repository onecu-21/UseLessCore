# The first code of every hart. Hart 0 sets up the serial port and says hello. Then all
# go to the start of the memory, as the SBI firmware expects it: a0 is the number of the
# hart, a1 the address of the device tree (none yet).
#
# tools/bootrom.py makes s_bootrom.sv from this. The last word of the ROM comes from
# the parameters of the chip.
#define UART 0x10000000
  .option norvc
  .globl _start
_start:
  csrr a0, mhartid
  bnez a0, go
  li s0, UART
  la t0, _start
  ld t1, 0xf8(t0)       # the divisor for the baud rate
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
go:
  li a1, 0
  li t0, 1
  slli t0, t0, 31
  jr t0
  .balign 8
hello:
  .asciz "S1-4 Henosis\r\n"
  .balign 8
