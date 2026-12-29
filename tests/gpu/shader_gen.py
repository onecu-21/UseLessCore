#!/usr/bin/env python3
"""A random shader for a seed, in GLSL and as a C++ program that gives the same results.

Only operations with exactly defined results are used: no division by zero, no shift
by more than 31, no NaN, and `precise` floating point."""
import random

HEADER = r"""
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
namespace gl {  // hides the functions of the C library
typedef uint32_t uint;
#define precise
template <class T> struct V2 { T x, y; V2() {} explicit V2(T a) : x(a), y(a) {} V2(T a, T b) : x(a), y(b) {}
  T &operator[](int i) { return i ? y : x; } };
template <class T> struct V3 { T x, y, z; V3() {} explicit V3(T a) : x(a), y(a), z(a) {} V3(T a, T b, T c) : x(a), y(b), z(c) {}
  T &operator[](int i) { return i == 0 ? x : i == 1 ? y : z; } };
template <class T> struct V4 { T x, y, z, w; V4() {} explicit V4(T a) : x(a), y(a), z(a), w(a) {} V4(T a, T b, T c, T d) : x(a), y(b), z(c), w(d) {}
  T &operator[](int i) { return i == 0 ? x : i == 1 ? y : i == 2 ? z : w; } };
#define OPS(o) template <class T> V2<T> operator o(V2<T> a, V2<T> b) { return {T(a.x o b.x), T(a.y o b.y)}; } \
  template <class T> V3<T> operator o(V3<T> a, V3<T> b) { return {T(a.x o b.x), T(a.y o b.y), T(a.z o b.z)}; } \
  template <class T> V4<T> operator o(V4<T> a, V4<T> b) { return {T(a.x o b.x), T(a.y o b.y), T(a.z o b.z), T(a.w o b.w)}; }
OPS(+) OPS(-) OPS(*)
typedef V2<float> vec2; typedef V3<float> vec3; typedef V4<float> vec4;
typedef V2<int> ivec2; typedef V3<int> ivec3; typedef V4<int> ivec4;
typedef V2<uint> uvec2; typedef V3<uint> uvec3; typedef V4<uint> uvec4;
static float dot(vec2 a, vec2 b) { return a.x * b.x + a.y * b.y; }
static float dot(vec3 a, vec3 b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
static float dot(vec4 a, vec4 b) { return a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w; }
static uint floatBitsToUint(float f) { uint u; memcpy(&u, &f, 4); return u; }
static int findLSB(uint x) { return x ? __builtin_ctz(x) : -1; }
static int findMSB(uint x) { return x ? 31 - __builtin_clz(x) : -1; }
static int bitCount(uint x) { return __builtin_popcount(x); }
static uint bitfieldReverse(uint x) { uint r = 0; for (int i = 0; i < 32; i++) r |= (x >> i & 1) << (31 - i); return r; }
static uint bitfieldExtract(uint x, int o, int n) { return n == 0 ? 0 : x >> o & (n == 32 ? ~0u : (1u << n) - 1); }
static int bitfieldExtract(int x, int o, int n) { return n == 0 ? 0 : (int)((uint)x << (32 - n - o)) >> (32 - n); }
static uint bitfieldInsert(uint a, uint b, int o, int n) { uint m = (n == 32 ? ~0u : (1u << n) - 1) << o; return (a & ~m) | (b << o & m); }
static float roundEven(float x) { return nearbyintf(x); }
static float fract(float x) { return x - floorf(x); }
static float fma_(float a, float b, float c) { return __builtin_fmaf(a, b, c); }
static int min(int a, int b) { return a < b ? a : b; } static int max(int a, int b) { return a > b ? a : b; }
static uint min(uint a, uint b) { return a < b ? a : b; } static uint max(uint a, uint b) { return a > b ? a : b; }
static float min(float a, float b) { return b < a ? b : a; } static float max(float a, float b) { return a < b ? b : a; }
static float abs(float x) { return fabsf(x); } static int abs(int x) { return x < 0 ? (int)(0u - (uint)x) : x; }
static float sqrt(float x) { return sqrtf(x); } static float floor(float x) { return floorf(x); }
static float ceil(float x) { return ceilf(x); } static float trunc(float x) { return truncf(x); }
"""


