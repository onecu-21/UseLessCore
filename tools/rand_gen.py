#!/usr/bin/env python3
"""Print a random test program for a machine-mode core with RV64IM, and
with A, C, F and D if MARCH has them. The same arguments give the same program.

PRIV is "m" for machine mode only, "su" for a core that also has S and U mode,
Sv39 and PMP, or "irq" for programs that allow external interrupts at any time: their
handlers change nothing that the program can see.

The program always terminates: branches go forward except for counted loops,
and calls go to leaf functions. Memory accesses hit a few small windows, so
overlaps, misaligned accesses and cache conflicts are common.

usage: rand_gen.py SEED MARCH PRIV
"""
import random
import sys

# Reserved: x1 link, x2 data, x3 test number, x4 trap scratch, x5/x6 address
# scratch, x7 inner and x8 outer loop counter, x9 second link. With C, x31 is a
# second scratch register for traps.
FREE = list(range(10, 32))
RR = "add sub sll slt sltu xor srl sra or and addw subw sllw srlw sraw".split()
RI = "addi slti sltiu xori ori andi addiw".split()
MD = "mul mulh mulhsu mulhu mulw div divu rem remu divw divuw remw remuw".split()
# Operands where multiply and divide have special cases
EDGES = [0, 1, 2, 3, 2**64 - 1, 2**64 - 2, 2**63, 2**63 - 1, 2**31, 2**31 - 1, 2**64 - 2**31, 2**32]
# Values around the limits of double and single precision (boxed)
FP_D = [s << 63 | x for s in (0, 1) for x in (
    0, 1, 2**52 - 1, 2**52, 2**52 + 1, 0x7FEF << 48 | 2**48 - 1, 0x7FF0 << 48, 0x7FF8 << 48, 0x7FF0 << 48 | 1,
    0x3FF0 << 48, 0x3FF0 << 48 | 1, 0x3FEF << 48 | 2**48 - 1, 0x3FF8 << 48, 0x4000 << 48, 0x3FE0 << 48,
    0x43E0 << 48, 0x43DF << 48 | 2**48 - 1, 0x43F0 << 48, 0x41E0 << 48, 0x41DFFFFFFFC00000, 0x41F0 << 48,
    0x47EFFFFFE0000000, 0x47EFFFFFF0000000, 0x3810 << 48, 0x380FFFFFE0000000, 0x36A0 << 48, 0x3690 << 48,
    0x3C90 << 48, 0x3CA0 << 48, 0x1FF0 << 48, 0x2000 << 48, 0x5FE0 << 48)]
FP_S = [0xFFFFFFFF << 32 | s << 31 | x for s in (0, 1) for x in (
    0, 1, 0x7FFFFF, 0x800000, 0x800001, 0x7F7FFFFF, 0x7F800000, 0x7FC00000, 0x7F800001, 0x3F800000, 0x3F800001,
    0x3F7FFFFF, 0x3FC00000, 0x3F000000, 0x5F000000, 0x5EFFFFFF, 0x4F000000, 0x4EFFFFFF, 0x4F800000, 0x5F800000,
    0x33000000, 0x33800000, 0x1F800000, 0x20000000, 0x5F7FFFFF)]
AMOS = "amoswap amoadd amoxor amoand amoor amomin amomax amominu amomaxu".split()
BR = "beq bne blt bge bltu bgeu".split()
LOADS = "lb lbu lh lhu lw lwu ld".split()
STORES = "sb sh sw sd".split()
# Trap unless there are compressed instructions
MISALIGNED = ("jalr DST, 2(x5)", "beq x0, x0, .+6", "bne x0, x0, .+6")
# Same cache set in twelve different pages: more than the eight ways.
# Page table entries: V R W X U A D without the global bit
S_ALL, U_ALL = 0xCF, 0xDF
# U mode runs the code at another address, since S mode may not execute its pages.
U_CODE = 0x40000000
# Offsets of other mappings of the data: 2 MiB and 1 GiB pages, the upper half
# of the address space, and two that always fault (not canonical, misaligned).
S_VIEWS = [0, 0, 0, U_CODE, U_CODE, 0x200000, 0x80200000, 0xC0000000, 0x80000000, 0xFFFFFFC000000000, 0x4000000000, 0x400000]
U_VIEWS = [U_CODE] * 3 + [U_CODE + 0x200000, U_CODE + 0x400000, 0, 0xC0000000]
# Functions in the data area, behind the 13 pages of data
XFUN = 13 * 4096
WINDOWS = [i * 4096 + 0x340 for i in range(12)] + [4096, 5 * 4096, 9 * 4096]  # page borders


