#!/usr/bin/env python3
"""Assembler for the GPU: gasm.py program.s -o program.gbin

A line is `label:`, a directive or an instruction:

    (p1)  iadd    r1, r2, #5        only for threads with p1 set, (!p1) without
          fma     r3, -r1, |r2|, r4
          icmp.lt p1, r2, #10       eq ne lt le gt ge
          sel.p1  r1, r2, r3        r2 if p1, else r3; also sel.!p1
          ld.w    r1, [r2+8]        b h w bu hu
          st.b    r1, [r2]
          movs    r1, thread        thread arg count hart cycle
          f2i.rz  r1, r2            rn rz rd ru
          br      label
          exit
    .word 1, 0x20, 1.5f, label      .align 64      .space 256
    .macro name x, y ... .endm      \\x is the first operand
    .include "file"                 next to the program

`#` starts an immediate operand (a number, 1.5f, a label) and `;` a comment. The output has
the image and the symbols: see write_image."""
import argparse
import pathlib
import re
import struct

BASE = 0x80000000
OPS = {n: i for i, n in enumerate(
    "bad mov sel iadd isub imul imulh umulh imad and or xor shl shr asr imin imax umin umax icmp ucmp iset uset fcmp "
    "fset fadd fmul fma fmin fmax f2i f2u i2f u2f fdiv fsqrt idiv udiv irem urem ld st br exit movs nop".split())}
ARGS = {**dict.fromkeys("mov f2i f2u i2f u2f fsqrt".split(), 1), "imad": 3, "fma": 3}
CONDS = {n: i for i, n in enumerate("eq ne lt le gt ge".split())}
SIZES = {"b": 0, "h": 1, "w": 2, "bu": 4, "hu": 5}
ROUND = {"rn": 0, "rz": 1, "rd": 2, "ru": 3}
SPECIAL = {n: i for i, n in enumerate("thread arg count hart cycle".split())}


class AsmError(Exception):
    pass


def encode(op, dst=0, src=(), sub=0, guard=0, imm=None, neg=0, absolute=0):
    """An instruction as a number. src: numbers of the registers; with an immediate, which is the
    second operand, the registers of the first and the third one."""
    s = list(src) + [0, 0, 0]
    w = OPS[op] | guard << 6 | dst << 9 | s[0] << 15 | s[1] << 21 | sub << 27
    if imm is not None:
        return w | (0 if op in ("ld", "st", "br") else 1 << 30) | (imm & 0xFFFFFFFF) << 32
    return w | s[2] << 32 | neg << 38 | absolute << 41


def number(t, symbols):
    t = t.strip()
    if re.fullmatch(r"-?(0x[0-9a-fA-F]+|\d+)", t):
        return int(t, 0) & 0xFFFFFFFF
    if re.fullmatch(r"-?(\d+\.?\d*([eE][-+]?\d+)?|inf|nan)f", t):
        return struct.unpack("<I", struct.pack("<f", float(t[:-1])))[0]
    m = re.fullmatch(r"([A-Za-z_.$][\w.$]*)([-+]\d+)?", t)
    if m and m[1] in symbols:
        return symbols[m[1]] + int(m[2] or 0) & 0xFFFFFFFF
    raise AsmError(f"unknown value {t}")


def reg(t):
    m = re.fullmatch(r"r(\d+)", t)
    if not m or int(m[1]) > 63:
        raise AsmError(f"not a register: {t}")
    return int(m[1])


def predicate(t):
    m = re.fullmatch(r"(!?)p([1-3])", t)
    if not m:
        raise AsmError(f"not a predicate: {t}")
    return (4 if m[1] else 0) | int(m[2])


