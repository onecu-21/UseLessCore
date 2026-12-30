; Which core runs which thread? Every thread adds 1 to its own word, stores its hardware
; thread, and changes one byte of words that a CPU core keeps reading.
.include "gpu.s"
run:
  movs r1, thread
  movs r2, hart
  shl  r3, r1, #2
  ld.w r4, [r3+ran]
  iadd r4, r4, #1
  st.w r4, [r3+ran]
  st.w r2, [r3+output]
  ; Some work, not the same for all: the cores should share it evenly.
  mov  r5, r1
  mix  r5, r6
  and  r5, r5, #127
loop:
  iadd r5, r5, #-1
  icmp.ge p1, r5, #0
  (p1) br loop
  movs r7, arg
  st.b r7, [r1+bytes]
  exit
; Faults: a store outside of the memory, a jump to nowhere, a load from a device
.align 8
outside:
  movs r1, thread
  icmp.ne p1, r1, #777
  (p1) exit
  mov  r2, #0x40000000
  st.w r1, [r2+0]
  exit
device:
  mov  r2, #0x10000000
  ld.w r1, [r2+0]
  exit
.align 64
launches: .word run, 5000, 0, 0, 0
.align 64
ran: .space 20000
output: .space 20000
bytes: .space 5000
