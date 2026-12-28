# Atomics: special operands, reservations, byte lanes, store forwarding and
# traps. Trap results are checked here, everything else by the comparison with
# Spike.
#include "riscv_test.h"
#include "test_macros.h"

#define AMO(op, off)                                          \
  op.w x20, x11, (x5); lw x21, 0(x5); ld x22, off(x5);         \
  op.d x23, x11, (x8); ld x24, 0(x8);                          \
  sd x10, 0(x8); op.d x25, x11, (x8); lbu x26, 7(x8)

#define TRAP(testnum, cause, ...)                              \
  li TESTNUM, testnum; li x20, 0; li x21, 0;                   \
9:__VA_ARGS__;                                                 \
  li x22, cause; bne x20, x22, fail;                           \
  la x22, 9b; bne x21, x22, fail

RVTEST_RV64M
RVTEST_CODE_BEGIN
  # Every AMO on all pairs of values, with W in both halves of a doubleword
  li TESTNUM, 2
  la x8, scratch + 16
  la x12, values
1:
  ld x10, 0(x12)
  la x13, values
2:
  ld x11, 0(x13)
  la x5, scratch
  sd x10, 0(x5)
  AMO(amoswap, 0)
  AMO(amoadd, 0)
  AMO(amoxor, 0)
  AMO(amoand, 0)
  AMO(amoor, 0)
  sd x10, 0(x5)
  AMO(amomin, 0)
  AMO(amomax, 0)
  AMO(amominu, 0)
  AMO(amomaxu, 0)
  addi x5, x5, 4
  AMO(amoadd, -4)
  AMO(amomin, -4)
  AMO(amomaxu, -4)
  AMO(amoswap, -4)
  addi x13, x13, 8
  la x14, values_end
  bne x13, x14, 2b
  addi x12, x12, 8
  bne x12, x14, 1b

  # SC after a store to the same address, to other addresses, and twice
  la x5, scratch
  la x6, scratch + 8
  li x10, 77
  lr.d x20, (x5)
  sd x10, 0(x5)
  sc.d x21, x20, (x5)
  ld x22, 0(x5)
  lr.d x20, (x5)
  sc.d x21, x10, (x6)
  ld x22, 0(x6)
  la x6, scratch + 4096  # only the page differs
  lr.d x20, (x5)
  sc.d x21, x10, (x6)
  ld x22, 0(x6)
  sc.d x21, x10, (x5)
  ld x22, 0(x5)
  lr.w x20, (x5)
  sc.w x21, x10, (x5)
  sc.w x23, x20, (x5)
  ld x22, 0(x5)

  # A fault does not change memory, and LR faults like a load.
  li x5, 0x40000000
  TRAP(3, CAUSE_LOAD_ACCESS, lr.w x23, (x5))
  TRAP(4, CAUSE_STORE_ACCESS, sc.w x23, x10, (x5))
  TRAP(5, CAUSE_STORE_ACCESS, amoadd.d x23, x10, (x5))
  la x5, scratch + 4
  TRAP(6, CAUSE_LOAD_ACCESS, lr.d x23, (x5))
  TRAP(7, CAUSE_STORE_ACCESS, sc.d x23, x10, (x5))
  TRAP(8, CAUSE_STORE_ACCESS, amoswap.d x23, x10, (x5))
  ld x22, -4(x5)
  ld x22, 4(x5)

  # An LR or SC that traps leaves the reservation alone.
  la x6, scratch
  lr.d x24, (x6)
  TRAP(12, CAUSE_STORE_ACCESS, sc.d x23, x10, (x5))
  sc.d x25, x10, (x6)
  lr.d x24, (x6)
  TRAP(13, CAUSE_LOAD_ACCESS, lr.d x23, (x5))
  sc.d x25, x10, (x6)

  # Reserved encodings
  TRAP(9, CAUSE_ILLEGAL_INSTRUCTION, .word 0x10b5252f)   # lr.w with rs2
  TRAP(10, CAUSE_ILLEGAL_INSTRUCTION, .word 0x00b5052f)  # amoadd.b
  TRAP(11, CAUSE_ILLEGAL_INSTRUCTION, .word 0x28b5352f)  # amocas.d

  TEST_PASSFAIL

  .align 2
  .globl mtvec_handler
mtvec_handler:
  csrr x20, mcause
  csrr x21, mtval
  csrr x21, mepc
  addi x22, x21, 4
  csrw mepc, x22
  mret
RVTEST_CODE_END

  .data
RVTEST_DATA_BEGIN
  TEST_DATA
  .align 3
scratch: .dword 0, 0, 0
values:
  .dword 0, 1, -1, 0x8000000000000000, 0x7fffffffffffffff
  .dword 0x80000000, 0x7fffffff, 0x123456789abcdef0
values_end:
  .skip 4096
RVTEST_DATA_END
