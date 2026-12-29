; Every thread sorts 32 numbers of its own by insertion.
.include "gpu.s"
init:
  movs r1, thread
  shl  r1, r1, #5
  iadd r4, r1, #32
fill:
  shl  r3, r1, #2
  mov  r2, r1
  mix  r2, r5
  st.w r2, [r3+output]
  iadd r1, r1, #1
  icmp.ne p1, r1, r4
  (p1) br fill
  exit
run:
  movs r1, thread
  shl  r1, r1, #7
  iadd r1, r1, #output          ; the first number
  iadd r6, r1, #128             ; the end
  iadd r2, r1, #4               ; the one to insert
outer:
  ld.w r3, [r2]
  mov  r4, r2
inner:
  ld.w r5, [r4-4]
  ucmp.le p1, r5, r3
  (p1) br place
  st.w r5, [r4]
  iadd r4, r4, #-4
  icmp.ne p1, r4, r1
  (p1) br inner
place:
  st.w r3, [r4]
  iadd r2, r2, #4
  icmp.ne p1, r2, r6
  (p1) br outer
  exit
.align 64
launches: .word init, 512, 0, 0, run, 512, 1, 0, 0
.align 64
output: .space 65536
