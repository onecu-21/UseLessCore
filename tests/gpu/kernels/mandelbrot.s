; 320 x 240, fixed point with 13 bits after the point
run:
  movs  r1, thread
  umulh r3, r1, #0xcccccccd     ; row
  shr   r3, r3, #8
  imul  r2, r3, #320
  isub  r2, r1, r2              ; column
  imul  r2, r2, #76
  iadd  r2, r2, #-18000         ; cr
  imul  r3, r3, #85
  iadd  r3, r3, #-10200         ; ci
  mov   r4, #0                  ; x
  mov   r5, #0                  ; y
  mov   r6, #0                  ; n
loop:
  imul  r7, r4, r4
  asr   r7, r7, #13
  imul  r8, r5, r5
  asr   r8, r8, #13
  iadd  r9, r7, r8
  icmp.gt p1, r9, #32768
  (p1) br done
  imul  r5, r4, r5
  asr   r5, r5, #12
  iadd  r5, r5, r3
  isub  r4, r7, r8
  iadd  r4, r4, r2
  iadd  r6, r6, #1
  icmp.lt p1, r6, #64
  (p1) br loop
done:
  st.b  r6, [r1+output]
  exit
.align 64
launches: .word run, 76800, 1, 0, 0
.align 64
output: .space 76800
