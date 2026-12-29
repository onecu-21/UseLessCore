.include "gpu.s"
init:
  movs r1, thread
  shl  r4, r1, #2
  imul r5, r1, #7
  mix  r1, r2
  st.w r1, [r4+a]
  st.w r5, [r4+b]
  exit
run:
  movs r1, thread
  shl  r4, r1, #2
  ld.w r2, [r4+a]
  ld.w r3, [r4+b]
  iadd r2, r2, r3
  st.w r2, [r4+output]
  exit
.align 64
launches: .word init, 8192, 0, 0, run, 8192, 1, 0, 0
.align 64
a: .space 32768
b: .space 32768
output: .space 32768
