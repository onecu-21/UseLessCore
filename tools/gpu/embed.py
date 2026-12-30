#!/usr/bin/env python3
"""Puts a GPU program into a program of the CPU: embed.py program.s -o out.S [--want FILE]

The image starts at BASE; the section .gpu has to be linked there. Its symbols get the
prefix gpu_. `gpu_want` is what the array `output` should hold in the end."""
import argparse
import pathlib

import gasm

BASE = 0x80100000

p = argparse.ArgumentParser(description=__doc__)
p.add_argument("source", type=pathlib.Path)
p.add_argument("-I", type=pathlib.Path, help="folder of the include files")
p.add_argument("-o", required=True, type=pathlib.Path)
p.add_argument("--want", type=pathlib.Path)
a = p.parse_args()
image, symbols = gasm.assemble(a.source.read_text(), BASE, a.I or a.source.parent)
binary = a.o.with_suffix(".bin")
binary.write_bytes(image)
out = [f'  .section .gpu, "aw"\n  .incbin "{binary}"', '  .section .rodata\n  .balign 64\n  .globl gpu_want, gpu_want_size', "gpu_want:"]
if a.want:
    out.append(f'  .incbin "{a.want}"')
out.append(f"  .balign 8\ngpu_want_size: .dword {a.want.stat().st_size if a.want else 0}")
for name in ("launches", "output", "result", "host", "code", "newcode", "ran", "bytes", "outside", "device"):
    out.append(f"  .globl gpu_{name}\n  .set gpu_{name}, {symbols.get(name, 0):#x}")
a.o.write_text("\n".join(out) + "\n")
