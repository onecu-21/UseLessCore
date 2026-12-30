; Reads 768 KiB that no cache has yet: how fast is the memory? Every thread adds up three
; lines. Word n of the pattern is n * 0x9e3779b1, so the sum is known.
run:
  movs r1, thread
  imul r2, r1, #192
  iadd r3, r2, #192
  mov  r4, #0
loop:
  ld.w r5, [r2+pattern]
  ld.w r6, [r2+pattern+4]
  ld.w r7, [r2+pattern+8]
  ld.w r8, [r2+pattern+12]
  iadd r4, r4, r5
  iadd r6, r6, r7
  iadd r4, r4, r8
  iadd r4, r4, r6
  iadd r2, r2, #16
  icmp.ne p1, r2, r3
  (p1) br loop
  imul r5, r1, #2304
  iadd r5, r5, #1128
  imul r5, r5, #0x9e3779b1
  iset.eq r4, r4, r5
  shl  r1, r1, #2
  st.w r4, [r1+result]
  exit
.align 64
launches: .word run, 4096, 3, 0, 0
.align 64
result: .space 16384
pattern: .space 786432
