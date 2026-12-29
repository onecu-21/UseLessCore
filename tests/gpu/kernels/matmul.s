; 48 x 48, one thread for each element
.include "gpu.s"
init:
  movs r1, thread
  shl  r4, r1, #2
  iadd r2, r1, #5000
  mix  r1, r3
  mix  r2, r3
  and  r1, r1, #1023
  and  r2, r2, #1023
  iadd r2, r2, #-512
  st.w r1, [r4+a]
  st.w r2, [r4+b]
  exit
run:
  movs  r1, thread
  umulh r2, r1, #0xaaaaaaab     ; row
  shr   r2, r2, #5
  imul  r3, r2, #48
  isub  r3, r1, r3              ; column
  imul  r2, r2, #192
  shl   r3, r3, #2
  iadd  r7, r2, #192
  mov   r4, #0
loop:
  ld.w  r5, [r2+a]
  ld.w  r6, [r3+b]
  iadd  r2, r2, #4
  iadd  r3, r3, #192
  imad  r4, r5, r6, r4
  icmp.ne p1, r2, r7
  (p1) br loop
  shl   r1, r1, #2
  st.w  r4, [r1+output]
  exit
.align 64
launches: .word init, 2304, 0, 0, run, 2304, 1, 0, 0
.align 64
a: .space 9216
b: .space 9216
output: .space 9216
