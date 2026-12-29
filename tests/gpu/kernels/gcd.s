.include "gpu.s"
run:
  movs r1, thread
  mov  r2, r1
  iadd r3, r1, #2048
  mix  r2, r4
  mix  r3, r4
  shr  r2, r2, #8
  shr  r3, r3, #8
  icmp.eq p1, r3, #0
  (p1) br done
loop:
  urem r4, r2, r3
  mov  r2, r3
  mov  r3, r4
  icmp.ne p1, r3, #0
  (p1) br loop
done:
  shl  r1, r1, #2
  st.w r2, [r1+output]
  exit
.align 64
launches: .word run, 2048, 1, 0, 0
.align 64
output: .space 8192
