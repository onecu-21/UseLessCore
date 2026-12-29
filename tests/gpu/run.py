#!/usr/bin/env python3
"""Run GPU programs on every simulator, or build and run random ones."""
import argparse
import concurrent.futures as cf
import pathlib
import subprocess
import sys

p = argparse.ArgumentParser()
p.add_argument("--jobs", type=int, default=8)
p.add_argument("--sims", required=True)
p.add_argument("--dir", type=pathlib.Path, required=True)
p.add_argument("--programs", default="")
p.add_argument("--seeds", help="first:count")
p.add_argument("--gcc")
a = p.parse_args()
sims = a.sims.split()
elfs = [a.dir / "elf" / n for n in a.programs.split()]
gen = pathlib.Path(__file__).with_name("rand_gen.py")


def build(seed):
    d = a.dir / "rand"
    src, elf = d / f"{seed}.S", d / f"{seed}.elf"
    src.write_text(subprocess.run([sys.executable, gen, str(seed)], capture_output=True, text=True, check=True).stdout)
    subprocess.run(a.gcc.split() + [src, "-o", elf], check=True)
    return elf


def run(job):
    sim, elf = job
    try:
        r = subprocess.run([a.dir / sim / "Vtb_gpu", elf] + (["+faults"] if a.seeds else []), capture_output=True, text=True, timeout=600)
        ok = r.returncode == 0 and "PASS" in r.stdout
        return sim, elf.name, ok, r.stdout, (r.stderr or r.stdout).strip()[-300:]
    except subprocess.TimeoutExpired:
        return sim, elf.name, False, "", "timeout"


with cf.ThreadPoolExecutor(a.jobs) as pool:
    if a.seeds:
        first, count = map(int, a.seeds.split(":"))
        (a.dir / "rand").mkdir(parents=True, exist_ok=True)
        elfs = list(pool.map(build, range(first, first + count)))
    results = list(pool.map(run, [(s, e) for e in elfs for s in sims]))
bad = [r for r in results if not r[2]]
for sim, name, _, _, msg in bad[:20]:
    print(f"FAIL {sim} {name}: {msg}")
if not a.seeds:
    for sim, name, ok, out, _ in results:
        for line in out.splitlines():
            if ok and line.startswith("launch"):
                print(f"{sim:6} {name:11} {line.split(': ', 1)[1]}")
print(f"gpu: {len(results) - len(bad)} / {len(results)} passed ({len(elfs)} programs, {len(sims)} simulators)")
sys.exit(bool(bad) or not results)
