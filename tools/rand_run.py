#!/usr/bin/env python3
"""Run random programs on simulators and compare every instruction with Spike.

A failing program stays in the output directory; its seed reproduces it. The
seed also fills RAMs and registers without reset with random contents.

usage: rand_run.py --seeds FIRST:COUNT --out DIR --spike SPIKE --spike-args ARGS
                   --march MARCH [--priv su|irq] --gcc-args ARGS SIM ...
"""
import argparse
import re
import shlex
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

TOOLS = Path(__file__).resolve().parent


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seeds", required=True)
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--spike", required=True)
    ap.add_argument("--spike-args", required=True)
    ap.add_argument("--march", required=True, help="extensions the programs may use")
    ap.add_argument("--priv", default="m", choices=("m", "su", "irq"),
                    help="su: use S and U mode; irq: and raise external interrupts")
    ap.add_argument("--gcc-args", required=True)
    ap.add_argument("--jobs", type=int, default=8)
    ap.add_argument("sims", nargs="+")
    a = ap.parse_args()
    first, count = map(int, a.seeds.split(":"))
    a.out.mkdir(parents=True, exist_ok=True)

    failed = []

    def one(seed):
        if len(failed) >= 10:
            return 0, [f"seed {seed}: not run after 10 failures"]
        src, elf = a.out / f"rand-{seed}.S", a.out / f"rand-{seed}"
        gen = subprocess.run([sys.executable, TOOLS / "rand_gen.py", str(seed), a.march, a.priv],
                             capture_output=True, text=True, check=True)
        src.write_text(gen.stdout)
        gcc = subprocess.run(["riscv64-unknown-elf-gcc", "-march=" + a.march, *shlex.split(a.gcc_args), src, "-o", elf],
                             capture_output=True, text=True)
        if gcc.returncode:
            return 0, [f"seed {seed}: does not assemble: {gcc.stderr[:300]}"]
        errors, n = [], 0
        for sim in a.sims:
            r = subprocess.run([sys.executable, TOOLS / "cosim.py", sim, a.spike, a.spike_args, elf,
                                "+verilator+rand+reset+2", f"+verilator+seed+{seed + 1}",
                                *([f"+irq={seed}"] if a.priv == "irq" else [])],
                               capture_output=True, text=True)
            if r.returncode:
                errors.append(f"seed {seed} on {Path(sim).parent.name}: {r.stderr.strip()[-300:]}")
            else:
                n += int(re.match(r"\d+", r.stdout)[0])
        if errors:
            failed.append(seed)
        else:
            src.unlink()
            elf.unlink()
        return n, errors

    with ThreadPoolExecutor(a.jobs) as pool:
        results = list(pool.map(one, range(first, first + count)))
    errors = [e for _, es in results for e in es]
    for e in errors[:20]:
        print("  FAIL", e)
    bad = sum(bool(es) for _, es in results)
    print(f"random: {count - bad} / {count} programs match Spike on {len(a.sims)} simulators, "
          f"{sum(n for n, _ in results)} instructions compared")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