class Gen:
    def __init__(self, seed):
        self.r = random.Random(seed)
        self.n, self.out, self.scope, self.loops, self.funcs = 0, [], [], 0, []
        self.busy = set()

    def name(self, k="v"):
        self.n += 1
        return f"{k}{self.n}"

    def var(self, t, write=False):
        c = [n for n, u in self.scope if u == t and not (write and n in self.busy)]
        return self.r.choice(c) if c else None

    def lit(self, t):
        r = self.r
        if t == "int":
            return str(r.choice([r.randrange(-9, 10), r.randrange(-100000, 100000)]))
        if t == "uint":
            return f"{r.choice([r.randrange(33), r.getrandbits(32), 1 << r.randrange(32)])}u"
        if t == "bool":
            return r.choice(["true", "false"])
        # Through a function, because glslang calculates constants with double precision
        return f"k({r.choice([0.5, 1.0, 2.0, -1.0, 0.25, 3.0, round(r.uniform(-50, 50), 2)])}f)"

    def e(self, t, d=3):
        r, e = self.r, self.e
        if t[-1].isdigit():
            return self.vec(t, d)
        v = self.var(t)
        if d <= 0 or r.random() < 0.15:
            return v if v and r.random() < 0.8 else self.lit(t)
        d -= 1
        k = r.random()
        vecs = [n for n, u in self.scope if u[-1].isdigit() and u.startswith({"int": "ivec", "uint": "uvec", "float": "vec"}.get(t, "?"))]
        if k < 0.12 and vecs:
            n = r.choice(vecs)
            size = int(dict(self.scope)[n][-1])
            return f"{n}[{e('int', d)} & 1]" if r.random() < 0.3 else f"{n}.{'xyzw'[r.randrange(size)]}"
        if k < 0.2:
            return f"({e('bool', d)} ? {e(t, d)} : {e(t, d)})"
        if k < 0.28 and self.funcs:
            f = [x for x in self.funcs if x[1] == t]
            if f:
                f = r.choice(f)
                return f"{f[0]}({', '.join(e(u, min(d, 1)) for u in f[2])})"
        if k < 0.34 and t in ("int", "uint", "float"):
            a = [n for n, u in self.scope if u == t + "[]"]
            if a:
                return f"{r.choice(a)}[{e('int', d)} & 7]"
        if t == "bool":
            u = r.choice(["int", "uint", "float"])
            return r.choice([lambda: f"({e(u, d)} {r.choice(['<', '<=', '>', '>=', '==', '!='])} {e(u, d)})", lambda: f"(!{e('bool', d)})",
                             lambda: f"({e('bool', d)} {r.choice(['&&', '||', '!='])} {e('bool', d)})"])()
        if t == "float":
            return r.choice([
                lambda: f"cl({e(t, d)} {r.choice('+-*')} {e(t, d)})", lambda: f"cl({e(t, d)} {r.choice('+-*')} {e(t, d)})",
                lambda: f"cl({e(t, d)} / {e(t, d)})", lambda: f"cl(sqrt(abs({e(t, d)})))",
                lambda: f"nz({r.choice(['floor', 'ceil', 'trunc', 'roundEven', 'abs', 'fract'])}({e(t, d)}))",
                lambda: f"nz({r.choice(['min', 'max'])}({e(t, d)}, {e(t, d)}))", lambda: f"float({e(r.choice(['int', 'uint']), d)} >> 12)",
                lambda: f"(-({e(t, d)}))", lambda: f"cl(fma_({e(t, d)}, {e(t, d)}, {e(t, d)}))",
                lambda: (lambda n: f"cl(dot({e(n, d)}, {e(n, d)}))")(r.choice(["vec2", "vec3", "vec4"]))])()
        s = r.choice(["int", "uint"])
        any_ = [lambda: f"({e(t, d)} {r.choice(['+', '-', '*', '&', '|', '^'])} {e(t, d)})"] * 4
        any_ += [lambda: f"({e(t, d)} {r.choice(['<<', '>>'])} ({e('int', d)} & 31))",
                 lambda: f"{r.choice(['min', 'max'])}({e(t, d)}, {e(t, d)})", lambda: f"(~{e(t, d)})",
                 lambda: f"{t}({e(s, d)})"]
        if t == "int":
            any_ += [lambda: f"int({e('float', d)})", lambda: f"({e('int', d)} / (({e('int', d)} & 1023) + {r.randrange(1, 9)}))",
                     lambda: f"int({e('bool', d)})", lambda: f"{r.choice(['findLSB', 'findMSB', 'bitCount'])}({e('uint', d)})",
                     lambda: f"bitfieldExtract({e('int', d)}, {r.randrange(16)}, {r.randrange(1, 17)})", lambda: f"abs({e('int', d)})"]
        else:
            any_ += [lambda: f"({e(t, d)} {r.choice('/%')} ({e(t, d)} | {1 << r.randrange(5)}u))", lambda: f"({e(t, d)} {r.choice('/%')} {r.randrange(1, 5000)}u)",
                     lambda: f"({e(t, d)} / {r.getrandbits(32) | 1}u)",
                     lambda: f"bitfieldReverse({e(t, d)})", lambda: f"bitfieldExtract({e(t, d)}, {e('int', 0)} & 15, {r.randrange(17)})",
                     lambda: f"bitfieldInsert({e(t, d)}, {e(t, d)}, {r.randrange(16)}, {r.randrange(17)})", lambda: f"uint(abs({e('float', d)}))"]
        return r.choice(any_)()

    def vec(self, t, d):
        r, n = self.r, int(t[-1])
        s = {"v": "float", "i": "int", "u": "uint"}[t[0]]
        v = self.var(t)
        if v and (d <= 0 or r.random() < 0.4):
            return v
        if d > 0 and r.random() < 0.4:
            x = f"({self.vec(t, d - 1)} {r.choice('+-*')} {self.vec(t, d - 1)})"
            return f"cv({x})" if s == "float" else x
        return f"{t}({', '.join(self.e(s, d - 1) for _ in range(n))})"

    def line(self, s, depth):
        self.out.append("  " * depth + s)

    def declare(self, depth, t=None):
        r = self.r
        t = t or r.choice(["int", "uint", "float", "float", "bool", "vec2", "vec3", "vec4", "ivec2", "ivec3", "uvec4"])
        n = self.name()
        if t in ("int", "uint", "float") and r.random() < 0.15:
            self.line(f"{t} {n}[8];", depth)
            i = self.name("i")
            self.line(f"for (int {i} = 0; {i} < 8; {i}++) {n}[{i}] = {self.e(t, 1)};", depth)
            self.scope.append((n, t + "[]"))
            return
        self.line(f"{'precise ' if t in ('float', 'vec2', 'vec3', 'vec4') else ''}{t} {n} = {self.e(t)};", depth)
        self.scope.append((n, t))

    def assign(self, depth):
        r = self.r
        c = [x for x in self.scope if x[0] not in self.busy]
        if not c:
            return self.declare(depth)
        n, t = r.choice(c)
        if t.endswith("[]"):
            self.line(f"{n}[{self.e('int', 1)} & 7] = {self.e(t[:-2])};", depth)
        elif t[-1].isdigit() and r.random() < 0.5:
            s = {"v": "float", "i": "int", "u": "uint"}[t[0]]
            at = f"[{self.e('int', 1)} & 1]" if r.random() < 0.3 else "." + "xyzw"[r.randrange(int(t[-1]))]
            self.line(f"{n}{at} = {self.e(s)};", depth)
        else:
            self.line(f"{n} = {self.e(t)};", depth)

    def block(self, depth, level, loop=False, result=None):
        r = self.r
        keep = len(self.scope)
        for _ in range(r.randrange(1, 4 + level)):
            k = r.random()
            if k < 0.3:
                self.declare(depth)
            elif k < 0.6 or level <= 0:
                self.assign(depth)
            elif k < 0.75:
                self.line(f"if ({self.e('bool')}) {{", depth)
                self.block(depth + 1, level - 1, loop, result)
                if r.random() < 0.5:
                    self.line("} else {", depth)
                    self.block(depth + 1, level - 1, loop, result)
                self.line("}", depth)
            elif k < 0.88 and self.loops < 2:
                i = self.name("i")
                self.loops += 1
                n = r.randrange(1, 7)
                if r.random() < 0.6:
                    self.line(f"for (int {i} = 0; {i} < {r.choice([str(n), f'({self.e(chr(105) + chr(110) + chr(116), 1)} & 7)'])}; {i}++) {{", depth)
                    end = "}"
                else:
                    self.line(f"int {i} = 0;", depth)
                    self.line("do {", depth)
                    self.line(f"  {i}++;", depth)
                    end = f"}} while ({i} < {n} && {self.e('bool', 2)});"
                self.scope.append((i, "int"))
                self.busy.add(i)
                self.block(depth + 1, level - 1, True, result)
                self.line(end, depth)
                if end == "}":
                    self.scope.remove((i, "int"))
                self.loops -= 1
            elif k < 0.94:
                self.line(f"switch ({self.e('int', 2)} & 3) {{", depth)
                for c in r.sample(range(4), r.randrange(1, 4)):
                    self.line(f"case {c}: {{", depth)
                    self.block(depth + 1, level - 1, False, result)
                    self.line("}" + ("" if r.random() < 0.25 else " break;"), depth)
                if r.random() < 0.6:
                    self.line("default: {", depth)
                    self.block(depth + 1, level - 1, False, result)
                    self.line("}", depth)
                self.line("}", depth)
            elif loop:
                self.line(f"if ({self.e('bool', 2)}) {r.choice(['break', 'continue'])};", depth)
            elif result:
                self.line(f"if ({self.e('bool', 2)}) return {self.e(result, 2)};", depth)
        del self.scope[keep:]

    def program(self):
        """Returns GLSL, C++ and the number of words that every thread writes."""
        r = self.r
        types = ["int", "uint", "float"]
        for _ in range(r.randrange(3)):
            t, args = r.choice(types), [r.choice(types) for _ in range(r.randrange(1, 4))]
            names = [self.name("a") for _ in args]
            f = self.name("f")
            self.line(f"{t} {f}({', '.join(f'{u} {n}' for u, n in zip(args, names))}) {{", 0)
            self.scope = list(zip(names, args))
            self.block(1, 2, result=t)
            self.line(f"  {'precise ' if t == 'float' else ''}{t} r = {self.e(t)};", 0)
            self.line("  return r;", 0)
            self.line("}", 0)
            self.funcs.append((f, t, args))
        functions, self.out = self.out, []
        self.scope = [("id", "uint"), ("x0", "int"), ("y0", "float")]
        self.busy |= {"id"}
        many = r.random() < 0.15  # needs more registers than there are
        for _ in range(80 if many else r.randrange(3, 9)):
            self.declare(1)
        for _ in range(r.randrange(1, 4)):
            self.block(1, 3)
        results = []
        for n, t in self.scope:
            if t.endswith("[]"):
                results += [f"{'floatBitsToUint(nz' if t[0] == 'f' else 'uint('}({n}[{k}]))" for k in range(0, 8, 3)]
            elif t[-1].isdigit():
                results += [f"floatBitsToUint(nz({n}.{c}))" if t[0] == "v" else f"uint({n}.{c})" for c in "xyzw"[:int(t[-1])]]
            else:
                results.append(f"floatBitsToUint(nz({n}))" if t == "float" else f"uint({n})")
        body, f = "\n".join(self.out), "\n".join(functions)
        help_ = "\n".join(["float k(float x) { return x; }", "float cl(float x) { return abs(x) < 1000000.0f ? x : 1.5f; }", "float nz(float x) { return x == 0.0f ? 0.0f : x; }"]
                          + [f"vec{n} cv(vec{n} v) {{ return vec{n}({', '.join(f'cl(v.{c})' for c in 'xyzw'[:n])}); }}" for n in (2, 3, 4)])
        start = "  int x0 = int(id * 2654435769u) >> 7;\n  float y0 = float(x0 >> 5) * 0.001f;\n"
        n = len(results)
        glsl = ("#version 450\n#define fma_ fma\nlayout(local_size_x = 8) in;\nlayout(std430, binding = 0) writeonly buffer Out { uint o[]; };\n"
                + help_ + "\n" + f + "\nvoid main() {\n  uint id = gl_GlobalInvocationID.x;\n" + start + body + "\n"
                + "\n".join(f"  o[id * {n}u + {k}u] = {x};" for k, x in enumerate(results)) + "\n}\n")
        cpp = (HEADER + help_ + "\n" + f + "\nvoid run(uint id, uint *o) {\n" + start + body + "\n"
               + "\n".join(f"  o[{k}] = {x};" for k, x in enumerate(results))
               + f"\n}}\n}}\nint main() {{ static uint32_t o[{n}]; for (uint32_t i = 0; i < 64; i++) {{ gl::run(i, o); fwrite(o, 4, {n}, stdout); }} }}\n")
        return glsl, cpp, n
