#!/usr/bin/env python3
"""Tests of the shader compiler on the simulated GPU.

    shaders.py kernels   the kernels in GLSL; the results have to be those of the C programs
    shaders.py math      how exact the mathematical functions are
    shaders.py stages    a vertex and a fragment shader
    shaders.py misc      a shader that checks itself, and errors for what is not supported
    shaders.py random    random shaders, compared with the same program in C++"""
import argparse
import concurrent.futures as cf
import math
import pathlib
import random
import struct
import subprocess
import sys

HERE = pathlib.Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parents[1] / "tools/gpu")]
sys.setrecursionlimit(10000)

import gasm
from glslc import Unsupported, compile_file
from ir import Builder, bitsf, fbits, signed
from program import Program
from shader_gen import Gen

M32 = 0xFFFFFFFF


def mix(x):
    x ^= x >> 15
    x = x * 0x2C1B3C6D & M32
    x ^= x >> 12
    x = x * 0x297A2D39 & M32
    return x ^ x >> 15


def simulate(a, sim, name, program, flags=0):
    """Returns the array `output` and what the testbench printed; or None and an error."""
    base = a.dir / "shaders" / name
    base.parent.mkdir(parents=True, exist_ok=True)
    if not base.with_suffix(".gbin").exists() or name not in simulate.built:
        text = program.text()
        base.with_suffix(".s").write_text(text)
        gasm.write_image(base.with_suffix(".gbin"), *gasm.assemble(text))
        simulate.built.add(name)
    out = a.dir / "shaders" / f"{name}.{sim}.out"
    r = subprocess.run([a.dir / sim / "Vtb_gpu", base.with_suffix(".gbin"), f"+dump=output:{program.buffers['output'][0]}:{out}"],
                       capture_output=True, text=True, timeout=900)
    if r.returncode or "PASS" not in r.stdout:
        return None, (r.stderr or r.stdout).strip()[-300:]
    return out.read_bytes(), r.stdout


simulate.built = set()


# ------------------------------------------------------------------------ kernels
def kernels():
    n = range
    packed = lambda b: [int.from_bytes(bytes(b[k:k + 4]), "little") for k in range(0, len(b), 4)]
    return {
        # Groups of threads, size of the output, inputs, binding of the output, and the most
        # instructions of warps: more would mean that threads do not meet again.
        "vecadd": ((1024,), 32768, {0: [mix(i) for i in n(8192)], 1: [i * 7 for i in n(8192)]}, 2, 21000),
        "blur": ((5, 96), 15360, {0: packed([mix(i) & 255 for i in n(15360)])}, 1, 320000),
        "collatz": ((64,), 16384, {}, 0, 600000),
        "gcd": ((64,), 8192, {}, 0, 33000),
        "mandelbrot": ((10, 240), 76800, {}, 0, 3950000),
        "matmul": ((1, 48), 9216, {0: [mix(i) & 1023 for i in n(2304)], 1: [(mix(i + 5000) & 1023) - 512 & M32 for i in n(2304)]}, 2, 148000),
        "nbody": ((4,), 4096, {0: [fbits((signed(mix(i)) >> 8) * 2.0**-23) for i in n(1024)]}, 1, 177000),
        "sort": ((64,), 65536, {0: [mix(i) for i in n(16384)]}, 0, 475000),
    }


def kernel_program(name):
    groups, size, data, out, _ = kernels()[name]
    p = Program()
    p.shader("main", compile_file(HERE / f"shaders/{name}.comp"))
    storage = {}
    for k, words in data.items():
        b = "output" if k == out else f"in{k}"
        p.buffer(b, words=words)
        storage[k] = b
    if "output" not in p.buffers:
        p.buffer("output", size)
        storage[out] = "output"
    p.run("main", groups, storage, flags=1)
    return p


def test_kernels(a, pool):
    names = list(kernels())
    programs = dict(zip(names, pool.map(kernel_program, names)))
    for n, p in programs.items():
        simulate(a, a.sims[0], n, p)  # builds the program
    jobs = [(s, n) for n in names for s in a.sims]
    with cf.ThreadPoolExecutor(a.jobs) as threads:
        results = threads.map(lambda j: simulate(a, *j, programs[j[1]]), jobs)
        bad = 0
        for (s, n), (got, text) in zip(jobs, results):
            if got is None:
                print(f"FAIL {s} {n}: {text}")
            elif got != (a.dir / "want" / n).read_bytes():
                print(f"FAIL {s} {n}: not the results of the C program")
            elif s == "fast" and int(text.split("warp-instrs ")[1].split()[0]) > kernels()[n][4]:
                print(f"FAIL {s} {n}: too many instructions: {text.splitlines()[0]}")
            else:
                print(f"{s:6} {n:11} {text.splitlines()[0].split(': ', 1)[1]}")
                continue
            bad += 1
    return len(jobs) - bad, len(jobs)


