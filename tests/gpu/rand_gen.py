#!/usr/bin/env python3
"""Random GPU program for a seed, as assembly: rand_gen.py SEED > out.S

The threads of a warp take different ways through branches, loops and calls. They
read and write their own memory and a small shared one, and some of them cause
faults. The program checks nothing itself; the testbench compares every step."""
import random
import sys

seed = int(sys.argv[1])
r = random.Random(seed)
OUT = []
REGS = [f"x{i}" for i in list(range(5, 8)) + list(range(10, 32)) if i not in (8, 9, 18, 19, 20)]
# x8: own memory, x9: shared memory, x18-x20: loop counters, x1: return address
RRR = "add sub sll slt sltu xor srl sra or and mul mulh mulhsu mulhu".split()
DIV = "div divu rem remu".split()
IMM = "addi slti sltiu xori ori andi".split()
SHIFT = "slli srli srai".split()
FMA = "fmadd.s fmsub.s fnmsub.s fnmadd.s".split()
FRR = "fadd.s fsub.s fmul.s fadd.s fmul.s".split()
FNR = "fsgnj.s fsgnjn.s fsgnjx.s fmin.s fmax.s".split()
MODES = ["rne", "rtz", "rdn", "rup", "rmm", "dyn", "dyn"]
labels = 0
may_fault = seed % 4 == 0
use_fp = seed % 3 != 0


def label():
    global labels
    labels += 1
    return f"L{labels}"


def emit(s):
    OUT.append("  " + s)


def reg():
    return r.choice(REGS)


def src():
    return r.choice(REGS + ["x0", "x8", "x9"])


def memory():
    size, op_l, op_s = r.choice([(1, ["lb", "lbu"], "sb"), (2, ["lh", "lhu"], "sh"), (4, ["lw"], "sw"), (4, ["lw"], "sw")])
    base = r.choice(["x8", "x8", "x9"])
    if r.random() < 0.5:
        off, at = r.randrange(0, 256, size), base
    else:  # an address that depends on the thread
        at, off = "x7", 0
        emit(f"andi x7, {src()}, {256 - size}")
        emit(f"add x7, x7, {base}")
    if may_fault and r.random() < 0.02:
        emit(f"andi x6, {src()}, 1")
        emit(f"add x7, {at}, x6")
        at = "x7"
    if r.random() < 0.55:
        emit(f"{r.choice(op_l)} {r.choice(REGS + ['x0'])}, {off}({at})")
    else:
        emit(f"{op_s} {src()}, {off}({at})")


def freg():
    return f"f{r.randrange(32)}"


def rmode():
    return ", " + r.choice(MODES)


def floating():
    k = r.random()
    if k < 0.3:
        emit(f"{r.choice(FRR)} {freg()}, {freg()}, {freg()}{rmode()}")
    elif k < 0.5:
        emit(f"{r.choice(FMA)} {freg()}, {freg()}, {freg()}, {freg()}{rmode()}")
    elif k < 0.6:
        emit(f"{r.choice(FNR)} {freg()}, {freg()}, {freg()}")
    elif k < 0.65:
        emit(f"fdiv.s {freg()}, {freg()}, {freg()}{rmode()}" if r.random() < 0.5 else f"fsqrt.s {freg()}, {freg()}{rmode()}")
    elif k < 0.73:
        emit(f"{r.choice(['fcvt.s.w', 'fcvt.s.wu'])} {freg()}, {src()}{rmode()}" if r.random() < 0.6 else f"fmv.w.x {freg()}, {src()}")
    elif k < 0.81:
        emit(f"{r.choice(['feq.s', 'flt.s', 'fle.s'])} {reg()}, {freg()}, {freg()}")
    elif k < 0.88:
        emit(f"{r.choice(['fcvt.w.s', 'fcvt.wu.s'])} {reg()}, {freg()}{rmode()}" if r.random() < 0.6
             else f"{r.choice(['fmv.x.w', 'fclass.s'])} {reg()}, {freg()}")
    else:
        emit(f"{r.choice(['flw', 'fsw'])} {freg()}, {r.randrange(0, 256, 4)}({r.choice(['x8', 'x9'])})")


def straight(n):
    for _ in range(n):
        k = r.random()
        if use_fp and r.random() < 0.45:
            floating()
        elif k < 0.35:
            emit(f"{r.choice(RRR)} {reg()}, {src()}, {src()}")
        elif k < 0.55:
            emit(f"{r.choice(IMM)} {reg()}, {src()}, {r.randrange(-2048, 2048)}")
        elif k < 0.62:
            emit(f"{r.choice(SHIFT)} {reg()}, {src()}, {r.randrange(32)}")
        elif k < 0.67:
            emit(f"{r.choice(['lui', 'auipc'])} {reg()}, {r.randrange(1 << 20)}")
        elif k < 0.71:
            emit(f"{r.choice(DIV)} {reg()}, {src()}, {src()}")
        elif k < 0.73:
            emit(f"csrr {reg()}, {r.choice(['0xcc0', '0xcc0', '0xcc1', '0xcc2', '0xf14'])}")
        elif k < 0.74:
            emit("fence")
        else:
            memory()


