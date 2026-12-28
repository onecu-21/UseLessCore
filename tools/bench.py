#!/usr/bin/env python3
"""Run the benchmarks and print cycles and instructions per cycle (IPC).

Only the measured part of each program counts. Every program checks its own
result; one that fails has no numbers. Exits with status 0 only if all pass.

usage: bench.py OUT.json JOBS NAME=SIM=PROGRAM_DIR ...
"""
import json
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

STATS = re.compile(r"stats: cycles (\d+) instructions (\d+)")
MM_STATS = re.compile(r"C0: (\d+) instructions\nC0: (\d+) cycles")
# Printed by CoreMark if the lists, matrices and states came out right
COREMARK_OK = ("[0]crclist       : 0xe714", "[0]crcmatrix     : 0x1fd7", "[0]crcstate      : 0x8e3a")
RUNS = {"dhrystone": 500, "coremark": 10}  # rounds of the main loop


def run(job):
    name, sim, elf = job
    p = subprocess.run([sim, str(elf), "+max-cycles=200000000"], capture_output=True, text=True, errors="replace")
    if m := STATS.search(p.stdout):
        cycles, instrs = int(m[1]), int(m[2])
    elif m := MM_STATS.search(p.stdout):
        instrs, cycles = int(m[1]), int(m[2])
    ok = p.returncode == 0 and m is not None
    if elf.name == "coremark":
        ok = ok and all(x in p.stdout for x in COREMARK_OK)
    if not ok:
        print(f"{name} {elf.name}: FAILED\n{p.stdout[-1500:]}{p.stderr[-300:]}", file=sys.stderr)
        return name, elf.name, None
    return name, elf.name, {"cycles": cycles, "instructions": instrs}


def main():
    out, jobs, *configs = sys.argv[1:]
    work = []
    for c in configs:
        name, sim, programs = c.split("=")
        work += [(name, sim, elf) for elf in sorted(Path(programs).iterdir()) if not elf.suffix]
    with ThreadPoolExecutor(int(jobs)) as pool:
        done = list(pool.map(run, work))
    results = {}
    for name, program, r in done:
        results.setdefault(program, {})[name] = r
    names = [c.split("=")[0] for c in configs]
    print(f"{'IPC':12}" + "".join(f"{n:>18}" for n in names))
    for program, row in results.items():
        cells = [f"{r['instructions'] / r['cycles']:.3f}" if (r := row.get(n)) else "-" for n in names]
        print(f"{program:12}" + "".join(f"{c:>18}" for c in cells))
    for program, rounds in RUNS.items():
        cells = [f"{r['cycles'] / rounds:.0f}" if (r := results.get(program, {}).get(n)) else "-" for n in names]
        print(f"{program}: cycles per round" + "".join(f"{c:>12}" for c in cells))
    Path(out).parent.mkdir(parents=True, exist_ok=True)
    Path(out).write_text(json.dumps(results, indent=1) + "\n")
    sys.exit(any(r is None for _, _, r in done))


if __name__ == "__main__":
    main()