# --------------------------------------------------------------------------- math
def near(lo, hi):
    return lambda r: r.uniform(lo, hi)


def wide(r):
    return math.ldexp(r.uniform(1, 2), r.randrange(-120, 120))


# GLSL, the function in double precision, numbers for x and y, the largest error in units of the
# last place, or an absolute error. The limits of GLSL for Vulkan are looser or equal.
MATH = [
    ("sin(x)", math.sin, near(-3.15, 3.15), None, 0, 2**-21), ("cos(x)", math.cos, near(-3.15, 3.15), None, 0, 2**-21),
    ("sin(x)", math.sin, near(-1000, 1000), None, 0, 2**-20), ("tan(x)", math.tan, near(-1.5, 1.5), None, 8, 0),
    ("asin(x)", math.asin, near(-1, 1), None, 4, 0), ("acos(x)", math.acos, near(-1, 1), None, 4, 2**-21),
    ("atan(x)", math.atan, near(-20, 20), None, 5, 0), ("atan(y, x)", lambda x, y: math.atan2(y, x), near(-9, 9), near(-9, 9), 5, 0),
    ("exp(x)", math.exp, near(-80, 80), None, 150, 0), ("exp2(x)", lambda x: 2.0**x, near(-148, 127.9), None, 3, 2**-148),
    ("log(x)", math.log, wide, None, 4, 2**-22), ("log2(x)", math.log2, wide, None, 4, 2**-22), ("log2(x)", math.log2, near(0.5, 2), None, 4, 2**-22),
    ("pow(x, y)", math.pow, near(0.01, 20), near(-9, 9), 150, 0), ("sqrt(x)", math.sqrt, wide, None, 0.5001, 0),
    ("inversesqrt(x)", lambda x: 1 / math.sqrt(x), wide, None, 2, 0), ("sinh(x)", math.sinh, near(-9, 9), None, 60, 2**-20),
    ("cosh(x)", math.cosh, near(-9, 9), None, 30, 0), ("tanh(x)", math.tanh, near(-30, 30), None, 40, 2**-21),
    ("asinh(x)", math.asinh, near(-50, 50), None, 40, 2**-21), ("acosh(x)", math.acosh, near(1.5, 50), None, 20, 2**-21),
    ("atanh(x)", math.atanh, near(-0.95, 0.95), None, 40, 2**-20),
    ("smoothstep(1.0, 3.0, x)", lambda x: (lambda t: t * t * (3 - 2 * t))(min(max((x - 1) / 2, 0), 1)), near(0, 4), None, 6, 2**-22),
    ("mix(x, y, 0.25)", lambda x, y: x * 0.75 + y * 0.25, near(-9, 9), near(-9, 9), 2, 2**-20),
    ("mod(x, y)", lambda x, y: x - y * math.floor(x / y), near(-90, 90), near(1, 9), 0, 2**-16),
    ("length(vec2(x, y))", math.hypot, near(-9, 9), near(-9, 9), 3, 0),
    ("ldexp(x, int(y))", lambda x, y: math.ldexp(x, int(y)), near(-9, 9), near(-120, 120), 0.5001, 0),
    ("(floor(x) + 3.0 * ceil(x) + 9.0 * trunc(x) + 27.0 * roundEven(x))",
     lambda x: math.floor(x) + 3 * math.ceil(x) + 9 * math.trunc(x) + 27 * round(x), near(-99, 99), None, 0, 0),
    ("determinant(inverse(mat3(x, 1, 2, 3, y, 1, 0, 2, 9)))",
     lambda x, y: 1 / (x * (9 * y - 2) - (3 * 9 - 0) * 1 + 2 * (6 - 0)), near(5, 9), near(5, 9), 0, 2**-14),
    ("uintBitsToFloat(packUnorm4x8(vec4(0, 1, 0.5, 0.25)))", lambda x: bitsf(0x4080FF00), near(0, 1), None, 0, 0),
]
SPECIAL = [("log2(x)", 0.0, -math.inf), ("exp2(x)", 1000.0, math.inf), ("exp2(x)", -1000.0, 0.0), ("log2(x)", math.inf, math.inf),
           ("log2(x)", 2.0**-140, -140.0), ("floor(x)", -3e9, -3e9), ("sqrt(x)", 0.0, 0.0), ("atan(x)", math.inf, math.pi / 2),
           ("asin(x)", 1.0, math.pi / 2), ("acos(x)", -1.0, math.pi), ("sign(x)", -0.1, -1.0), ("tanh(x)", 1000.0, 1.0), ("pow(x, 2.5)", 0.0, 0.0)]