def instruction(text, pc, symbols):
    guard = 0
    m = re.match(r"\((!?p\d)\)\s*(.*)", text)
    if m:
        guard, text = predicate(m[1]), m[2]
    name, _, rest = text.partition(" ")
    op, _, suffix = name.partition(".")
    if op not in OPS or op == "bad":
        raise AsmError(f"unknown instruction {op}")
    a = [x.strip() for x in rest.split(",")] if rest.strip() else []
    if op in ("exit", "nop"):
        return encode(op, guard=guard)
    if op == "br":
        return encode(op, guard=guard, imm=number(a[0], symbols) - pc)
    if op == "movs":
        return encode(op, reg(a[0]), sub=SPECIAL[a[1]], guard=guard)
    if op in ("ld", "st"):
        m = re.fullmatch(r"\[\s*(r\d+)\s*(?:([-+])\s*([\w.$]+(?:[-+]\d+)?))?\s*\]", a[1])
        if not m:
            raise AsmError(f"bad address {a[1]}")
        off = number(m[3], symbols) * (-1 if m[2] == "-" else 1) if m[3] else 0
        r = reg(a[0])
        return encode(op, r if op == "ld" else 0, [reg(m[1]), r if op == "st" else 0], SIZES[suffix], guard, off)
    sub = 0
    if op in ("icmp", "ucmp", "fcmp", "iset", "uset", "fset"):
        sub = CONDS[suffix]
    elif op in ("f2i", "f2u"):
        sub = ROUND[suffix or "rz"]
    elif op == "sel":
        sub = predicate(suffix)
    dst = predicate(a[0]) if op in ("icmp", "ucmp", "fcmp") else reg(a[0])
    if len(a) != 1 + ARGS.get(op, 2):
        raise AsmError(f"{op} needs {ARGS.get(op, 2)} operands")
    src, imm, neg, absolute = [], None, 0, 0
    for i, t in enumerate(a[1:]):
        if t.startswith("#"):
            if i != 1 and not (op == "mov" and i == 0):
                raise AsmError("only the second operand can be immediate")
            imm = number(t[1:], symbols)
            continue
        if t.startswith("-"):
            neg |= 1 << i
            t = t[1:].strip()
        if t.startswith("|") and t.endswith("|") and i < 2:
            absolute |= 1 << i
            t = t[1:-1].strip()
        src.append(reg(t))
    if imm is not None and (neg or absolute):
        raise AsmError("no signs together with an immediate operand")
    if op == "mov" and imm is not None:
        src = [0]
    return encode(op, dst, src, sub, guard, imm, neg, absolute)


def expand(text, folder, macros, depth=0):
    """Numbered lines without macros and includes."""
    if depth > 20:
        raise AsmError("macros or includes without an end")
    name = None
    for n, line in enumerate(text.splitlines(), 1):
        words = line.split(";")[0].split(None, 1)
        first, rest = (words + ["", ""])[:2]
        if name:
            if first == ".endm":
                name = None
            else:
                macros[name][1].append(line)
        elif first == ".macro":
            name, _, params = rest.partition(" ")
            macros[name.strip()] = ([p.strip() for p in params.split(",") if p.strip()], [])
            name = name.strip()
        elif first == ".include":
            yield from expand((folder / rest.strip().strip('"')).read_text(), folder, macros, depth + 1)
        elif first in macros:
            params, body = macros[first]
            args = [x.strip() for x in rest.split(",")] if rest.strip() else []
            if len(args) != len(params):
                raise AsmError(f"line {n}: {first} needs {len(params)} operands")
            body = "\n".join(body)
            for p, x in zip(params, args):
                body = re.sub(rf"\\{p}\b", lambda _: x, body)
            for _, l in expand(body, folder, macros, depth + 1):
                yield n, l
        else:
            yield n, line


def assemble(text, base=BASE, folder=pathlib.Path()):
    """Returns the image and the symbols."""
    symbols, lines, pc = {}, [], base
    for number_, line in expand(text, folder, {}):
        line = line.split(";")[0].strip()
        while True:
            m = re.match(r"([A-Za-z_.$][\w.$]*):\s*(.*)", line)
            if not m:
                break
            if m[1] in symbols:
                raise AsmError(f"line {number_}: {m[1]} twice")
            symbols[m[1]], line = pc, m[2]
        if not line:
            continue
        d, _, rest = line.partition(" ")
        if d == ".align":
            pc += -pc % int(rest, 0)
        elif d == ".space":
            lines.append((number_, pc, d, int(rest, 0)))
            pc += int(rest, 0)
        elif d == ".word":
            lines.append((number_, pc, d, rest))
            pc += 4 * (rest.count(",") + 1)
        else:
            if pc % 8:
                raise AsmError(f"line {number_}: instruction at {pc:x}")
            lines.append((number_, pc, "", line))
            pc += 8
    image = bytearray(pc - base)
    for number_, at, kind, rest in lines:
        try:
            if kind == ".word":
                data = b"".join(struct.pack("<I", number(x, symbols)) for x in rest.split(","))
            elif kind == "":
                data = struct.pack("<Q", instruction(rest, at, symbols))
            else:
                continue
        except (AsmError, KeyError, IndexError) as e:
            raise AsmError(f"line {number_}: {rest}: {e}") from None
        image[at - base:at - base + len(data)] = data
    return bytes(image), symbols


def write_image(path, image, symbols, base=BASE):
    """Text lines "GBIN base size symbols", one "address name" for each symbol, then the image."""
    with open(path, "wb") as f:
        f.write(f"GBIN {base:x} {len(image)} {len(symbols)}\n".encode())
        for n, a in symbols.items():
            f.write(f"{a:x} {n}\n".encode())
        f.write(image)


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("source")
    p.add_argument("-o", required=True)
    a = p.parse_args()
    try:
        with open(a.source) as f:
            write_image(a.o, *assemble(f.read(), folder=pathlib.Path(a.source).parent))
    except AsmError as e:
        raise SystemExit(f"{a.source}: {e}")
