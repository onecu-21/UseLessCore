#!/usr/bin/env python3
"""Print a random test program for a machine-mode core with RV64IM, and
with A if MARCH has it. The same arguments give the same program.

The program always terminates: branches go forward except for counted loops,
and calls go to leaf functions. Memory accesses hit a few small windows, so
overlaps, misaligned accesses and cache conflicts are common.

usage: rand_gen.py SEED MARCH
"""
import random
import sys

# Reserved: x1 link, x2 data, x3 test number, x4 trap scratch, x5/x6 address
# scratch, x7 inner and x8 outer loop counter, x9 second link.
FREE = list(range(10, 32))
RR = "add sub sll slt sltu xor srl sra or and addw subw sllw srlw sraw".split()
RI = "addi slti sltiu xori ori andi addiw".split()
MD = "mul mulh mulhsu mulhu mulw div divu rem remu divw divuw remw remuw".split()
# Operands where multiply and divide have special cases
EDGES = [0, 1, 2, 3, 2**64 - 1, 2**64 - 2, 2**63, 2**63 - 1, 2**31, 2**31 - 1, 2**64 - 2**31, 2**32]
AMOS = "amoswap amoadd amoxor amoand amoor amomin amomax amominu amomaxu".split()
BR = "beq bne blt bge bltu bgeu".split()
LOADS = "lb lbu lh lhu lw lwu ld".split()
STORES = "sb sh sw sd".split()
# Same cache set in twelve different pages: more than the eight ways.
WINDOWS = [i * 4096 + 0x340 for i in range(12)]