def math_shader(f):
    return compile_file(HERE / "shaders/math.comp", defines=[f"F={f}"])


def test_math(a, pool):
    r, count = random.Random(1), 1024
    names = sorted({m[0] for m in MATH} | {s[0] for s in SPECIAL})
    p = Program()
    for k, s in enumerate(pool.map(math_shader, names)):
        p.shader(f"f{k}", s)
        s.text = s.text.replace("main", f"f{k}")
    total = len(MATH) * count + 64 * len(SPECIAL)
    p.buffer("output", 4 * total)
    data = []
    for k, (f, _, gx, gy, _, _) in enumerate(MATH):
        v = [(bitsf(fbits(gx(r))), bitsf(fbits(gy(r) if gy else 0.0))) for _ in range(count)]
        data.append(v)
        p.buffer(f"in{k}", words=[fbits(x) for xy in v for x in xy])
        p.run(f"f{names.index(f)}", (count // 64,), {0: f"in{k}", 1: f"output+{4 * count * k}"})
    for k, (f, x, _) in enumerate(SPECIAL):
        p.buffer(f"special{k}", words=[fbits(x), 0] * 64)
        p.run(f"f{names.index(f)}", (1,), {0: f"special{k}", 1: f"output+{4 * (count * len(MATH) + 64 * k)}"})
    out, text = simulate(a, a.sims[0], "math", p)
    if out is None:
        print("FAIL", text)
        return 0, 1
    got = struct.unpack(f"<{total}f", out)
    good = 0
    for k, (f, exact, _, gy, ulps, absolute) in enumerate(MATH):
        worst, most, ok = 0, 0, True
        for (x, y), g in zip(data[k], got[k * count:]):
            want = exact(x, y) if gy else exact(x)
            err = abs(g - want)
            ulp = math.ldexp(1, max(math.frexp(want)[1] - 24, -149)) if want else 2**-149
            ok = ok and (err <= ulps * ulp or err <= absolute)
            worst, most = max(worst, err / ulp), max(most, err)
        good += ok
        print(f"{'ok  ' if ok else 'FAIL'} {f:55} largest error {worst:10.2f} units, {most:.2g}")
    for k, (f, x, want) in enumerate(SPECIAL):
        g = got[count * len(MATH) + 64 * k]
        ok = g == want or abs(g - want) <= 4e-7 * abs(want)
        good += ok
        if not ok:
            print(f"FAIL {f} of {x}: {g}, not {want}")
    return good, len(MATH) + len(SPECIAL)


# ------------------------------------------------------------------------- stages
def test_stages(a, pool):
    n, r = 100, random.Random(2)
    p = Program()
    v, f = pool.map(compile_file, [HERE / "shaders/plain.vert", HERE / "shaders/plain.frag"], ["vert", "frag"])
    p.shader("vert", v)
    p.shader("frag", f)
    m = [r.uniform(-2, 2) for _ in range(16)]
    scale = [0.5, 1.0, 2.0]
    pos = [[r.uniform(-1, 1) for _ in range(3)] for _ in range(n)]
    uv = [[r.uniform(0, 1) for _ in range(2)] for _ in range(n)]
    light, turn = [0.0, 0.6, 0.8, 0.1], [r.uniform(-1, 1) for _ in range(9)]
    f32 = lambda v: [fbits(x) for x in v]
    p.buffer("plain", words=f32(m + scale))
    p.buffer("vin", words=f32([x for i in range(n) for x in [0] * 4 + pos[i] + [0] + uv[i] + [0, 0]]))
    p.buffer("light", words=f32(light + turn[:3] + [0] + turn[3:6] + [0] + turn[6:] + [0]))
    assert (v.in_size, v.out_size, f.in_size, f.out_size) == (48, 80, 80, 32) and v.uniforms["transform"][0] == 0 and v.uniforms["scale"][0] == 64
    p.buffer("output", n * (80 + 32))
    p.run("vert", plain="plain", inputs="vin", outputs="output", threads=n)
    # The outputs of the first stage are the inputs of the second one.
    p.run("frag", uniform={0: "light"}, inputs="output", outputs=f"output+{80 * n}", threads=n)
    good = 0
    for sim in a.sims:
        out, text = simulate(a, sim, "stages", p)
        if out is None:
            print(f"FAIL {sim} {text}")
            continue
        w = struct.unpack(f"<{28 * n}f", out)
        wrong = 0
        for i in range(n):
            clip = [sum(m[4 * c + k] * (pos[i] + [1])[c] for c in range(4)) for k in range(4)]
            t = [x * scale[i % 3] for x in uv[i]]
            color = [(1, 0, 0), (0, 1, 0), (0, 0, 1), (1, 1, 0)][i & 3] + (pos[i][2] / math.hypot(*pos[i]),)
            want, got = clip + t + list(color) + uv[i] + uv[i][::-1], w[20 * i:20 * i + 6] + w[20 * i + 8:20 * i + 14] + w[20 * i + 16:20 * i + 18]
            fo = w[20 * n + 8 * i:20 * n + 8 * i + 8]
            if color[3] < 0:
                want, got = want + [0, 0, 0, 0], got + fo[4:]
            else:
                k = [sum(turn[3 * c + q] * (t + [1])[c] for c in range(3)) for q in range(3)]
                d = max(sum(x * y for x, y in zip(k, light)), light[3])
                want, got = want + [uv[i][0] + 2 * uv[i][1]] + [c * d for c in color[:3]] + clip[:1], got + fo[:1] + fo[4:]
            wrong += any(abs(x - y) > 1e-5 for x, y in zip(want, got)) or fbits(fo[1]) != (color[3] < 0)
        if wrong:
            print(f"FAIL {sim}: {wrong} of {n} threads")
        good += not wrong
    return good, len(a.sims)


def test_misc(a, pool):
    threads, f32 = 24 * 2 * 2 * 2, lambda *v: [fbits(float(x)) for x in v]
    p = Program()
    p.shader("main", compile_file(HERE / "shaders/misc.comp"))
    p.buffer("numbers", words=f32(0, 1, 2, 3) + [10, -3 & M32, M32, 0] + f32(*range(20)))
    # rows: 3 columns of 2 in 2 rows of 16 bytes; an item: number, vector at 16, matrix by rows at 32
    p.buffer("rows", words=f32(1, 2, 3, 0, 4, 5, 6, 0) + [8, 0, 0, 0] + f32(1, 2, 3, 0, 1, 2, 3, 4) + [9, 0, 0, 0] + f32(4, 5, 6, 0, 5, 6, 7, 8))
    p.buffer("copies", 48 * threads)
    p.buffer("output", 256 * threads)
    p.run("main", (2, 2, 2), {0: "numbers", 1: "output", 2: "rows", 3: "copies"})
    good = 0
    for sim in a.sims:
        out, text = simulate(a, sim, "misc", p)
        wrong = {"run": text} if out is None else {i % 64: i // 64 for i, w in enumerate(struct.unpack(f"<{64 * threads}I", out)) if w != 1}
        if wrong:
            print(f"FAIL {sim}, check: thread {wrong}")
        good += not wrong
    # Division by a constant
    r, wrong = random.Random(3), 0
    for d in [*range(1, 3000), *(r.getrandbits(32) >> r.randrange(20) | 1 for _ in range(3000)), M32, M32 - 1, 1 << 31, (1 << 31) + 1]:
        near = [k * d + e for k in (1, 2, M32 // d) for e in (-1, 0, 1)] + [M32, M32 - 1, 1 << 31, r.getrandbits(32)]
        wrong += any(Builder().op("shr", Builder().udiv(x, d), 0) != x // d for x in near if 0 <= x <= M32)
    good += not wrong
    if wrong:
        print(f"FAIL: {wrong} constant divisors")
    # Threads that leave a loop early wait behind it for the others.
    source = a.dir / "shaders/meet.comp"
    source.write_text("""#version 450
layout(local_size_x = 8) in; layout(binding = 0) buffer B { uint v[]; };
void main() { uint i = gl_LocalInvocationIndex, x = v[i]; for (;;) { if (x < 2u) break; x = (x & 1u) != 0u ? 3u * x + 1u : x >> 1; } v[i] = x + 0x1234567u; }""")
    text = compile_file(source).text
    behind = text[text.index("0x1234567"):]
    met = not any(line.endswith(":") or " br " in line for line in behind.splitlines()[1:])
    good += met
    if not met:
        print("FAIL: code behind a loop comes before the end of the loop")
    # What is not supported has to be reported.
    tests = {"shared uint x; layout(binding = 0) buffer B { uint v; }; void main() { x = v; v = x + 1u; }": "shared memory", "void main() { barrier(); }": "barriers",
             "layout(binding = 0) uniform sampler2D t; layout(binding = 0) buffer B { vec4 v; }; void main() { v = texelFetch(t, ivec2(0), 0); }": "images",
             "layout(binding = 0) buffer B { uint v; }; void main() { atomicAdd(v, 1u); }": "atomic operations",
             "layout(binding = 0) buffer B { double v; }; void main() { v *= 2.0; }": "64-bit type"}
    folder = a.dir / "shaders"
    for k, (body, message) in enumerate(tests.items()):
        source = folder / f"bad{k}.comp"
        source.write_text("#version 450\nlayout(local_size_x = 8) in;\n" + body)
        try:
            compile_file(source)
            print(f"FAIL: no error for {message}")
        except Unsupported as e:
            good += message in str(e)
            if message not in str(e):
                print(f"FAIL: {e} for {message}")
    return good, len(a.sims) + len(tests) + 2


# ------------------------------------------------------------------------- random
def random_program(job):
    folder, seed = job
    base = folder / f"rand{seed}"
    glsl, cpp, n = Gen(seed).program()
    base.with_suffix(".comp").write_text(glsl)
    base.with_suffix(".cpp").write_text(cpp)
    subprocess.run(["g++", "-O1", "-fwrapv", "-ffp-contract=off", "-w", "-o", base.with_suffix(".x"), base.with_suffix(".cpp"), "-lm"], check=True)
    want = subprocess.run([base.with_suffix(".x")], capture_output=True, check=True, timeout=60).stdout
    p = Program()
    p.shader("main", compile_file(base.with_suffix(".comp"), exact=True))
    p.buffer("output", 256 * n)
    p.run("main", (8,), {0: "output"})
    return p, want


def test_random(a, pool):
    first, count = map(int, a.seeds.split(":"))
    folder = a.dir / "shaders"
    folder.mkdir(parents=True, exist_ok=True)
    built = {}
    for seed, (p, want) in zip(range(first, first + count), pool.map(random_program, [(folder, s) for s in range(first, first + count)])):
        built[seed] = p, want

    def one(seed):
        p, want = built[seed]
        bad = []
        for sim in a.sims:
            got, text = simulate(a, sim, f"rand{seed}", p)
            if got != want:
                bad.append(f"FAIL {sim} seed {seed}: {text if got is None else 'not the results of the C++ program'}")
        return bad
    with cf.ThreadPoolExecutor(a.jobs) as threads:
        bad = [b for x in threads.map(one, built) for b in x]
    print("\n".join(bad[:20]))
    spilled = sum(p.shaders["main"].spilled > 0 for p, _ in built.values())
    print(f"{spilled} of {count} shaders need more than 64 registers")
    return count * len(a.sims) - len(bad), count * len(a.sims)


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("what", choices=["kernels", "math", "stages", "misc", "random"])
    p.add_argument("--jobs", type=int, default=8)
    p.add_argument("--sims", type=str.split, required=True)
    p.add_argument("--dir", type=pathlib.Path, required=True)
    p.add_argument("--seeds", default="1:200", help="first:count")
    a = p.parse_args()
    with cf.ProcessPoolExecutor(a.jobs) as pool:
        good, count = {"kernels": test_kernels, "math": test_math, "stages": test_stages, "misc": test_misc, "random": test_random}[a.what](a, pool)
    print(f"gpu shaders, {a.what}: {good} / {count} passed")
    sys.exit(good != count)
