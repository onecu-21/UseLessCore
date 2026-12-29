#!/usr/bin/env python3
"""Run GPU programs on every simulator, or build and run random ones. If there is a file
DIR/want/NAME, the array `output` must have the same contents at the end."""
import argparse
import concurrent.futures as cf
import pathlib
import subprocess
import sys

p = argparse.ArgumentParser()
p.add_argument("--jobs", type=int, default=8)
p.add_argument("--sims", required=True)
p.add_argument("--dir", type=pathlib.Path, required=True)
p.add_argument("--programs", default="", help="names in DIR/bin")
p.add_argument("--seeds", help="first:count")
a = p.parse_args()
sims = a.sims.split()
programs = [a.dir / "bin" / f"{n}.gbin" for n in a.programs.split()]
gen = pathlib.Path(__file__).with_name("rand_gen.py")
asm = pathlib.Path(__file__).parents[2] / "tools/gpu/gasm.py"


def build(seed):
    src, image = a.dir / "rand" / f"{seed}.s", a.dir / "rand" / f"{seed}.gbin"
    src.write_text(subprocess.run([sys.executable, gen, str(seed)], capture_output=True, text=True, check=True).stdout)
    subprocess.run([sys.executable, asm, src, "-o", image], check=True)
    return image


def run(job):
    sim, image = job
    try:
        want, got = a.dir / "want" / image.stem, a.dir / sim / f"{image.stem}.out"
        extra = ["+faults"] if a.seeds else [f"+dump=output:{want.stat().st_size}:{got}"] if want.exists() else []
        r = subprocess.run([a.dir / sim / "Vtb_gpu", image] + extra, capture_output=True, text=True, timeout=600)
        ok, msg = r.returncode == 0 and "PASS" in r.stdout, (r.stderr or r.stdout).strip()[-300:]
        if ok and not a.seeds and want.exists() and want.read_bytes() != got.read_bytes():
            ok, msg = False, "not the results of the C program"
        return sim, image.stem, ok, r.stdout, msg
    except subprocess.TimeoutExpired:
        return sim, image.stem, False, "", "timeout"


with cf.ThreadPoolExecutor(a.jobs) as pool:
    if a.seeds:
        first, count = map(int, a.seeds.split(":"))
        (a.dir / "rand").mkdir(parents=True, exist_ok=True)
        programs = list(pool.map(build, range(first, first + count)))
    results = list(pool.map(run, [(s, e) for e in programs for s in sims]))
bad = [r for r in results if not r[2]]
for sim, name, _, _, msg in bad[:20]:
    print(f"FAIL {sim} {name}: {msg}")
if not a.seeds:
    for sim, name, ok, out, _ in results:
        for line in out.splitlines():
            if ok and line.startswith("launch"):
                print(f"{sim:6} {name:11} {line.split(': ', 1)[1]}")
print(f"gpu: {len(results) - len(bad)} / {len(results)} passed ({len(programs)} programs, {len(sims)} simulators)")
sys.exit(bool(bad) or not results)
