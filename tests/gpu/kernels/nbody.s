; Gravity between 256 bodies in single precision, one thread for each body
.include "gpu.s"
init:                           ; 256 * 4 numbers from -1 to 1
  movs r1, thread
  shl  r4, r1, #2
  mix  r1, r2
  asr  r1, r1, #8
  i2f  r1, r1
  fmul r1, r1, #0x34000000      ; 2^-23
  st.w r1, [r4+pos]
  exit
run:
  movs r1, thread
  shl  r1, r1, #4
  ld.w r2, [r1+pos]
  ld.w r3, [r1+pos+4]
  ld.w r4, [r1+pos+8]
  mov  r5, #0f
  mov  r6, #0f
  mov  r7, #0f
  mov  r8, #0
  mov  r14, #0.001f
  mov  r15, #1f
loop:
  ld.w r9, [r8+pos]
  ld.w r10, [r8+pos+4]
  ld.w r11, [r8+pos+8]
  fadd r9, r9, -r2
  fadd r10, r10, -r3
  fadd r11, r11, -r4
  fma  r12, r9, r9, r14
  fma  r12, r10, r10, r12
  fma  r12, r11, r11, r12
  fsqrt r13, r12
  fmul r12, r12, r13
  fdiv r12, r15, r12
  fma  r5, r9, r12, r5
  fma  r6, r10, r12, r6
  fma  r7, r11, r12, r7
  iadd r8, r8, #16
  icmp.ne p1, r8, #4096
  (p1) br loop
  st.w r5, [r1+output]
  st.w r6, [r1+output+4]
  st.w r7, [r1+output+8]
  exit
.align 64
launches: .word init, 1024, 0, 0, run, 256, 1, 0, 0
.align 64
pos: .space 4096
output: .space 4096
