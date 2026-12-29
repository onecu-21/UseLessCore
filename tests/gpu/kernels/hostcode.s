; The host puts new code in the place of the old one between two runs. No instruction
; cache may still have the old one.
code:
  mov  r2, #1
  movs r3, count
  iadd r3, r3, #-63             ; 1 in the first run, 2 in the second one
  iset.eq r4, r2, r3
  movs r1, thread
  shl  r1, r1, #2
  st.w r4, [r1+result]
  exit
newcode:
  mov  r2, #2
  movs r3, count
  iadd r3, r3, #-63
  iset.eq r4, r2, r3
  movs r1, thread
  shl  r1, r1, #2
  st.w r4, [r1+result]
  exit
.align 64
launches: .word code, 64, 2, 0, code, 65, 10, 0, 0
.align 64
result: .space 260