class Gen:
    def __init__(self, seed, march):
        self.ext_a = "a" in march.split("_")[0][4:]
        self.r = random.Random(seed)
        self.out, self.labels = [], 0
        # Each program has its own mix, so some seeds stress one area.
        self.weights = [self.r.choice((1, 3, 8)) for _ in range(11)]
        self.weights[7] = self.r.choice((0, 0, 1))  # traps
        self.weights[8] = self.r.choice((0, 0, 1))  # CSR, fence
        self.weights[10] *= self.ext_a
        # A small register pool gives long dependency chains.
        self.regs = self.r.sample(FREE, self.r.choice((4, 8, 22)))
        self.windows = self.r.sample(WINDOWS, self.r.choice((1, 2, 12)))

    def emit(self, text):
        self.out.append("  " + text)

    def label(self):
        self.labels += 1
        return f"L{self.labels}"

    def reg(self):
        return f"x{self.r.choice(self.regs)}"

    def src(self):
        return "x0" if self.r.random() < 0.05 else self.reg()

    def dst(self):
        return "x0" if self.r.random() < 0.03 else self.reg()

    def alu(self):
        r = self.r
        k = r.random()
        if k < 0.5:
            self.emit(f"{r.choice(RR)} {self.dst()}, {self.src()}, {self.src()}")
        elif k < 0.8:
            self.emit(f"{r.choice(RI)} {self.dst()}, {self.src()}, {r.randint(-2048, 2047)}")
        elif k < 0.92:
            op = r.choice("slli srli srai slliw srliw sraiw".split())
            self.emit(f"{op} {self.dst()}, {self.src()}, {r.randrange(32 if op[-1] == 'w' else 64)}")
        else:
            self.emit(f"{r.choice(('lui', 'auipc'))} {self.dst()}, {r.randrange(1 << 20)}")

    def muldiv(self):
        r = self.r
        for _ in range(r.randint(1, 4)):
            if r.random() < 0.3:
                self.emit(f"li {self.reg()}, {r.choice(EDGES)}")
            self.emit(f"{r.choice(MD)} {self.dst()}, {self.src()}, {self.src()}")
            if r.random() < 0.4:
                self.alu()

    def address(self):
        """Return an operand inside a data window, at times data dependent."""
        r = self.r
        self.emit(f"li x5, {r.choice(self.windows)}")
        self.emit("add x5, x5, x2")
        if r.random() < 0.4:
            self.emit(f"andi x6, {self.reg()}, {r.choice((7, 15, 24, 63))}")
            self.emit("add x5, x5, x6")
        return f"{r.randrange(-24, 40) if r.random() < 0.5 else 8 * r.randrange(-3, 5)}(x5)"

    def mem(self):
        r = self.r
        where = self.address()
        for _ in range(r.randint(1, 4)):
            if r.random() < 0.5:
                self.emit(f"{r.choice(STORES)} {self.src()}, {where}")
            else:
                self.emit(f"{r.choice(LOADS)} {self.dst()}, {where}")
            if r.random() < 0.5:
                where = f"{r.randrange(-24, 40)}(x5)"

    def atomic(self):
        r = self.r
        self.emit(f"li x5, {r.choice(self.windows) + 8 * r.randrange(-3, 5)}")
        self.emit("add x5, x5, x2")
        for _ in range(r.randint(1, 4)):
            size, k = r.choice("wd"), r.random()
            order = r.choice(("", "", ".aq", ".rl", ".aqrl"))
            if k < 0.45:
                self.emit(f"{r.choice(AMOS)}.{size}{order} {self.dst()}, {self.src()}, (x5)")
            elif k < 0.75:
                self.emit(f"lr.{size}{order} {self.dst()}, (x5)")
                for _ in range(r.choice((0, 0, 1, 3))):
                    self.near()
                if r.random() < 0.2:
                    # Not the reserved address; the next page has the same offset
                    self.emit(r.choice(("li x6, 8", "li x6, 4096")))
                    self.emit("add x5, x5, x6")
                size = r.choice((size, size, size, "w", "d"))
                self.emit(f"sc.{size}{order} {self.dst()}, {self.src()}, (x5)")
            elif k < 0.85:
                self.emit(f"sc.{size}{order} {self.dst()}, {self.src()}, (x5)")
            else:
                self.near()

    def near(self):
        """An access that may overlap the word at x5, or an ALU instruction."""
        r = self.r
        k = r.random()
        if k < 0.4:
            self.emit(f"{r.choice(STORES)} {self.src()}, {r.randrange(-8, 9)}(x5)")
        elif k < 0.8:
            self.emit(f"{r.choice(LOADS)} {self.dst()}, {r.randrange(-8, 9)}(x5)")
        else:
            self.alu()

    def skip(self):
        end = self.label()
        self.emit(f"{self.r.choice(BR)} {self.src()}, {self.src()}, {end}")
        for _ in range(self.r.randint(1, 6)):
            self.r.choice((self.alu, self.alu, self.mem, self.muldiv))()
        self.out.append(f"{end}:")

    def call(self):
        link = self.r.choice(("x1", "x9"))
        name = f"f{self.r.randrange(4)}" + ("" if link == "x1" else "b")
        if self.r.random() < 0.3:
            self.emit(f"la x5, {name}")
            self.emit(f"jalr {link}, 0(x5)")
        else:
            self.emit(f"jal {link}, {name}")

    def table_jump(self):
        end, n = self.label(), 4
        self.emit(f"andi x6, {self.reg()}, {n - 1}")
        self.emit("slli x6, x6, 3")
        self.emit("la x5, 1f")
        self.emit("add x5, x5, x6")
        self.emit("jr x5")
        self.out.append("1:")
        for _ in range(n):
            self.emit(f"addi {self.reg()}, {self.reg()}, {self.r.randint(-9, 9)}")
            self.emit(f"j {end}")
        self.out.append(f"{end}:")

    def jump(self):
        end = self.label()
        self.emit(f"j {end}")
        for _ in range(self.r.randint(0, 3)):
            self.alu()
        self.out.append(f"{end}:")

    def trap(self):
        r = self.r
        d = self.dst()
        if self.ext_a and r.random() < 0.4:
            # No memory there, or misaligned
            self.emit(r.choice(("li x5, 0x40000000", "addi x5, x2, 1", "addi x5, x2, 2")))
            self.emit(r.choice((f"amoadd.w {d}, {self.src()}, (x5)", f"lr.d {d}, (x5)",
                                f"sc.w {d}, {self.src()}, (x5)", f"amomaxu.d {d}, x5, (x5)")))
            return
        if not self.ext_a and r.random() < 0.2:
            self.emit(r.choice((".word 0x00b5352f", ".word 0x1005252f")))  # amoadd.d, lr.w
            return
        self.emit("li x5, 0x40000000")
        # No ecall: the test environment uses it to end the program.
        self.emit(r.choice(("ebreak", ".word 0", ".word 0xffffffff", ".word 0x036b1cbb", f"ld {d}, 0(x5)",
                            f"sb {self.reg()}, 5(x5)", f"csrrw {d}, mhartid, x5",
                            f"csrr {d}, 0x5c0", f"jalr {d}, 2(x5)",
                            "beq x0, x0, .+6", "bne x0, x0, .+6",
                            ".word 0x28b5352f")))  # amocas.d

    def system(self):
        r = self.r
        k = r.randrange(6)
        if k == 0:
            self.emit(f"csrr{r.choice('wsc')} {self.dst()}, mscratch, {self.src()}")
        elif k == 1:
            self.emit(f"csrr{r.choice('wsc')}i {self.dst()}, mscratch, {r.randrange(32)}")
        elif k == 2:
            self.emit(f"csrw minstret, {self.src()}")
            for _ in range(r.randrange(4)):
                self.alu()
            self.emit(f"csrr {self.dst()}, minstret")
        elif k == 3:
            self.emit("fence")
        elif k == 4:
            self.emit("fence.i")
        else:  # rewrite the instruction after the fence, with other stores pending
            for _ in range(r.randrange(4)):
                self.mem()
            self.emit(f"li x6, {(r.randrange(1, 2000) << 20) | (10 << 15) | (10 << 7) | 0x13:#x}")
            self.emit("la x5, 1f")
            self.emit("sw x6, 0(x5)")
            self.emit("fence.i")
            for _ in range(r.randrange(3)):
                self.alu()
            self.out.append("1:")
            self.emit("addi x10, x10, 1")

    def block(self, n):
        kinds = (self.alu, self.mem, self.skip, self.call, self.table_jump, self.jump, self.alu,
                 self.trap, self.system, self.muldiv, self.atomic)
        for _ in range(n):
            self.r.choices(kinds, self.weights)[0]()

    def program(self):
        r = self.r
        self.out += ['#include "riscv_test.h"', '#include "test_macros.h"', "RVTEST_RV64M",
                     "RVTEST_CODE_BEGIN"]
        self.emit("la x2, data")
        self.emit("li x3, 2")
        for x in FREE:
            self.emit(f"li x{x}, {r.choice((r.getrandbits(64), r.getrandbits(8), 0, 2**64 - 1))}")
        for _ in range(r.randint(1, 3)):
            self.emit(f"li x8, {r.randint(2, 12)}")
            outer = self.label()
            self.out.append(f"{outer}:")
            self.block(r.randint(5, 40))
            self.emit(f"li x7, {r.randint(1, 10)}")
            inner = self.label()
            self.out.append(f"{inner}:")
            self.block(r.randint(2, 25))
            self.emit("addi x7, x7, -1")
            self.emit("beqz x7, 1f")
            self.emit(f"j {inner}")
            self.out.append("1:")
            self.emit("addi x8, x8, -1")
            self.emit("beqz x8, 1f")
            self.emit(f"j {outer}")
            self.out.append("1:")
        # Read everything back, so a wrong byte in memory shows in the trace.
        for w in self.windows:
            self.emit(f"li x5, {w - 48}")
            self.emit("add x5, x5, x2")
            for i in range(0, 176, 8):
                self.emit(f"ld x10, {i}(x5)")
        self.emit("RVTEST_PASS")
        for i in range(4):
            for name, link in ((f"f{i}", "x1"), (f"f{i}b", "x9")):
                self.out.append(f"{name}:")
                for _ in range(r.randint(0, 6)):
                    r.choice((self.alu, self.alu, self.mem, self.muldiv))()
                self.emit(f"jr {link}")
        # Skip the trapping instruction. x4 and x6 are free for the handler.
        self.out += ["  .align 2", "  .globl mtvec_handler", "mtvec_handler:"]
        for line in ("csrr x4, mcause", "csrr x4, mtval", "csrr x4, mepc", "addi x4, x4, 4",
                     "csrw mepc, x4", "mret"):
            self.emit(line)
        self.out += ["RVTEST_CODE_END", "  .data", "RVTEST_DATA_BEGIN", "  TEST_DATA",
                     "  .align 12", "data:"]
        words = ", ".join(f"{r.getrandbits(64):#x}" for _ in range(64))
        self.out += [f"  .dword {words}"] * (13 * 8) + ["RVTEST_DATA_END"]
        return "\n".join(self.out) + "\n"


if __name__ == "__main__":
    sys.stdout.write(Gen(int(sys.argv[1]), sys.argv[2]).program())