class Gen:
    def __init__(self, seed, march, priv):
        self.su, self.irq, self.mode = priv != "m", priv == "irq", "m"
        self.vm = False  # translation is on in the lower modes
        isa = march.split("_")[0][4:].replace("g", "imafd")
        self.ext_a, self.ext_c, self.ext_f = ("a" in isa), ("c" in isa), ("d" in isa)
        self.r = random.Random(seed)
        self.out, self.labels = [], 0
        # Each program has its own mix, so some seeds stress one area.
        self.weights = [self.r.choice((1, 3, 8)) for _ in range(18)]
        self.weights[7] = self.r.choice((0, 0, 1))  # traps
        self.weights[8] = self.r.choice((0, 0, 1))  # CSR, fence
        self.weights[10] *= self.ext_a
        self.weights[11:16] = [w * self.su for w in self.weights[11:16]]
        self.weights[16] *= self.ext_c
        self.weights[17] *= 2 * self.ext_f
        # A small register pool gives long dependency chains.
        free = FREE[:-1] if self.ext_c else FREE
        self.regs = self.r.sample(free, self.r.choice((4, 8, len(free))))
        self.fregs = self.r.sample(range(32), self.r.choice((3, 6, 32)))
        self.windows = self.r.sample(WINDOWS, self.r.choice((1, 2, 12, 15)))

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
        self.option("norvc")  # all entries have 8 bytes
        self.out.append("1:")
        for _ in range(n):
            self.emit(f"addi {self.reg()}, {self.reg()}, {self.r.randint(-9, 9)}")
            self.emit(f"j {end}")
        self.option("rvc")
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
        if self.ext_c and r.random() < 0.6:
            if r.random() < 0.5:  # reserved
                self.emit(f".half {r.choice((0, 0x6101, 0x6581, 0x2005, 0x4002, 0x6002, 0x8002, 0x8000, 0x9c41, 0x9c7d)):#x}")
            elif self.mode == "m" and r.random() < 0.5:
                self.without_c()
            else:
                self.emit("li x5, 0x20000000")  # never mapped, no memory
                self.emit("la x1, 1f")  # where the handler goes after a fetch fault
                self.emit(r.choice(("jr 2(x5)", "c.jr x5", "jr 6(x5)")))
                self.out.append("1:")
            return
        # No ecall: the test environment uses it to end the program.
        self.emit(r.choice(("ebreak", ".word 0", ".word 0xffffffff", ".word 0x036b1cbb", f"ld {d}, 0(x5)",
                            f"sb {self.reg()}, 5(x5)", f"csrrw {d}, mhartid, x5",
                            f"csrr {d}, 0x5c0",
                            ".word 0x28b5352f",  # amocas.d
                            *(() if self.ext_c else MISALIGNED))).replace("DST", d))

    def without_c(self):
        """Switch C off, which has no effect if the pc is odd, and on again."""
        r = self.r
        self.option("norvc")
        aligned = r.random() < 0.7
        if aligned:
            self.emit(".align 2")
        self.emit("csrci misa, 4")
        self.emit(f"csrr {self.dst()}, misa")
        for _ in range(r.randint(1, 4)):
            if aligned and r.random() < 0.5:
                self.emit("li x5, 0x40000000")
                self.emit(r.choice((*MISALIGNED, ".word 0x00010505", ".word 0x85068082")).replace("DST", self.dst()))
            else:
                self.alu()
            if r.random() < 0.3 and not self.irq:
                self.emit(f"li x5, {r.getrandbits(32):#x}")
                self.emit("csrw mepc, x5")
                self.emit(f"csrr {self.dst()}, mepc")
        self.emit("csrsi misa, 4")
        if not self.irq:
            self.emit(f"csrr {self.dst()}, mepc")
        self.option("rvc")

    def freg(self):
        return f"f{self.r.choice(self.fregs)}"

    def fp(self):
        r = self.r
        if self.mode != "u" and r.random() < 0.8:
            self.emit("li x5, 0x6000")  # other code may have switched it off
            self.emit("csrs sstatus, x5")
        t = r.choice("sd")
        for _ in range(r.randint(2, 10)):
            k = r.random()
            if r.random() < 0.15:
                t = r.choice("sd")
            d, a, b, c = (self.freg() for _ in range(4))
            rm = r.choice(("", "", "", ", rne", ", rtz", ", rdn", ", rup", ", rmm"))
            if k < 0.12:
                x = r.choice(EDGES + [r.choice(FP_D), r.choice(FP_D), r.choice(FP_S), r.choice(FP_S), r.getrandbits(64)])
                self.emit(f"li x5, {x}")
                self.emit(f"fmv.{r.choice(('d.x', 'd.x', 'w.x'))} {d}, x5")
            elif k < 0.32:
                self.emit(f"f{r.choice(('add', 'sub', 'mul'))}.{t} {d}, {a}, {b}{rm}")
            elif k < 0.48:
                self.emit(f"f{r.choice(('madd', 'msub', 'nmadd', 'nmsub'))}.{t} {d}, {a}, {b}, {c}{rm}")
            elif k < 0.54:
                self.emit(r.choice((f"fdiv.{t} {d}, {a}, {b}{rm}", f"fsqrt.{t} {d}, {a}{rm}")))
            elif k < 0.62:
                self.emit(f"f{r.choice(('sgnj', 'sgnjn', 'sgnjx', 'min', 'max'))}.{t} {d}, {a}, {b}")
            elif k < 0.70:
                x = r.choice((f"f{r.choice(('eq', 'lt', 'le'))}.{t} {self.dst()}, {a}, {b}",
                              f"fclass.{t} {self.dst()}, {a}", f"fmv.x.{'w' if t == 's' else 'd'} {self.dst()}, {a}"))
                self.emit(x)
            elif k < 0.76:
                self.emit(f"fcvt.{r.choice(('w', 'wu', 'l', 'lu'))}.{t} {self.dst()}, {a}{rm or ', dyn'}")
            elif k < 0.81:
                i = r.choice(("w", "wu", "l", "lu"))
                self.emit(f"fcvt.{t}.{i} {d}, {self.src()}" + (rm if t == "s" or i[0] == "l" else ""))
            elif k < 0.84:
                self.emit(r.choice((f"fcvt.s.d {d}, {a}{rm}", f"fcvt.d.s {d}, {a}")))
            elif k < 0.93:
                where = self.address()
                for _ in range(r.randint(1, 3)):
                    self.emit(f"f{r.choice('ls')}{r.choice('wd')} {self.freg()}, {where}")
                    if r.random() < 0.4:
                        self.emit(f"{r.choice(STORES + LOADS)} {self.reg()}, {where}")
            elif k < 0.98:
                self.emit(r.choice((f"csrr {self.dst()}, fflags", f"csrr {self.dst()}, fcsr", f"frrm {self.dst()}",
                                    f"csrrw {self.dst()}, fflags, {self.src()}", f"csrrci {self.dst()}, fflags, {r.randrange(32)}",
                                    f"fsrmi {self.dst()}, {r.randrange(5)}", f"fsrmi {self.dst()}, {r.randrange(5)}",
                                    f"csrrw {self.dst()}, fcsr, {self.src()}")))
            elif k < 0.99:
                # Reserved: rounding modes, formats, register fields
                self.emit(f".word {r.choice((0x00a5d553, 0x02a5e553, 0x64a58553, 0x5825f553, 0x4005f553, 0xc035f553 | 1 << 22, 0x20a5b553, 0x28a5a553, 0xe0a58553, 0xf2059553, 0x06a5f553, 0x0ea5f54b)):#x}")
            else:
                self.emit(f"li x5, {r.choice((0, 0, 0x2000, 0x4000)):#x}")
                self.emit("csrrc x0, sstatus, x5" if self.mode != "u" else "fsflags x0")

    def option(self, name):
        if self.ext_c:
            self.emit(f".option {name}")

    def compressed(self):
        """Instructions that the assembler rarely picks by itself."""
        r = self.r
        low = [x for x in self.regs if x < 16] or [10, 11]
        for _ in range(r.randint(1, 8)):
            d, s = f"x{r.choice(low)}", f"x{r.choice(low)}"  # only x8 to x15 fit
            a, b = self.reg(), self.reg()
            imm, shift = r.choice([i for i in range(-32, 32) if i]), r.randrange(1, 64)
            k = r.randrange(9 if self.ext_f else 8)
            if k == 8:
                f, g = self.freg(), f"f{r.randrange(8, 16)}"
                self.emit(f"c.addi4spn {d}, x2, {4 * r.randrange(1, 256)}")
                self.emit(r.choice((f"c.fldsp {f}, {8 * r.randrange(64)}(x2)", f"c.fsdsp {f}, {8 * r.randrange(64)}(x2)",
                                    f"c.fld {g}, {8 * r.randrange(32)}({d})", f"c.fsd {g}, {8 * r.randrange(32)}({d})")))
            elif k == 0:
                self.emit(r.choice((f"c.addi {a}, {imm}", f"c.addiw {a}, {imm}", f"c.li {a}, {imm}",
                                    f"c.lui {a}, {imm % 32 or 1}", f"c.lui {a}, {0xfffe0 + imm % 32}",
                                    f"c.andi {d}, {imm}", "c.nop")))
            elif k == 1:
                self.emit(r.choice((f"c.srli {d}, {shift}", f"c.srai {d}, {shift}", f"c.slli {a}, {shift}")))
            elif k == 2:
                self.emit(f"c.{r.choice(('sub', 'xor', 'or', 'and', 'subw', 'addw'))} {d}, {s}")
            elif k == 3:
                self.emit(f"c.{r.choice(('mv', 'add'))} {a}, {b}")
            elif k == 4:  # x2 points to the data
                self.emit(r.choice((f"c.lwsp {a}, {4 * r.randrange(64)}(x2)", f"c.ldsp {a}, {8 * r.randrange(64)}(x2)",
                                    f"c.swsp {a}, {4 * r.randrange(64)}(x2)", f"c.sdsp {a}, {8 * r.randrange(64)}(x2)")))
            elif k == 5:
                self.emit(f"c.addi4spn {d}, x2, {4 * r.randrange(1, 256)}")
                self.emit(r.choice((f"c.lw {s}, {4 * r.randrange(32)}({d})", f"c.ld {s}, {8 * r.randrange(32)}({d})",
                                    f"c.sw {s}, {4 * r.randrange(32)}({d})", f"c.sd {s}, {8 * r.randrange(32)}({d})")))
            elif k == 6:
                n = 16 * r.choice([i for i in range(-31, 32) if i])
                self.emit(f"c.addi16sp x2, {n}")
                self.emit(f"c.sdsp {a}, {8 * r.randrange(64)}(x2)" if n > 0 else "c.nop")
                self.emit(f"c.addi16sp x2, {-n}")
            else:
                end = self.label()
                self.emit(f"{r.choice(('c.beqz', 'c.bnez'))} {d}, {end}" if r.random() < 0.8 else f"c.j {end}")
                for _ in range(r.randint(1, 3)):
                    self.alu()
                self.out.append(f"{end}:")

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
            self.option("norvc")
            self.out.append("1:")
            self.emit("addi x10, x10, 1")
            self.option("rvc")

    # ------------------------------------------------- S and U mode, PMP, CSRs
    def lower_mode(self):
        """Run a block in S or U mode and come back with an ECALL."""
        r = self.r
        if self.mode != "m":
            return self.alu()
        self.emit("csrci mstatus, 8")
        # MPP, and new values for SIE, SPIE, MPIE, TVM, TW and TSR
        self.emit("li x5, 0x7018a2")
        self.emit("csrc mstatus, x5")
        self.mode = r.choice("su")
        bits = r.choice((0, 0x2)) | r.choice((0, 0x20)) | r.choice((0, 0x80))
        bits |= r.choice((0, 0, r.randrange(8) << 20)) | (0x800 if self.mode == "s" else 0)
        if self.irq:
            bits &= ~0x400000
        self.tvm = bool(bits & 0x100000)
        if bits & 0x400000:  # with TSR the S handlers could not return
            self.emit("csrw medeleg, x0")
            self.emit("csrw mideleg, x0")
        self.emit(f"li x5, {bits:#x}")
        self.emit("csrs mstatus, x5")
        self.set_satp()
        self.jump_to_lower("mepc", "mret")
        self.view()
        self.block(r.randint(2, 12))
        if self.mode == "s" and r.random() < 0.4:
            self.emit("csrci sstatus, 2")
            self.emit("li x5, 0x100")
            self.emit("csrc sstatus, x5")
            if r.random() < 0.5 and not self.irq:
                self.emit("csrsi sstatus, 2")
            # With TSR the SRET traps, is skipped, and the block runs in S mode.
            self.mode = "s" if bits & 0x400000 else "u"
            self.jump_to_lower("sepc", "sret")
            self.view()
            self.block(r.randint(2, 8))
        self.emit("ecall")
        self.emit("la x2, data")
        self.emit("csrci mstatus, 8")  # MIE may have been on in the lower mode
        self.mode = "m"

    def jump_to_lower(self, epc, instr):
        there = self.label()
        if epc == "sepc":
            self.emit("csrci sstatus, 2")  # an interrupt would change it
        self.emit(f"la x5, {there}")
        if self.vm and self.mode == "u":
            self.emit(f"li x6, {U_CODE}")
            self.emit("add x5, x5, x6")
        self.emit(f"csrw {epc}, x5")
        self.emit(instr)
        self.out.append(f"{there}:")

    def set_satp(self):
        r = self.r
        self.vm = r.random() < 0.8
        if r.random() < 0.05:  # not a mode: no effect
            self.emit(f"li x5, {r.choice((1, 3, 7, 11, 15)) << 60 | r.getrandbits(60):#x}")
            self.emit("csrw satp, x5")
        if self.vm:
            self.emit("la x5, pt_root")
            self.emit("srli x5, x5, 12")
            self.emit(f"li x6, {8 << 60 | r.choice((0, r.getrandbits(16))) << 44:#x}")
            self.emit("or x5, x5, x6")
        self.emit(f"csrw satp, {'x5' if self.vm else 'x0'}")
        self.emit(f"csrr {self.dst()}, satp")

    def view(self):
        """Choose the mapping through which this mode sees the data."""
        self.emit("la x2, data")
        if self.vm:
            here = U_CODE if self.mode == "u" else 0  # LA is relative to the pc
            k = self.r.choice(U_VIEWS if self.mode == "u" else S_VIEWS)
            self.emit(f"li x5, {(k - here) % 2**64:#x}")
            self.emit("add x2, x2, x5")

    def leaf(self, flags):
        """Flags of a page table entry, mostly good ones."""
        r = self.r
        for bit in range(8):
            if r.random() < 0.08:
                flags ^= 1 << bit
        if r.random() < 0.1:
            flags &= ~6  # execute only: readable with MXR
        if r.random() < 0.03:
            flags |= 1 << r.randrange(54, 64)
        return flags | r.randrange(4) << 8

    def pte(self):
        """Map pages of the data again, in one or both 4 KiB mappings."""
        r = self.r
        if self.mode != "m":
            return self.csr()
        for _ in range(r.randint(1, 4)):
            self.map_page(r.randrange(14))
        self.emit(r.choice(("sfence.vma", "sfence.vma x0, x0")))

    def map_page(self, page):
        r = self.r
        k = r.random()
        # Stores must not reach the functions through a data page: without a
        # fence.i the core may still run the old code.
        to = page if k < 0.7 else min(r.randrange(14), (XFUN >> 12) - 1) if k < 0.95 else -0x30000
        if page == XFUN >> 12 and to >= 0:
            to = page  # anything else is no code
        for table, flags in r.choice(((("pt_s0", S_ALL), ("pt_u0", U_ALL)), (("pt_s0", S_ALL),),
                                      (("pt_u0", U_ALL),))):
            self.emit("la x5, data")
            self.emit("srli x4, x5, 2")
            self.emit(f"li x6, {((to << 10) + self.leaf(flags)) % 2**64:#x}")
            self.emit("add x4, x4, x6")
            # The table maps the 2 MiB around the data.
            self.emit("slli x5, x5, 43")
            self.emit("srli x5, x5, 52")
            self.emit(f"la x6, {table}")
            self.emit("add x5, x5, x6")
            self.emit(f"sd x4, {8 * page}(x5)")

    def tables(self):
        """Page tables. Entries that point to another table are filled in by
        setup_modes(), and those of the data by map_page()."""
        def table(name, entries, rest="0"):
            self.out.append(f"{name}:")
            last = 0
            for i in sorted(entries):
                self.emit(f".fill {i - last}, 8, {rest}")
                self.emit(f".dword {entries[i]:#x}")
                last = i + 1
            self.emit(f".fill {512 - last}, 8, {rest}")
        ram = 0x80000000 >> 2
        self.out.append("  .align 16")
        table("pt_root", {4: ram | self.leaf(S_ALL), 5: ram | 0x80000 | S_ALL, 6: ram | self.leaf(U_ALL)})
        for name, flags in (("s", S_ALL), ("u", U_ALL)):
            # [1] 2 MiB page; [2] the same with a misaligned address
            table(f"pt_{name}1", {1: ram | self.leaf(flags), 2: ram | 1 << 10 | flags})
            self.out += [f"pt_{name}0:", "  .set i, 0", "  .rept 512",
                         f"  .dword {ram:#x} + i * 0x400 + {flags:#x}", "  .set i, i + 1", "  .endr"]

    def csr(self):
        """Access a CSR; in S and U mode many of these trap."""
        r = self.r
        k = r.random()
        if self.mode == "m" and k < 0.15 and not self.irq:
            # Software-made interrupts, taken at once or in a lower mode
            self.emit(f"li x5, {r.choice((0x2, 0x20, 0x200, 0x22, 0x222)):#x}")
            self.emit("csrs mie, x5")
            self.emit("csrs mip, x5")
            if r.random() < 0.5:
                self.emit("csrsi mstatus, 8")
                self.alu()
                self.emit("csrci mstatus, 8")
        elif self.mode == "m" and k < 0.2 and not self.irq:
            self.emit("csrsi mie, 2")
            self.emit("csrsi mip, 2")
            self.emit("wfi")  # MIE is off: wakes up without a trap
            self.emit("csrci mip, 2")
        elif self.mode == "m" and k < 0.2:
            # The state of the external interrupt line must not get into mip.
            self.emit("li x5, 0x20")
            self.emit(f"csr{r.choice('sc')} mip, x5")
        elif self.mode == "m" and k < 0.3:
            # Load and store with the permissions and the mapping of another mode
            self.set_satp()
            self.emit("li x5, 0x1800")
            self.emit("csrc mstatus, x5")
            mpp = r.choice((0, 0x800, 0x1800))
            self.emit(f"li x5, {0x20000 | mpp:#x}")
            self.emit("csrs mstatus, x5")
            if self.vm and mpp != 0x1800:
                self.emit(f"li x5, {r.choice(S_VIEWS + U_VIEWS):#x}")
                self.emit("add x2, x2, x5")
            for _ in range(r.randint(1, 3)):
                self.mem()
            self.emit("li x5, 0x20000")
            self.emit("csrc mstatus, x5")
            self.emit("la x2, data")
        elif self.mode == "m" and k < 0.4:
            # Causes 8 and 9 stay in M mode: ECALL returns there.
            self.emit(f"li x5, {r.getrandbits(16) & 0xb0ff:#x}")
            self.emit("csrw medeleg, x5")
            self.emit(f"csrr {self.dst()}, medeleg")
            if not self.irq:
                self.emit(f"li x5, {r.getrandbits(12):#x}")
                self.emit("csrw mideleg, x5")
                self.emit(f"csrr {self.dst()}, mideleg")
        elif self.mode != "m" and k < 0.04:
            self.emit("csrr x5, satp")
            if r.random() < 0.3 and self.mode == "s":
                self.emit("li x5, 0")
                self.emit("la x2, data")  # other addresses may exist without mapping
                self.vm = self.vm and self.tvm  # with TVM the write traps
            self.emit("csrw satp, x5")
        elif self.mode != "m" and k < 0.2:
            self.emit(r.choice(("mret", ".word 0x120000f3", "sfence.vma", "sfence.vma x10, x11", f"csrr {self.dst()}, satp",
                                "wfi" if self.mode == "u" else "nop",
                                "sret" if self.mode == "u" else "nop")))
        elif k < 0.55:
            # Status fields that do not change the control flow
            self.emit(f"li x5, {r.getrandbits(32) & 0xc6000:#x}")
            self.emit(f"csrr{r.choice('sc')} x0, {r.choice(('sstatus', 'mstatus'))}, x5")
            if not self.irq:
                self.emit(f"csrr {self.dst()}, {r.choice(('sstatus', 'mstatus'))}")
        elif k < 0.7:
            self.emit(f"csrr {self.dst()}, {r.choice(('sie', 'misa', 'mie', 'tdata1'))}"
                      if self.mode != "m" else f"csrr {self.dst()}, {r.choice(('sie', 'mie', 'misa'))}")
        elif k < 0.75 and not self.irq:
            # Into x4: Spike's count differs by its boot code.
            self.emit(f"csrr x4, {r.choice(('instret', 'minstret'))}")
        elif k < 0.8:
            self.emit(f"csrw{'i' if self.mode == 'm' else ''} {r.choice(('mcounteren', 'scounteren'))}, "
                      + (str(r.randrange(8)) if self.mode == "m" else self.src()))
        else:
            names = ["sscratch", "senvcfg", "scounteren"]
            if self.mode == "m":
                names += ["menvcfg", "mcounteren"]
            if not self.irq:  # an interrupt changes these
                names += ["sepc", "stval", "scause"]
                names += ["mepc", "mtval", "mcause"] * (self.mode == "m")
            name = r.choice(names)
            self.emit(f"csrr{r.choice('wsc')} {self.dst()}, {name}, {self.src()}")
            self.emit(f"csrr {self.dst()}, {name}")

    def pmp(self):
        """Change the protection of a piece of the data area. Entry 0 stays off
        and all regions stay inside the data, so that code always runs."""
        r = self.r
        if self.mode != "m":
            return self.csr()
        for _ in range(r.randint(1, 3)):
            i = r.randrange(8)
            size = 1 << r.randint(6, 12)
            where = r.choice([max(w + d, 0) for w in self.windows for d in (-64, 0, 64)]
                             + [XFUN, XFUN + 64, XFUN + 128])
            self.emit(f"li x5, {where & -size}")
            self.emit("add x5, x5, x2")
            self.emit("srli x5, x5, 2")
            if r.random() < 0.6:
                self.emit(f"li x6, {(size >> 3) - 1}")
                self.emit("or x5, x5, x6")
            self.emit(f"csrw pmpaddr{i}, x5")
            self.emit(f"csrr {self.dst()}, pmpaddr{i}")
        cfg = 0
        for i in range(1, 8):
            mode = r.choice((0, 1, 1, 2, 3, 3))
            cfg |= (r.randrange(8) | mode << 3 | (r.random() < 0.02) << 7) << (8 * i)
        self.emit(f"li x5, {cfg:#x}")
        self.emit("csrw pmpcfg0, x5")
        self.emit(f"csrr {self.dst()}, pmpcfg0")

    def far_call(self):
        """Call code in the data area, which PMP may forbid to execute."""
        self.emit(f"li x5, {XFUN + 64 * self.r.randrange(4)}")
        self.emit("add x5, x5, x2")
        self.emit("jalr x1, 0(x5)")

    def skip_instr(self, m):
        """Move the return address behind the instruction that trapped."""
        lines = [f"csrr x4, {m}epc", "addi x4, x4, 4", f"csrw {m}epc, x4"]
        if self.ext_c:
            # Its length is read at the physical address, not at that of U mode.
            lines = [f"csrr x31, {m}epc", "slli x31, x31, 34", "srli x31, x31, 34",
                     "li x4, 0x80000000", "or x31, x31, x4", "lbu x31, 0(x31)", "andi x31, x31, 3",
                     "addi x31, x31, -3"]
            if m == "m":  # without C it is always 4
                lines += ["csrr x4, misa", "andi x4, x4, 4", "bnez x4, 1f", "li x31, 0", "1:"]
            lines += [f"csrr x4, {m}epc", "addi x4, x4, 2", "bnez x31, 1f", "addi x4, x4, 2", "1:",
                      f"csrw {m}epc, x4"]
        for line in lines:
            self.emit(line)

    def handlers(self):
        """Trap handlers for M and S mode. They may only change x4 and x31."""
        out = self.out
        self.option("norvc")  # C may be off
        for m in "ms":
            ret = f"{m}ret"
            out += ["  .align 8", f"{m}_table:"]
            for i in range(12):
                target = f"{m}_irq" if i else f"{m}_sync"
                # The testbench drops the line when the interrupt is taken.
                self.emit(ret if self.irq and i in (9, 11) else f"j {target}")
            out.append(f"{m}_irq:")
            self.emit("li x4, 0x222")
            if m == "s":  # S mode cannot clear every interrupt, but disable it
                self.emit("csrc sie, x4")
            self.emit(f"csrc {m}ip, x4")
            self.emit(ret)
            out.append(f"{m}_sync:")
            self.emit(f"csrr x4, {m}cause")
            self.emit(f"bltz x4, {m}_irq")
            self.emit("addi x4, x4, -1")
            self.emit(f"beqz x4, {m}_fetch")
            if m == "m":
                self.emit("addi x4, x4, -7")  # 8 and 9: ECALL from U and S
                self.emit("beqz x4, m_ecall")
                self.emit("addi x4, x4, -1")
                self.emit("beqz x4, m_ecall")
                self.emit("addi x4, x4, 8")
            self.emit("addi x4, x4, -11")  # fetch page fault
            self.emit(f"beqz x4, {m}_fetch")
            self.emit(f"csrr x4, {m}tval")
            if not self.irq:
                self.emit(f"csrr x4, {m}status")
            self.skip_instr(m)
            self.emit(ret)
            out.append(f"{m}_fetch:")
            self.emit(f"csrr x4, {m}tval")
            self.emit(f"csrw {m}epc, x1")
            self.emit(ret)
        out.append("m_ecall:")
        for line in ("li x4, 0x1800", "csrs mstatus, x4", "csrr x4, mepc", "addi x4, x4, 4",
                     # From the address in U mode to the physical one
                     "slli x4, x4, 34", "srli x4, x4, 34", "csrw mepc, x4", "li x4, 0x80000000",
                     "csrs mepc, x4", "mret"):
            self.emit(line)
        self.option("rvc")

    def setup_modes(self):
        r = self.r
        self.emit(f"la x5, m_table + {1 if self.irq else r.randrange(2)}")
        self.emit("csrw mtvec, x5")
        self.emit(f"la x5, s_table + {1 if self.irq else r.randrange(2)}")
        self.emit("csrw stvec, x5")
        # All regions start and end in the data. Its 64 KiB alignment keeps even
        # a NAPOT region from an arbitrary address away from the code.
        self.emit("srli x5, x2, 2")
        for i in range(8):
            self.emit(f"csrw pmpaddr{i}, x5")
        # Entry 8 opens everything else to S and U mode.
        self.emit("li x5, -1")
        self.emit("csrw pmpaddr8, x5")
        self.emit("li x5, 0x1f")
        self.emit("csrw pmpcfg2, x5")
        self.emit("csrw pmpcfg0, x0")
        for entry, to in (("pt_root + 2*8", "pt_s1"), ("pt_root + 3*8", "pt_u1"),
                          ("pt_root + 258*8", "pt_s1"), ("pt_s1", "pt_s0"), ("pt_u1", "pt_u0")):
            self.emit(f"la x5, {to}")
            self.emit("srli x5, x5, 2")
            self.emit("ori x5, x5, 1")
            self.emit(f"la x6, {entry}")
            self.emit("sd x5, 0(x6)")
        for page in range(14):
            if r.random() < 0.6:
                self.map_page(page)
        self.emit(f"li x5, {r.getrandbits(16) & 0xb0ff:#x}")
        self.emit("csrw medeleg, x5")
        if self.irq:
            self.emit("li x5, 0x200")
            self.emit("csrw mideleg, x5")
            self.emit("li x5, 0xa00")
            self.emit("csrw mie, x5")

    def block(self, n):
        kinds = (self.alu, self.mem, self.skip, self.call, self.table_jump, self.jump, self.alu,
                 self.trap, self.system, self.muldiv, self.atomic, self.lower_mode, self.csr,
                 self.pmp, self.far_call, self.pte, self.compressed, self.fp)
        for _ in range(n):
            # Mode changes in M mode need MIE off, or an interrupt changes MPP.
            on = self.irq and self.mode == "m" and self.r.random() < 0.7
            kind = self.r.choices(kinds, self.weights)[0]
            if on and kind in (self.alu, self.mem, self.skip, self.call, self.table_jump, self.jump,
                               self.trap, self.muldiv, self.atomic, self.far_call, self.compressed, self.fp):
                self.emit("csrsi mstatus, 8")
                kind()
                self.emit("csrci mstatus, 8")
            else:
                kind()

    def program(self):
        r = self.r
        self.out += ['#include "riscv_test.h"', '#include "test_macros.h"', "RVTEST_RV64M",
                     "RVTEST_CODE_BEGIN"]
        self.emit("la x2, data")
        self.emit("li x3, 2")
        if self.su:
            self.setup_modes()
        for x in FREE:
            self.emit(f"li x{x}, {r.choice((r.getrandbits(64), r.getrandbits(8), 0, 2**64 - 1))}")
        if self.ext_f:
            self.emit("li x5, 0x6000")
            self.emit("csrs mstatus, x5")
            for i in range(32):
                self.emit(f"li x5, {r.choice((r.getrandbits(64), r.choice(FP_D), r.choice(FP_S)))}")
                self.emit(f"fmv.d.x f{i}, x5")
        for _ in range(r.randint(1, 3)):
            self.emit(f"li x8, {r.randint(2, 5 if self.su else 12)}")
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
        if self.su:
            self.emit("la x5, trap_vector")
            self.emit("csrw mtvec, x5")
        # Read everything back, so a wrong byte in memory shows in the trace.
        for w in self.windows:
            self.emit(f"li x5, {w - 48}")
            self.emit("add x5, x5, x2")
            for i in range(0, 176, 8):
                self.emit(f"ld x10, {i}(x5)")
        if self.ext_c:  # and what is written relative to x2
            for i in range(0, 1536, 8):
                self.emit(f"ld x10, {i}(x2)")
        self.emit("RVTEST_PASS")
        for i in range(4):
            for name, link in ((f"f{i}", "x1"), (f"f{i}b", "x9")):
                self.out.append(f"{name}:")
                for _ in range(r.randint(0, 6)):
                    r.choice((self.alu, self.alu, self.mem, self.muldiv))()
                self.emit(f"jr {link}")
        if self.su:
            self.handlers()
        # Skip the trapping instruction. x4 and x6 are free for the handler.
        self.out += ["  .align 2", "  .globl mtvec_handler", "mtvec_handler:"]
        for line in ("csrr x4, mcause", "csrr x4, mtval", "csrr x4, mepc", "addi x4, x4, 4",
                     "csrw mepc, x4", "mret"):
            self.emit(line)
        self.out += ["RVTEST_CODE_END", "  .data", "RVTEST_DATA_BEGIN", "  TEST_DATA",
                     "  .align 16", "data:"]
        words = ", ".join(f"{r.getrandbits(64):#x}" for _ in range(64))
        self.out += [f"  .dword {words}"] * (13 * 8)
        for i in range(4):  # at XFUN
            self.out += ["  .align 6", f"  addi x{10 + i}, x{10 + i}, {i + 1}", "  jr x1"]
        if self.su:
            self.tables()
        self.out.append("RVTEST_DATA_END")
        return "\n".join(self.out) + "\n"


if __name__ == "__main__":
    sys.stdout.write(Gen(int(sys.argv[1]), *sys.argv[2:4]).program())
