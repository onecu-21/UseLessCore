#!/usr/bin/env python3
"""Random GPU program for a seed, as assembly: rand_gen.py SEED > out.s

The threads of a warp take different ways through branches and loops. They read
and write their own memory and a small shared one, and some of them cause faults.
The program checks nothing itself; the testbench compares every step."""
import random
import sys

seed = int(sys.argv[1])
r = random.Random(seed)
out = []
labels = 0
may_fault = seed % 4 == 0
floats = r.choice([0, 0.3, 0.6])
# r0: own memory, r1: shared memory, r2 to r4: loop counters, r5: for addresses
REGS = [f"r{i}" for i in range(6, r.choice([12, 24, 64]))]
INT = "iadd isub imul imulh umulh and or xor shl shr asr imin imax umin umax".split()
DIV = "idiv udiv irem urem".split()
FLT = "fadd fmul fmin fmax".split()
COND = "eq ne lt le gt ge".split()


def label():
    global labels
    labels += 1
    return f"L{labels}"


def emit(s, guard=0.15):
    g = f"({r.choice(['', '!'])}p{r.randrange(1, 4)}) " if r.random() < guard else ""
    out.append("  " + g + s)


def reg():
    return r.choice(REGS)


def src(signs=False):
    s = r.choice(REGS + ["r0", "r1"])
    if signs and r.random() < 0.3:
        s = r.choice(["-", "|", "-|"]) + s
        if "|" in s:
            s += "|"
    return s


def value(fp):
    if fp:
        return r.choice([r.getrandbits(32), r.getrandbits(23), 0x7F800000, 0x3F800000 + r.getrandbits(24), 0x80000000, 0x7FC00000,
                         r.getrandbits(31) & 0x40FFFFFF, 0x3F800000, 0xBF000000, 0x00800000 + r.getrandbits(24)])
    return r.choice([r.getrandbits(32), r.randrange(-4, 40) & 0xFFFFFFFF, 1 << r.randrange(32), r.randrange(4096)])


def two(fp):
    if r.random() < 0.3:
        return f"{src()}, #{value(fp)}"
    signs = fp or r.random() < 0.1
    return f"{src(signs)}, {src(signs)}"


def three(fp):
    if r.random() < 0.3:
        return f"{src()}, #{value(fp)}, {src()}"
    c = src()
    return f"{src(fp)}, {src(fp)}, {'-' if fp and r.random() < 0.3 else ''}{c}"


def compare(dst, fp):
    op = "fcmp" if fp else r.choice(["icmp", "ucmp"])
    return f"{op}.{r.choice(COND)} {dst}, {two(fp)}"


def memory():
    size, loads = r.choice([(1, ["b", "bu"]), (2, ["h", "hu"]), (4, ["w"]), (4, ["w"]), (4, ["w"])])
    base, off = r.choice(["r0", "r0", "r1"]), r.randrange(0, 256, size)
    if r.random() < 0.5:  # an address that depends on the thread
        out.append(f"  and r5, {src()}, #{256 - size}")
        if may_fault and r.random() < 0.03:
            out.append(f"  and r5, {src()}, #255")
        out.append(f"  iadd r5, r5, {base}")
        base, off = "r5", 0
    if r.random() < 0.55:
        emit(f"ld.{r.choice(loads)} {reg()}, [{base}+{off}]")
    else:
        emit(f"st.{loads[0]} {src()}, [{base}+{off}]")


def straight(n):
    for _ in range(n):
        k = r.random()
        if r.random() < floats:
            if k < 0.35:
                emit(f"{r.choice(FLT)} {reg()}, {two(True)}")
            elif k < 0.6:
                emit(f"fma {reg()}, {three(True)}")
            elif k < 0.66:
                emit(f"fdiv {reg()}, {two(True)}")
            elif k < 0.7:
                emit(f"fsqrt {reg()}, {src(True)}")
            elif k < 0.8:
                emit(f"{r.choice(['i2f', 'u2f'])} {reg()}, {src()}")
            elif k < 0.9:
                emit(f"{r.choice(['f2i', 'f2u'])}.{r.choice(['rn', 'rz', 'rd', 'ru'])} {reg()}, {src(True)}")
            else:
                emit(f"fset.{r.choice(COND)} {reg()}, {two(True)}")
        elif k < 0.35:
            emit(f"{r.choice(INT)} {reg()}, {two(False)}")
        elif k < 0.42:
            emit(f"imad {reg()}, {three(False)}")
        elif k < 0.46:
            emit(f"{r.choice(DIV)} {reg()}, {two(False)}")
        elif k < 0.5:
            emit(f"{r.choice(['iset', 'uset'])}.{r.choice(COND)} {reg()}, {two(False)}")
        elif k < 0.56:
            emit(compare(f"p{r.randrange(1, 4)}", r.random() < floats))
        elif k < 0.62:
            emit(f"sel.{r.choice(['', '!'])}p{r.randrange(1, 4)} {reg()}, {two(False)}")
        elif k < 0.68:
            emit(f"mov {reg()}, " + (f"#{value(False)}" if r.random() < 0.5 else src(True)))
        elif k < 0.71:
            emit(f"movs {reg()}, {r.choice(['thread', 'thread', 'arg', 'count', 'hart', 'cycle' if r.random() < 0.1 else 'thread'])}")
        elif k < 0.72:
            emit("nop")
        else:
            memory()


