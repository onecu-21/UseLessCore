#!/usr/bin/env python3
"""Check rv_cexp against the GNU tools, for every 16-bit instruction.

The expansion is disassembled and assembled again with compression allowed,
which has to give the original instruction. Reserved encodings must be those
that the disassembler does not know.

usage: check.py SIM
"""
import re
import subprocess
import sys
import tempfile
from pathlib import Path

GNU = "riscv64-unknown-elf-"


def run(*cmd):
    return subprocess.run(cmd, check=True, capture_output=True, text=True).stdout


def disassemble(tmp, name, data, directive):
    """One line of text per instruction."""
    src = Path(tmp, name + ".s")
    src.write_text("".join(f"{directive} {x:#x}\n" for x in data))
    run(GNU + "as", "-march=rv64gc", str(src), "-o", str(src) + ".o")
    text = run(GNU + "objdump", "-d", "-M", "no-aliases,numeric", "-m", "riscv:rv64", str(src) + ".o")
    out = re.findall(r"^\s*([0-9a-f]+):\t[0-9a-f ]+\t(.*)$", text, re.M)
    assert len(out) == len(data), (len(out), len(data))
    return [(int(a, 16), t.split("#")[0].split("<")[0].strip()) for a, t in out]


def main():
    rows = [line.split() for line in run(sys.argv[1]).splitlines() if re.match(r"[0-9a-f]{4} ", line)]
    rows = [(int(c, 16), int(x, 16), bad == "1") for c, x, bad in rows]
    assert len(rows) == 3 * 2**14
    errors = []
    with tempfile.TemporaryDirectory() as tmp:
        known = disassemble(tmp, "c", [c for c, _, _ in rows], ".insn 2,")
        for (c, x, bad), (_, text) in zip(rows, known):
            # The disassembler does not reject the reserved C.ADDI16SP 0.
            if bad != (text.startswith(".") or text == "c.unimp" or c == 0x6101):
                errors.append(f"{c:04x}: illegal={bad}, but objdump says {text}")
            if bad and x != c:
                errors.append(f"{c:04x}: an illegal instruction must stay as it is")
        where = {c: pc for (c, _, _), (pc, _) in zip(rows, known)}
        good = [(c, x, t) for (c, x, bad), (_, t) in zip(rows, known) if not bad]
        wide = disassemble(tmp, "x", [x for _, x, _ in good], ".insn 4,")
        src = Path(tmp, "again.s")
        with src.open("w") as f:
            f.write("  .option norelax\n")
            for (c, x, _), (pc, text) in zip(good, wide):
                op, *args = text.split()
                # Jumps show their target; make it relative to the instruction.
                if op in ("jal", "beq", "bne"):
                    parts = args[0].split(",")
                    parts[-1] = f".+({int(parts[-1], 16)}-{pc})"
                    text = op + " " + ",".join(parts)
                f.write(f"  .align 2\n  {text}\n")
        run(GNU + "as", "-march=rv64gc", str(src), "-o", str(src) + ".o")
        run(GNU + "objcopy", "-O", "binary", "-j", ".text", str(src) + ".o", str(src) + ".bin")
        code = Path(str(src) + ".bin").read_bytes()
        other = 0
        for i, (c, x, text) in enumerate(good):
            got = int.from_bytes(code[4 * i:4 * i + 2], "little")
            if got == c:
                continue
            # The assembler has its own choice where several encodings do the
            # same, and does not make hints.
            pc, full = wide[i]
            if full.startswith("jal\t"):
                full = f"jal x0,{int(full.split(',')[1], 16) - pc:+}"
            if meaning(text, where[c]) == " ".join(full.split()):
                other += 1
            else:
                errors.append(f"{c:04x} {text}: expanded to {x:08x} {wide[i][1]}, which is {got:04x}")
    for e in errors:
        print(e)
    print(f"cexp: {len(good) - other} expansions confirmed by assembling, {other} by table, "
          f"{len(rows) - len(good)} illegal, {len(errors)} errors")
    sys.exit(bool(errors))


def meaning(text, pc):
    """The full instruction for a compressed one, both as the disassembler
    writes them. Only for those that the assembler does not give back."""
    op, args = text.split()
    a = args.split(",")
    op = op[2:]
    if op in ("addi", "slli", "srli", "srai", "add"):
        return f"{op} {a[0]},{a[0]},{a[1]}"
    if op in ("slli64", "srli64", "srai64"):  # shifts by 0, for binutils before 2.45
        return f"{op[:4]} {a[0]},{a[0]},0x0"
    if op == "addi16sp":
        return f"addi x2,x2,{a[1]}"
    if op == "li":
        return f"addi {a[0]},x0,{a[1]}"
    if op == "mv":
        return f"add {a[0]},x0,{a[1]}"
    if op == "lui":
        return f"lui {a[0]},{a[1]}"
    if op in ("jr", "jalr"):
        return f"jalr x{int(op == 'jalr')},0({a[0]})"
    if op == "j":
        return f"jal x0,{int(a[0], 16) - pc:+}"
    return None


if __name__ == "__main__":
    main()
