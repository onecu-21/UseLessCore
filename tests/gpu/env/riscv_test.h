// Runs the riscv-tests on the GPU: every thread does the whole test and
// writes 1, or twice the number of the test that failed, to result[thread].
// Tests that store all use the same memory, so they run with one thread.
#ifndef GPU_RISCV_TEST_H
#define GPU_RISCV_TEST_H
#define RVTEST_RV32U
#define RVTEST_RV64U
#define RVTEST_RV32UF
#define RVTEST_RV64UF
#define TESTNUM gp
#define RVTEST_CODE_BEGIN .text; .globl test_main; test_main:
#define RVTEST_CODE_END
#define GPU_END csrr a0, 0xcc0; slli a0, a0, 2; la a1, result; add a0, a0, a1; sw TESTNUM, 0(a0); ecall
#define RVTEST_PASS li TESTNUM, 1; GPU_END
#define RVTEST_FAIL slli TESTNUM, TESTNUM, 1; GPU_END
#define EXTRA_DATA .data; .balign 4; .globl launches; launches: .word test_main, THREADS, 2, 0; .bss; .balign 64; result: .space 4*THREADS; .data
#define RVTEST_DATA_BEGIN EXTRA_DATA
#define RVTEST_DATA_END
#endif
