#!/usr/bin/env python3
"""Compare the floating-point units with Berkeley TestFloat: every function of F
and D that it has, in all five rounding modes.

usage: run.py SIM TESTFLOAT_GEN JOBS CASES [gpu]
"""
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

MODES = ["near_even", "minMag", "min", "max", "near_maxMag"]  # numbered like frm


# The GPU has single precision and rounds to nearest even, except to integers.
SINGLE = ([f"f32_{op}" for op in "add sub mul div sqrt eq le lt mulAdd to_i32 to_ui32".split()]
          + ["i32_to_f32", "ui32_to_f32"])


def functions():
    ints = ["i32", "ui32", "i64", "ui64"]
    for f in ("f32", "f64"):
        for op in "add sub mul div sqrt eq le lt mulAdd".split():
            yield f"{f}_{op}"
        for i in ints:
            yield f"{f}_to_{i}"
            yield f"{i}_to_{f}"
    yield from ("f32_to_f64", "f64_to_f32")


def run(job):
    sim, gen, cases, name, rm = job
    # The second level has far more cases than fit; take the first ones of each.
    total, wrong, text = 0, 0, ""
    for level in "12":
        make = subprocess.Popen([gen, "-level", level, "-tininessafter", "-r" + MODES[rm], "-exact", name],
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        some = subprocess.Popen(["head", "-n", cases], stdin=make.stdout, stdout=subprocess.PIPE)
        make.stdout.close()
        out = subprocess.run([sim, name, str(rm)], stdin=some.stdout, capture_output=True, text=True).stdout
        make.wait()
        some.wait()
        m = re.search(r": (\d+) cases, (\d+) wrong", out)
        if not m or m[1] == "0":
            return 0, 1, f"{name} rm {rm}: no result {out[-200:]}"
        total, wrong = total + int(m[1]), wrong + int(m[2])
        text += out if m[2] != "0" else ""
    return total, wrong, text


def main():
    sim, gen, jobs, cases = sys.argv[1:5]
    if sys.argv[5:] == ["gpu"]:
        work = [(sim, gen, cases, f, rm) for f in SINGLE for rm in range(4 if "_to_i" in f[3:] or "_to_ui" in f else 1)]
    else:
        work = [(sim, gen, cases, f, rm) for f in functions() for rm in range(5)]
    with ThreadPoolExecutor(int(jobs)) as pool:
        results = list(pool.map(run, work))
    for _, wrong, text in results:
        if wrong:
            print(text.strip())
    bad = sum(1 for _, wrong, _ in results if wrong)
    print(f"testfloat: {len(work) - bad} / {len(work)} functions and modes correct, "
          f"{sum(n for n, _, _ in results)} cases")
    sys.exit(bool(bad))


if __name__ == "__main__":
    main()
