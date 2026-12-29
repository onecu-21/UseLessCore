.macro mix x, t
  shr  \t, \x, #15
  xor  \x, \x, \t
  imul \x, \x, #0x2c1b3c6d
  shr  \t, \x, #12
  xor  \x, \x, \t
  imul \x, \x, #0x297a2d39
  shr  \t, \x, #15
  xor  \x, \x, \t
.endm