def branch(target):
    op = r.choice("beq bne blt bge bltu bgeu".split())
    if r.random() < 0.6:  # depends on single bits, so both ways are likely
        emit(f"andi x5, {src()}, {r.choice([1, 2, 3, 4, 8, 16])}")
        emit(f"{r.choice(['beq', 'bne'])} x5, x0, {target}")
    else:
        emit(f"{op} {src()}, {src()}, {target}")


def block(depth, loops, calls):
    for _ in range(r.randrange(1, 4)):
        straight(r.randrange(1, 7))
        k = r.random()
        if depth == 0:
            continue
        if k < 0.35:
            a, b = label(), label()
            branch(a)
            block(depth - 1, loops, calls)
            if r.random() < 0.6:
                emit(f"j {b}")
                OUT.append(f"{a}:")
                block(depth - 1, loops, calls)
                OUT.append(f"{b}:")
            else:
                OUT.append(f"{a}:")
        elif k < 0.6 and loops < 3:
            c, top, out = f"x{18 + loops}", label(), label()
            emit(f"andi {c}, {src()}, 3")
            if r.random() < 0.5:
                emit(f"addi {c}, {c}, {r.randrange(1, 4)}")
            OUT.append(f"{top}:")
            emit(f"addi {c}, {c}, -1")
            emit(f"bltz {c}, {out}")
            block(depth - 1 if loops == 0 else 0, loops + 1, calls)
            if r.random() < 0.3:
                branch(out)
            emit(f"j {top}")
            OUT.append(f"{out}:")
        elif k < 0.8 and calls:
            if r.random() < 0.5:
                emit(f"call {r.choice(calls)}")
            else:  # each thread may call another function
                emit(f"andi x5, {src()}, 12")
                emit("la x6, table")
                emit("add x5, x5, x6")
                emit("lw x5, 0(x5)")
                emit("jalr x5")
        elif k < 0.84 and loops == 0:
            a = label()
            emit(f"andi x5, {src()}, 7")
            emit(f"bnez x5, {a}")
            emit("ecall")
            OUT.append(f"{a}:")
        elif k < 0.86 and may_fault:
            a = label()
            emit(f"andi x5, {src()}, 3")
            emit(f"bnez x5, {a}")
            emit(r.choice([".word 0", ".word 0xffffffff", "ebreak", "csrw 0xcc0, x5", "jalr x0, 2(x9)", "jalr x0, 0(x5)", "lw x5, 0(x0)",
                           "sw x5, 0(x0)", ".word 0x4000d013", "lui x5, 0x90000", "la x5, L1\n  addi x5, x5, 2\n  jalr x5"]))
            OUT.append(f"{a}:")


threads = r.choice([1, 7, 64, 65, 100, 130, 200])
print(f"  .text\n  .globl test_main\ntest_main:\n  la x8, own\n  slli x5, a0, 8\n  add x8, x8, x5\n  la x9, shared")
emit("mv x31, a0")
for x in REGS:
    if r.random() < 0.5:
        emit(f"li {x}, {r.choice([r.getrandbits(32), r.randrange(-4, 5), 1 << r.randrange(32)])}")
    else:
        emit(f"li {x}, {r.getrandbits(32) | 1}")
        emit(f"mul {x}, {x}, a0" if x != "x10" else "csrr x10, 0xcc0")
if use_fp:
    for i in range(32):
        v = r.choice([r.getrandbits(32), r.getrandbits(23), 0x7F800000, 0x3F800000 + r.getrandbits(24), r.getrandbits(31) & 0x40FFFFFF, 0x80000000, 0x7FC00000])
        emit(f"li x5, {v}")
        if r.random() < 0.4:
            emit("add x5, x5, a0")
        emit(f"fmv.w.x f{i}, x5")
funcs = [f"func{i}" for i in range(4)]
OUT.append("L0:")
for _ in range(3):
    block(3, 0, funcs)
emit("ecall")
for f in funcs:
    OUT.append(f"{f}:")
    straight(r.randrange(1, 6))
    a = label()
    branch(a)
    straight(r.randrange(1, 6))
    OUT.append(f"{a}:")
    emit("ret")
OUT.append("L_end:")
print("\n".join(OUT))
if labels == 0:
    print("L1: nop")
print(f"""  .data
  .balign 256
  .globl launches
launches: .word test_main, {threads}, 0, test_main, {r.choice([1, 64, 90])}, 0, 0
table: .word {', '.join(funcs)}
  .balign 256
shared: .word {', '.join(str(r.getrandbits(32)) for _ in range(64))}
  .bss
  .balign 256
own: .space 256*{threads + 90}""")
