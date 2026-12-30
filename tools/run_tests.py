#!/usr/bin/env python3
"""Run a list of test programs on one simulator and report counts per suite.

Everything after "--" is the simulator command; {elf} becomes the program path.
A test passes only if the simulator exits with status 0 before the timeout.
"""
import argparse
import json
import subprocess
import sys
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path


def run(cmd, elf, timeout):
    args = [a.replace("{elf}", str(elf)) for a in cmd]
    try:
        p = subprocess.run(args, stdin=subprocess.DEVNULL, capture_output=True, text=True,
                           errors="replace", timeout=timeout)
    except subprocess.TimeoutExpired:
        return "timeout", f"no result after {timeout} s"
    if p.returncode == 0:
        return "pass", ""
    lines = (p.stderr + p.stdout).strip().splitlines()
    return "fail", f"exit {p.returncode}: {lines[-1] if lines else 'no output'}"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", required=True)
    ap.add_argument("--list", required=True, type=Path)
    ap.add_argument("--tests", required=True, type=Path)
    ap.add_argument("--out", required=True, type=Path)
    ap.add_argument("--jobs", type=int, default=8)
    ap.add_argument("--timeout", type=float, default=180)
    ap.add_argument("cmd", nargs="+")
    a = ap.parse_args()
    if not any("{elf}" in c for c in a.cmd):
        ap.error("the simulator command must contain {elf}")

    names = a.list.read_text().split()
    if not names or len(names) != len(set(names)):
        sys.exit("test list is empty or has duplicates")
    missing = [n for n in names if not (a.tests / n).is_file()]
    if missing:
        sys.exit(f"{len(missing)} tests are not built, for example {missing[0]}")

    with ThreadPoolExecutor(a.jobs) as pool:
        results = dict(zip(names, pool.map(lambda n: run(a.cmd, a.tests / n, a.timeout), names)))

    suites = defaultdict(lambda: {"pass": 0, "total": 0})
    for name, (state, detail) in results.items():
        suite = suites[name.split("-")[0]]
        suite["total"] += 1
        suite["pass"] += state == "pass"
        if state != "pass":
            print(f"  {state.upper()} {name}: {detail}")
    print(f"{'suite':<10}{'pass':>6}{'total':>7}")
    for suite, c in suites.items():
        print(f"{suite:<10}{c['pass']:>6}{c['total']:>7}")
    passed = sum(c["pass"] for c in suites.values())
    print(f"{a.name}: {passed} / {len(names)} passed")

    a.out.parent.mkdir(parents=True, exist_ok=True)
    a.out.write_text(json.dumps({
        "name": a.name, "suites": suites,
        "failed": {n: list(r) for n, r in results.items() if r[0] != "pass"},
    }, indent=2) + "\n")
    sys.exit(passed != len(names))


if __name__ == "__main__":
    main()