def branch(target):
    p = r.randrange(1, 4)
    if r.random() < 0.6:  # depends on single bits, so both ways are likely
        out.append(f"  and r5, {src()}, #{r.choice([1, 2, 3, 4, 8, 16])}")
        out.append(f"  icmp.{r.choice(['eq', 'ne'])} p{p}, r5, #0")
    else:
        out.append("  " + compare(f"p{p}", r.random() < floats))
    out.append(f"  ({r.choice(['', '!'])}p{p}) br {target}")


def block(depth, loops):
    for _ in range(r.randrange(1, 4)):
        straight(r.randrange(1, 9))
        k = r.random()
        if depth == 0:
            continue
        if k < 0.4:
            a, b = label(), label()
            branch(a)
            block(depth - 1, loops)
            if r.random() < 0.6:
                out.append(f"  br {b}")
                out.append(f"{a}:")
                block(depth - 1, loops)
                out.append(f"{b}:")
            else:
                out.append(f"{a}:")
        elif k < 0.7 and loops < 3:
            c, top, end = f"r{2 + loops}", label(), label()
            out.append(f"  and {c}, {src()}, #3")
            if r.random() < 0.5:
                out.append(f"  iadd {c}, {c}, #{r.randrange(1, 4)}")
            out.append(f"{top}:")
            out.append(f"  iadd {c}, {c}, #-1")
            out.append(f"  icmp.lt p1, {c}, #0")
            out.append(f"  (p1) br {end}")
            block(depth - 1 if loops == 0 else 0, loops + 1)
            if r.random() < 0.3:
                branch(end)
            out.append(f"  br {top}")
            out.append(f"{end}:")
        elif k < 0.75 and loops == 0:
            out.append(f"  and r5, {src()}, #7")
            out.append("  icmp.eq p2, r5, #0")
            out.append("  (p2) exit")
        elif k < 0.79 and may_fault:
            a = label()
            out.append(f"  and r5, {src()}, #3")
            out.append("  icmp.ne p3, r5, #0")
            out.append(f"  (p3) br {a}")
            out.append(r.choice(["  .word 0, 0", f"  .word {r.getrandbits(32)}, {r.getrandbits(32)}", "  .word 46, 0", "  .word 19, 0", "  .word 0x40000013, 5", "  .word 0x30000015, 0", "  .word 0x18000028, 0", "  ld.w r6, [r1+2]",
                                 "  st.h r6, [r1+1]", "  ld.b r6, [r5]", "  st.w r6, [r5+0x90000000]", "  .word 42, 12",
                                 "  .word 0x4000002a, 8", "  .word 42, 0x20000000", "  .word 0x80000001, 0", "  .word 1, 0x800"]))
            out.append(f"{a}:")


threads = r.choice([1, 7, 64, 65, 130, 256, 300])
print(f"main:\n  movs r6, thread\n  shl r0, r6, #8\n  iadd r0, r0, #own\n  mov r1, #shared")
for x in REGS:
    if r.random() < 0.5:
        out.append(f"  mov {x}, #{value(r.random() < floats)}")
    else:
        out.append(f"  movs {x}, thread")
        out.append(f"  imul {x}, {x}, #{r.getrandbits(32) | 1}")
for _ in range(3):
    block(3, 0)
out.append("  exit")
print("\n".join(out))
print(f"""  .align 64
launches: .word main, {threads}, 0, {r.getrandbits(32)}, main, {r.choice([1, 64, 90])}, 0, launches, 0
  .align 256
shared: .word {', '.join(str(value(r.random() < floats)) for _ in range(64))}
own: .space {256 * 400}""")
