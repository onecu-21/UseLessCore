; The mean of 3 x 3 pixels; the edge stays as it is. 160 x 96
.include "gpu.s"
init:
  movs r1, thread
  mov  r2, r1
  mix  r2, r3
  st.b r2, [r1+in]
  exit
run:
  movs  r1, thread
  umulh r3, r1, #0xcccccccd     ; row
  shr   r3, r3, #7
  imul  r2, r3, #160
  isub  r2, r1, r2              ; column
  icmp.eq p1, r2, #0
  (!p1) icmp.eq p1, r2, #159
  (!p1) icmp.eq p1, r3, #0
  (!p1) icmp.eq p1, r3, #95
  (p1) br edge
  ld.bu r4, [r1+in-161]
  ld.bu r5, [r1+in-160]
  iadd  r4, r4, r5
  ld.bu r5, [r1+in-159]
  iadd  r4, r4, r5
  ld.bu r5, [r1+in-1]
  iadd  r4, r4, r5
  ld.bu r5, [r1+in]
  iadd  r4, r4, r5
  ld.bu r5, [r1+in+1]
  iadd  r4, r4, r5
  ld.bu r5, [r1+in+159]
  iadd  r4, r4, r5
  ld.bu r5, [r1+in+160]
  iadd  r4, r4, r5
  ld.bu r5, [r1+in+161]
  iadd  r4, r4, r5
  umulh r4, r4, #0x38e38e39     ; divided by 9
  shr   r4, r4, #1
  st.b  r4, [r1+output]
  exit
edge:
  ld.bu r4, [r1+in]
  st.b  r4, [r1+output]
  exit
.align 64
launches: .word init, 15360, 0, 0, run, 15360, 1, 0, 0
.align 64
in: .space 15360
output: .space 15360
