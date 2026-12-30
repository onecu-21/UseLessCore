#!/usr/bin/env python3
"""Run the GPU programs in the SoC: run_gpu.py --build DIR --programs 'NAMES' CONFIG..."""
import argparse
import concurrent.futures as cf
import pathlib
import subprocess
import sys

p = argparse.ArgumentParser()
p.add_argument("--build", type=pathlib.Path, required=True)
p.add_argument("--jobs", type=int, default=4)
p.add_argument("--programs", required=True)
p.add_argument("configs", nargs="+")
a = p.parse_args()


def run(job):
    config, name = job
    cmd = [a.build / f"soc_{config}" / "Vtb_top", a.build / "soc_gpu" / f"{name}_{config}", "+max-cycles=30000000", "+stats3"]
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=3600)
        return config, name, r.returncode == 0 and "PASS" in r.stdout, (r.stdout + r.stderr).strip()
    except subprocess.TimeoutExpired:
        return config, name, False, "timeout"


jobs = [(c, n) for c in a.configs for n in a.programs.split()]
good = 0
with cf.ThreadPoolExecutor(a.jobs) as pool:
    for config, name, ok, text in pool.map(run, jobs):
        good += ok
        for line in text.splitlines():
            print(f"{config:5} {name:11} {line}", flush=True)
print(f"soc_gpu: {good} / {len(jobs)} passed")
sys.exit(good != len(jobs))
