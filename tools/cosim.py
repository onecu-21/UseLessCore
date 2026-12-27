#!/usr/bin/env python3
"""Compare a core with Spike, instruction by instruction.

Every completed instruction must match in PC, encoding and register write. The
core stops at the tohost write while Spike keeps polling, so the core's trace
has to be a prefix of Spike's. Exits with status 0 only if the core also passes
the test itself.

usage: cosim.py SIM SPIKE SPIKE_ARGS ELF [+plusargs for SIM ...]
"""
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ENTRY = 0x80000000
LINE = re.compile(r"core\s+\d+: \d 0x([0-9a-f]+) \(0x([0-9a-f]+)\)(?: x(\d+)\s+0x([0-9a-f]+))?")


def spike_trace(path):
    started = False
    for text in path.open():
        m = LINE.match(text)
        if not m:
            continue
        pc = int(m[1], 16)
        started = started or pc == ENTRY  # skip Spike's boot ROM
        if started:
            rd = None if m[3] is None or m[3] == "0" else (int(m[3]), int(m[4], 16))
            yield pc, int(m[2], 16), rd


def core_trace(path):
    for text in path.open():
        f = text.split()
        yield int(f[0], 16), int(f[1], 16), (int(f[2]), int(f[3], 16)) if len(f) == 4 else None


def show(entry):
    pc, instr, rd = entry
    return f"pc {pc:x} instr {instr:08x}" + (f" x{rd[0]}={rd[1]:x}" if rd else "")


def main():
    sim, spike, spike_args, elf, *plus = sys.argv[1:]
    with tempfile.TemporaryDirectory() as tmp:
        mine, ref = Path(tmp, "core"), Path(tmp, "spike")
        run = subprocess.run([sim, elf, f"+trace={mine}", *plus], capture_output=True, text=True)
        if run.returncode not in (0, 1, 2):
            sys.exit(f"simulator error {run.returncode}: {run.stderr.strip()[-200:]}")
        subprocess.run([spike, *spike_args.split(), "--log-commits", f"--log={ref}", elf],
                       capture_output=True, timeout=20)
        want, count = spike_trace(ref), 0
        for got in core_trace(mine):
            exp = next(want, None)
            if got != exp:
                sys.exit(f"mismatch at instruction {count}: core {show(got)}, "
                         f"spike {show(exp) if exp else 'ended'}")
            count += 1
    if run.returncode or count < 50:
        sys.exit(f"{count} instructions match, but: {(run.stderr or run.stdout).strip()[-200:]}")
    print(f"{count} instructions match")


if __name__ == "__main__":
    main()
