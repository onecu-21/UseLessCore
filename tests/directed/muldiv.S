# Every M instruction on all pairs of special operands. The program checks
# nothing itself: the comparison with Spike checks each result.
#include "riscv_test.h"
#include "test_macros.h"

#define OP(name) name x20, x10, x11; add x21, x21, x20

RVTEST_RV64U
RVTEST_CODE_BEGIN
  li TESTNUM, 2
  la x5, values
  la x7, values_end
1:
  ld x10, 0(x5)
  la x6, values
2:
  ld x11, 0(x6)
  OP(mul)
  OP(mulh)
  OP(mulhsu)
  OP(mulhu)
  OP(mulw)
  OP(div)
  OP(divu)
  OP(rem)
  OP(remu)
  OP(divw)
  OP(divuw)
  OP(remw)
  OP(remuw)
  # Without a gap, and with each result used by the next instruction
  div x12, x10, x11
  rem x13, x10, x11
  mulh x14, x10, x11
  mul x15, x10, x11
  divu x16, x10, x11
  mul x17, x16, x11
  remu x18, x17, x11
  divw x19, x18, x10
  addi x6, x6, 8
  bne x6, x7, 2b
  addi x5, x5, 8
  bne x5, x7, 1b
  RVTEST_PASS
RVTEST_CODE_END

  .data
RVTEST_DATA_BEGIN
  TEST_DATA
  .align 3
values:
  .dword 0, 1, 2, 3, 10, -1, -2, -3
  .dword 0x8000000000000000, 0x8000000000000001, 0x7fffffffffffffff
  .dword 0x80000000, 0x7fffffff, 0xffffffff, 0xffffffff80000000, 0x100000000
  .dword 0xffffffff00000000, 0x5555555555555555, 0xaaaaaaaaaaaaaaaa, 0x123456789abcdef0
values_end:
RVTEST_DATA_END
