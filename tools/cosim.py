#!/usr/bin/env python3
"""Compare a core with Spike, instruction by instruction.

Every completed instruction must match in PC, encoding and register write. Of a
compressed instruction the core shows the expansion, marked with a "c"; there
only the length is compared (tests/cexp checks the expansion itself). The
core stops at the tohost write while Spike keeps polling, so the core's trace
has to be a prefix of Spike's. Interrupts that the testbench raises are unknown
to Spike, so their handlers, from the interrupt to the trap return, are left out
of the comparison. Exits with status 0 only if the core also passes
the test itself.

usage: cosim.py SIM SPIKE SPIKE_ARGS ELF [+plusargs for SIM ...]
"""
import re
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

ENTRY = 0x80000000
MRET, SRET = 0x30200073, 0x10200073
RVC = 0
# cycle, time, mcycle and the implementation ids legitimately differ from Spike.
OWN_VALUE = {0xC00, 0xC01, 0xB00, 0xF11, 0xF12, 0xF13}
# Spike counts the 5 instructions of its boot code, until minstret is written.
INSTRET, BOOT_CODE = {0xC02, 0xB02}, 5
LINE = re.compile(r"core\s+\d+: \d 0x([0-9a-f]+) \(0x([0-9a-f]+)\)")
REG = re.compile(r" ([xf]\d+)\s+0x([0-9a-f]+)")


def encoding(text):
    """Compressed instructions are all alike: 4 digits, or "c" and 8 digits."""
    return RVC if len(text) in (4, 9) else int(text, 16)


def spike_trace(lines):
    started = False
    for text in lines:
        m = LINE.match(text)
        if not m:
            continue
        pc = int(m[1], 16)
        started = started or pc == ENTRY  # skip Spike's boot ROM
        if started:
            w = REG.search(text, m.end())
            rd = None if w is None or w[1] == "x0" else (w[1], int(w[2], 16))
            yield pc, encoding(m[2]), rd


def core_trace(path):
    handlers = 0  # interrupt handlers that are open; one can interrupt another
    for text in path.open():
        f = text.split()
        if f == ["I"]:
            handlers += 1
            continue
        if handlers:
            handlers -= encoding(f[1]) in (MRET, SRET)
            continue
        yield int(f[0], 16), encoding(f[1]), (f[2], int(f[3], 16)) if len(f) == 4 else None


def same(got, exp):
    if exp is None or got[:2] != exp[:2]:
        return False
    if got[2] == exp[2]:
        return True
    if got[1] & 0x7F != 0x73 or not got[2] or not exp[2] or got[2][0] != exp[2][0]:
        return False
    csr = got[1] >> 20
    return csr in OWN_VALUE or (csr in INSTRET and exp[2][1] - got[2][1] == BOOT_CODE)


def show(entry):
    pc, instr, rd = entry
    return f"pc {pc:x} instr " + (f"{instr:08x}" if instr != RVC else "compressed") + (f" {rd[0]}={rd[1]:x}" if rd else "")


def compare(core, want):
    count = 0
    for got in core:
        exp = next(want, None)
        if not same(got, exp):
            sys.exit(f"mismatch at instruction {count}: core {show(got)}, "
                     f"spike {show(exp) if exp else 'ended'}")
        count += 1
    return count


def main():
    sim, spike, spike_args, elf, *plus = sys.argv[1:]
    with tempfile.TemporaryDirectory() as tmp:
        mine = Path(tmp, "core")
        run = subprocess.run([sim, elf, f"+trace={mine}", *plus], capture_output=True, text=True)
        if run.returncode not in (0, 1, 2):
            sys.exit(f"simulator error {run.returncode}: {run.stderr.strip()[-200:]}")
        # Spike does not stop with the core; it writes into a pipe until the
        # comparison is over. The timer is for programs that hang without output.
        ref = subprocess.Popen([spike, *spike_args.split(), "--log-commits", "--log=/dev/stdout",
                                elf], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        timer = threading.Timer(60, ref.kill)
        timer.start()
        try:
            count = compare(core_trace(mine), spike_trace(ref.stdout))
        finally:
            timer.cancel()
            ref.kill()
            ref.wait()
    if run.returncode or count < 50:
        sys.exit(f"{count} instructions match, but: {(run.stderr or run.stdout).strip()[-200:]}")
    print(f"{count} instructions match")


if __name__ == "__main__":
    main()
