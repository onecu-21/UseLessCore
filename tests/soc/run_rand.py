#!/usr/bin/env python3
"""Run random programs on the SoC and check every execution against the memory model.

Prints how many executions are allowed; for the others the seed and the reason. Their
files stay in the output directory.

usage: run_rand.py [options] NAME=SIM=HARTS ...
"""
import argparse
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).parent
GCC = ["riscv64-unknown-elf-gcc", "-march=rv64gc", "-mabi=lp64d", "-nostdlib", "-static", f"-T{HERE}/soc.ld",
       "-Wl,--no-warn-rwx-segments"]


def run(job):
    name, sim, harts, seed, out, keep = job
    base = out / f"{name}-{seed}"
    src, elf, traces, writes = (Path(f"{base}{x}") for x in (".S", ".elf", ".trace", ".writes"))
    src.write_text(subprocess.run([sys.executable, HERE / "rand_gen.py", str(seed), harts], check=True, capture_output=True, text=True).stdout)
    subprocess.run([*GCC, src, "-o", elf], check=True)
    p = subprocess.run([sim, elf, f"+traces={traces}", f"+writes={writes}", "+stats2", "+max-cycles=3000000"], capture_output=True, text=True)
    if p.returncode:
        result, text = False, f"exit {p.returncode}: {(p.stderr + p.stdout).strip()[-400:]}"
    else:
        c = subprocess.run([sys.executable, HERE / "check.py", elf, traces, writes], capture_output=True, text=True)
        result, text = c.returncode == 0, (c.stdout + c.stderr).strip()
    counts = [sum(map(int, re.findall(x, p.stdout))) for x in (r"(\d+) probes", r"(\d+) for a", r"(\d+) replays")]
    if result and not keep:
        for f in out.glob(f"{name}-{seed}.*"):
            f.unlink()
    return name, seed, result, text, counts


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seeds", default="1:100", help="first:count")
    ap.add_argument("--jobs", type=int, default=8)
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--keep", action="store_true")
    ap.add_argument("sims", nargs="+")
    a = ap.parse_args()
    a.out.mkdir(parents=True, exist_ok=True)
    first, count = map(int, a.seeds.split(":"))
    jobs = [(*s.split("="), seed, a.out, a.keep) for seed in range(first, first + count) for s in a.sims]
    good, totals, ops = {}, {}, {}
    with ThreadPoolExecutor(a.jobs) as pool:
        for name, seed, result, text, counts in pool.map(run, jobs):
            good[name] = good.get(name, 0) + result
            totals[name] = [x + y for x, y in zip(totals.get(name, [0] * 3), counts)]
            if result:
                ops[name] = ops.get(name, 0) + int(text.split()[0])
            else:
                print(f"  {name} seed {seed}: {text}")
    for name in good:
        p, s, r = totals[name]
        print(f"{name}: {good[name]} / {count} allowed; {ops.get(name, 0)} operations, {p} probes, {s} for a line on its way, {r} replays")
    sys.exit(any(g != count for g in good.values()))


if __name__ == "__main__":
    main()
