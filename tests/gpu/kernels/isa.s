; What every instruction has to give, worked out by hand: the model in the testbench
; could have the same mistake as the hardware.
.macro is x, v
  icmp.ne p3, \x, #\v
  (p3) br bad
  iadd r63, r63, #1
.endm
.macro true p
  (!\p) br bad
  iadd r63, r63, #1
.endm
.macro false p
  (\p) br bad
  iadd r63, r63, #1
.endm
main:
  mov  r63, #2                  ; the number of the check, for debugging
  mov  r1, #7
  mov  r2, #-3
  mov  r3, #0x80000000
  mov  r4, #0
  mov  r5, #1.5f
  mov  r6, #-2.5f
  mov  r7, #nanf
  mov  r8, #-1
  iadd r10, r1, r2
  is   r10, 4
  isub r10, r1, r2
  is   r10, 10
  isub r10, r1, #9
  is   r10, -2
  imul r10, r1, r2
  is   r10, -21
  imulh r10, r1, r2
  is   r10, -1
  umulh r10, r1, r2
  is   r10, 6
  imulh r10, r3, r3
  is   r10, 0x40000000
  umulh r10, r8, r8
  is   r10, 0xfffffffe
  imad r10, r1, r2, r1
  is   r10, -14
  imad r10, r1, #10, r2         ; the immediate is the second operand
  is   r10, 67
  and  r10, r2, #0xff
  is   r10, 0xfd
  or   r10, r1, #0x18
  is   r10, 0x1f
  xor  r10, r1, r8
  is   r10, -8
  shl  r10, r1, #33             ; only five bits count
  is   r10, 14
  shr  r10, r3, #31
  is   r10, 1
  asr  r10, r3, #31
  is   r10, -1
  imin r10, r1, r2
  is   r10, -3
  imax r10, r1, r2
  is   r10, 7
  umin r10, r1, r2
  is   r10, 7
  umax r10, r1, r2
  is   r10, -3
  idiv r10, r2, #2
  is   r10, -1
  irem r10, r2, #2
  is   r10, -1
  udiv r10, r8, #16
  is   r10, 0x0fffffff
  urem r10, r8, #16
  is   r10, 15
  idiv r10, r1, r4
  is   r10, -1
  irem r10, r1, r4
  is   r10, 7
  idiv r10, r3, r8
  is   r10, 0x80000000
  irem r10, r3, r8
  is   r10, 0
  ; comparisons
  icmp.lt p1, r2, r1
  true p1
  ucmp.lt p1, r2, r1
  false p1
  icmp.ge p1, r1, #7
  true p1
  icmp.gt p1, r1, #7
  false p1
  icmp.le p1, r1, #7
  true p1
  icmp.ne p1, r1, #7
  false p1
  ucmp.ge p1, r2, r1
  true p1
  iset.lt r10, r2, r4
  is   r10, 1
  uset.lt r10, r2, r4
  is   r10, 0
  fcmp.lt p1, r6, r5
  true p1
  fcmp.eq p1, r7, r7
  false p1
  fcmp.ne p1, r7, r7
  true p1
  fcmp.ge p1, r7, r5
  false p1
  fcmp.eq p1, r3, r4            ; -0 = 0
  true p1
  fset.gt r10, r5, r6
  is   r10, 1
  ; choices and guards
  icmp.eq p2, r1, #7
  sel.p2 r10, r1, r2
  is   r10, 7
  sel.!p2 r10, r1, r2
  is   r10, -3
  (p2) mov r10, #5
  is   r10, 5
  (!p2) mov r10, #6
  is   r10, 5
  (!p2) icmp.eq p2, r1, #0
  true p2
  ; floating point
  fadd r10, r5, r6
  is   r10, -1f
  fadd r10, r5, -r6
  is   r10, 4f
  fadd r10, r5, |r6|
  is   r10, 4f
  fadd r10, r5, -|r6|
  is   r10, -1f
  fmul r10, r5, r6
  is   r10, -3.75f
  fma  r10, r5, r6, r5
  is   r10, -2.25f
  fma  r10, r5, r6, -r5
  is   r10, -5.25f
  fma  r10, -r5, r6, r5
  is   r10, 5.25f
  fma  r10, r5, #2f, r6
  is   r10, 0.5f
  fmin r10, r5, r6
  is   r10, -2.5f
  fmax r10, r5, r7
  is   r10, 1.5f
  fmin r10, r4, r3
  is   r10, 0x80000000
  fdiv r10, r5, #0.5f
  is   r10, 3f
  fdiv r10, r5, r4
  is   r10, inff
  mov  r9, #6.25f
  fsqrt r10, r9
  is   r10, 2.5f
  fsqrt r10, r6
  is   r10, 0x7fc00000
  mov  r10, -|r5|
  is   r10, -1.5f
  f2i.rn r10, r6                ; -2.5
  is   r10, -2
  f2i.rz r10, r6
  is   r10, -2
  f2i.rd r10, r6
  is   r10, -3
  f2i.ru r10, r5
  is   r10, 2
  f2i.rn r10, r5
  is   r10, 2
  f2u  r10, r6
  is   r10, 0
  mov  r9, #3e9f
  f2u  r10, r9
  is   r10, 3000000000
  f2i  r10, r9
  is   r10, 0x7fffffff
  i2f  r10, r2
  is   r10, -3f
  u2f  r10, r3
  is   r10, 2147483648f
  ; memory
  movs r20, thread
  shl  r21, r20, #4
  iadd r21, r21, #own
  mov  r9, #0x8081f2f3
  st.w r9, [r21]
  ld.w r10, [r21]
  is   r10, 0x8081f2f3
  ld.b r10, [r21+1]
  is   r10, 0xfffffff2
  ld.bu r10, [r21+1]
  is   r10, 0xf2
  ld.h r10, [r21+2]
  is   r10, 0xffff8081
  ld.hu r10, [r21+2]
  is   r10, 0x8081
  st.b r1, [r21+3]
  st.h r2, [r21]
  iadd r22, r21, #8
  ld.w r10, [r22-8]
  is   r10, 0x0781fffd
  ; special registers
  movs r10, count
  is   r10, 200
  movs r10, arg
  is   r10, 0x1234
  movs r10, hart
  ucmp.lt p1, r10, #2048        ; 8 cores have so many
  true p1
  movs r10, cycle
  movs r11, cycle
  ucmp.lt p1, r10, r11
  true p1
  mov  r63, #1
bad:
  movs r20, thread
  shl  r20, r20, #2
  st.w r63, [r20+result]
  exit
.align 64
launches: .word main, 200, 2, 0x1234, 0
.align 64
own: .space 3200
result: .space 800
