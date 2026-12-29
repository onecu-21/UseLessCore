; The host changes the memory between two runs. The threads have to see the new
; values, not those that the caches still had.
old:
  mov  r2, #1000
  br   both
new:
  mov  r2, #2000
both:
  movs r1, thread
  iadd r2, r2, r1
  shl  r1, r1, #2
  ld.w r3, [r1+host]
  iset.eq r3, r3, r2
  st.w r3, [r1+result]
  exit
.align 64
launches: .word old, 512, 6, 0, new, 512, 6, 0, 0
.align 64
host: .space 2048
result: .space 2048
