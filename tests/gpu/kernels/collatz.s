run:
  movs r1, thread
  iadd r2, r1, #1
  mov  r3, #0
  mov  r5, #1
  icmp.eq p1, r2, #1
  (p1) br done
loop:
  and  r4, r2, #1
  icmp.ne p1, r4, #0
  (p1) imad r2, r2, #3, r5
  (!p1) shr r2, r2, #1
  iadd r3, r3, #1
  icmp.ne p2, r2, #1
  (p2) br loop
done:
  shl  r1, r1, #2
  st.w r3, [r1+output]
  exit
.align 64
launches: .word run, 4096, 1, 0, 0
.align 64
output: .space 16384
