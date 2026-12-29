#!/usr/bin/env python3
"""Compiles GLSL or SPIR-V to the assembly language of the GPU.

    glslc.py shader.comp [-o shader.s] [--name main] [--strict]

glslang turns GLSL into SPIR-V and spirv-opt simplifies it (packages glslang-tools and
spirv-tools). The rest happens here: lower.py and backend.py."""
import argparse
import pathlib
import struct
import subprocess
import sys
import tempfile

from backend import Backend
from lower import Lower, Module, Unsupported


class Shader:
    """text: the assembly program. scratch: bytes of memory that each hardware thread needs.
    in_size, out_size: bytes of a thread in the arrays of inputs and outputs.
    uniforms: {name: (offset, type)} in the memory for plain uniforms."""

    def __init__(self, low, back):
        self.text, self.instructions, self.registers = back.text, back.count, back.registers
        self.scratch, self.uniforms, self.spilled = low.frame, low.uniforms, back.spilled
        self.in_size, self.out_size = 16 * low.in_slots, 16 * low.out_slots
        self.local_size = tuple(low.m.modes.get(17, (1, 1, 1)))
        self.module = low.m


def run(args):
    r = subprocess.run(args, capture_output=True, text=True)
    if r.returncode:
        raise Unsupported((r.stdout + r.stderr).strip())


def strict(data):
    """Marks all floating-point calculations as `precise`."""
    w = struct.unpack(f"<{len(data) // 4}I", data)
    marks, first, i = [], None, 5
    while i < len(w):
        op, n = w[i] & 0xFFFF, w[i] >> 16
        if first is None and 19 <= op <= 33:
            first = i
        if op in (127, 129, 131, 133, 136, 140, 141) or 142 <= op <= 148:
            marks += [3 << 16 | 71, w[i + 2], 42]
        i += n
    w = w[:first] + tuple(marks) + w[first:]
    return struct.pack(f"<{len(w)}I", *w)


def compile_file(path, name="main", exact=False, defines=()):
    path = pathlib.Path(path)
    with tempfile.TemporaryDirectory() as tmp:
        spv, opt = f"{tmp}/a.spv", f"{tmp}/b.spv"
        if path.suffix == ".spv":
            spv = path
        else:
            run(["glslangValidator", "-G", "--aml", "--amb", *(f"-D{d}" for d in defines), "-o", spv, path])
        if exact:
            data = strict(pathlib.Path(spv).read_bytes())
            spv = f"{tmp}/c.spv"
            pathlib.Path(spv).write_bytes(data)
        run(["spirv-opt", "-O", "--skip-validation", spv, "-o", opt])
        module = Module(pathlib.Path(opt).read_bytes())
    low = Lower(module, name)
    return Shader(low, Backend(low))


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("source")
    p.add_argument("-o")
    p.add_argument("--name", default="main")
    p.add_argument("--strict", action="store_true", help="every operation is `precise`: no fma for a * b + c")
    p.add_argument("-D", action="append", default=[], dest="defines")
    a = p.parse_args()
    try:
        s = compile_file(a.source, a.name, a.strict, a.defines)
    except Unsupported as e:
        sys.exit(f"{a.source}: {e}")
    pathlib.Path(a.o).write_text(s.text) if a.o else print(s.text, end="")
    print(f"{a.source}: {s.instructions} instructions, {s.registers} registers, {s.spilled} spilled, "
          f"{s.scratch} bytes of scratch memory", file=sys.stderr)
