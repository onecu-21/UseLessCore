"""SPIR-V to the form in ir.py: every vector and matrix becomes single values.

Supported: one entry point with 32-bit types, storage and uniform buffers, plain uniforms,
stage inputs and outputs, local arrays, all control flow, and most of GLSL.std.450.
Not supported: images, shared memory, barriers, atomics, 16- and 64-bit types."""
import struct

from ir import M32, Block, Builder, V, fbits

# Words of the block that the argument of the threads points to
A_SCRATCH, A_UNIFORMS, A_INPUTS, A_OUTPUTS, A_GROUPS = 0, 2, 3, 4, 5
A_UBO, A_SSBO, A_SSBO_SIZE, A_WORDS = 8, 24, 40, 56
FUNCTION, PRIVATE = 7, 6


class Unsupported(Exception):
    pass


def text(words):
    return struct.pack(f"<{len(words)}I", *words).split(b"\0")[0].decode()


class Ptr:
    """Where something is. layout: `ex` with the offsets of the module, `tight` or
    `slot` (16 bytes for each location)."""

    def __init__(self, type, addr, layout, pure=False, mat=None, step=4, values=None, sink=False):
        self.type, self.addr, self.layout, self.pure = type, addr, layout, pure
        self.mat, self.step, self.values, self.sink = mat, step, values, sink

    def to(self, type, addr, **k):
        p = Ptr(type, addr, self.layout, self.pure, self.mat, 4, None, self.sink)
        for n, v in k.items():
            setattr(p, n, v)
        return p


class Module:
    def __init__(self, data):
        w = struct.unpack(f"<{len(data) // 4}I", data)
        if w[0] != 0x07230203:
            raise Unsupported("not SPIR-V")
        self.names, self.deco, self.mdeco, self.types, self.consts = {}, {}, {}, {}, {}
        self.vars, self.exts, self.modes, self.entry, self.functions = {}, {}, {}, None, {}
        self.type_of = {}
        i, f = 5, None
        while i < len(w):
            n, op = w[i] >> 16, w[i] & 0xFFFF
            self.one(op, w[i + 1:i + n], f)
            if op == 54:
                f = self.functions[w[i + 2]] = []
            elif op == 56:
                f = None
            elif f is not None:
                f.append((op, w[i + 1:i + n]))
            i += n

    def one(self, op, a, inside):
        t = self.types
        if op == 5:
            self.names[a[0]] = text(a[1:])
        elif op == 11:
            self.exts[a[0]] = text(a[1:])
        elif op == 15:
            if self.entry is None:
                self.entry = a[1]
                self.stage = a[0]
        elif op == 16:
            self.modes[a[1]] = a[2:]
        elif op == 71:
            self.deco.setdefault(a[0], {})[a[1]] = a[2] if len(a) > 2 else 1
        elif op == 72:
            self.mdeco.setdefault((a[0], a[1]), {})[a[2]] = a[3] if len(a) > 3 else 1
        elif op == 19:
            t[a[0]] = ("void",)
        elif op == 20:
            t[a[0]] = ("bool",)
        elif op in (21, 22):
            if a[1] != 32:
                raise Unsupported(f"{a[1]}-bit type")
            t[a[0]] = ("float",) if op == 22 else ("int", a[2])
        elif op == 23:
            t[a[0]] = ("vec", a[1], a[2])
        elif op == 24:
            t[a[0]] = ("mat", a[1], a[2])
        elif op == 28:
            t[a[0]] = ("arr", a[1], self.consts[a[2]][0], a[0])
        elif op == 29:
            t[a[0]] = ("arr", a[1], 0, a[0])
        elif op == 30:
            t[a[0]] = ("struct", a[1:], a[0])
        elif op == 32:
            t[a[0]] = ("ptr", a[1], a[2])
        elif op in (25, 26, 27):
            raise Unsupported("images")
        elif op in (41, 48):
            self.consts[a[1]] = [1]
        elif op in (42, 49):
            self.consts[a[1]] = [0]
        elif op in (43, 50):
            self.consts[a[1]] = [a[2]]
        elif op in (44, 51):
            self.consts[a[1]] = [x for y in a[2:] for x in self.consts[y]]
        elif op in (46, 1):
            self.consts[a[1]] = [0] * self.count(a[0])
        elif op == 52:
            raise Unsupported("calculations with specialization constants")
        elif op == 59:
            self.vars[a[1]] = (t[a[0]], a[2], a[3] if len(a) > 3 else None)
        if op in (41, 42, 43, 44, 46, 48, 49, 50, 51, 1, 59):
            self.type_of[a[1]] = a[0]

    def count(self, tid):
        """How many single values a type has."""
        t = self.types[tid]
        if t[0] in ("bool", "int", "float"):
            return 1
        if t[0] in ("vec", "mat"):
            return self.count(t[1]) * t[2]
        if t[0] == "arr":
            return self.count(t[1]) * t[2]
        if t[0] == "struct":
            return sum(self.count(m) for m in t[1])
        raise Unsupported(f"value of type {t[0]}")

    def slots(self, tid):
        t = self.types[tid]
        if t[0] in ("mat", "arr"):
            return self.slots(t[1]) * t[2]
        if t[0] == "struct":
            return sum(self.slots(m) for m in t[1])
        return 1


class Lower(Builder):
    def __init__(self, module, name):
        super().__init__()
        self.m, self.name, self.values = module, name, {}
        self.sizes = {}
        self.data, self.frame = [], 0        # constant arrays; bytes of scratch memory
        self.uniforms, self.in_slots, self.out_slots = {}, 1, 1
        self.blocks = self.graph(module.functions[module.entry])
        self.run()

    # ------------------------------------------------------------ control flow
    def graph(self, code):
        raw, order, cur = {}, [], None
        for op, a in code:
            if op == 248:
                cur = raw[a[0]] = []
                order.append(a[0])
            elif cur is not None:
                cur.append((op, a))
        blocks = {n: Block(f"b{n}") for n in order}
        self.raw, self.edges = {}, {}
        extra = 0
        for n in order:
            b, body = blocks[n], raw[n]
            self.raw[b] = body[:-1]
            op, a = body[-1]
            for o, x in body[:-1]:
                if o == 246:
                    b.merge, b.cont = blocks[x[0]], blocks[x[1]]
                elif o == 247:
                    b.merge = blocks[x[0]]
            b.end, b.test = op, None
            if op == 249:
                b.succs = [blocks[a[0]]]
            elif op == 250:
                b.succs, b.test = [blocks[a[1]], blocks[a[2]]], (a[0], None)
                if a[1] == a[2]:
                    b.succs, b.test = b.succs[:1], None
            elif op == 251:  # a chain of comparisons
                cases = [(a[i], blocks[a[i + 1]]) for i in range(2, len(a), 2)]
                other, c = blocks[a[1]], b
                cases = [x for x in cases if x[1] is not other]
                if not cases:
                    c.succs = [other]
                for i, (v, target) in enumerate(cases):
                    self.edges.setdefault((b, target), []).append(c)
                    if i + 1 < len(cases):
                        extra += 1
                        nxt = Block(f"{b.name}_{extra}")
                        self.raw[nxt] = []
                        nxt.end = 250
                    else:
                        nxt = other
                        self.edges.setdefault((b, other), []).append(c)
                    c.succs, c.test = [target, nxt], (a[0], v)
                    c = nxt
        # The merge block goes behind all blocks of its construct: threads that
        # come first wait there for the others.
        seen, post = set(), []

        def visit(first):
            stack = [(first, None)]
            while stack:
                b, it = stack.pop()
                if it is None:
                    if b in seen:
                        continue
                    seen.add(b)
                    it = iter([x for x in (b.merge, b.cont) if x] + b.succs[::-1])
                for s in it:
                    if s not in seen:
                        stack.append((b, it))
                        stack.append((s, None))
                        break
                else:
                    post.append(b)

        visit(blocks[order[0]])
        reach, todo = set(), [blocks[order[0]]]
        while todo:
            b = todo.pop()
            if b not in reach:
                reach.add(b)
                todo += b.succs
        result = [b for b in post[::-1] if b in reach]
        self.by_id = blocks
        for b in result:
            for s in b.succs:
                s.preds.append(b)
        # Dominators
        num = {b: i for i, b in enumerate(result)}
        done = {result[0]}
        changed = True
        while changed:
            changed = False
            for b in result[1:]:
                new = None
                for p in b.preds:
                    if p in done:
                        if new is None:
                            new = p
                        else:
                            x = p
                            while x is not new:
                                while num[x] > num[new]:
                                    x = x.idom
                                while num[new] > num[x]:
                                    new = new.idom
                if new is not b.idom:
                    b.idom, changed = new, True
                if new is not None:
                    done.add(b)
        return result

    def run(self):
        m = self.m
        self.block = self.blocks[0]
        self.stored = set()
        root = {}
        for b in self.blocks:
            for op, a in self.raw[b]:
                if op in (65, 66):
                    root[a[1]] = a[2]
                if op in (62, 63):
                    self.stored.add(a[0])
        for p in list(self.stored):
            while p in root:
                p = root[p]
            self.stored.add(p)
        # A local array that gets a constant once and is only read then is data.
        count, self.constant_stores = {}, set()
        for b in self.blocks:
            for op, a in self.raw[b]:
                if op in (62, 63):
                    p = a[0]
                    while p in root:
                        p = root[p]
                    count.setdefault(p, []).append(a[1] if op == 62 and p == a[0] else None)
        self.once = {p: x[0] for p, x in count.items() if len(x) == 1 and x[0] in m.consts}
        for tid_var in sorted(m.vars):
            if m.vars[tid_var][1] != FUNCTION:
                self.variable(tid_var)
        phis = []
        for b in self.blocks:
            self.block = b
            for op, a in self.raw[b]:
                if op == 245:
                    v = [V("phi", "bool" if m.types[a[0]][0] == "bool" else "", [], b) for _ in range(m.count(a[0]))]
                    b.phis += v
                    m.type_of[a[1]] = a[0]
                    self.values[a[1]] = v
                    phis.append((b, v, a[2:]))
                elif op not in (246, 247, 8, 317, 0):
                    self.instruction(op, a)
            if b.test:
                x = self.get(b.test[0])[0]
                b.cond = x if b.test[1] is None else self.op("iset", x, b.test[1], sub="eq")
            if b.end in (252, 4416, 5380):
                self.st(self.arg(A_OUTPUTS, True), 4, 1)
        for b, vs, a in phis:
            args = {}
            for i in range(0, len(a), 2):
                p = self.by_id[a[i + 1]]
                for q in self.edges.get((p, b), [p]):
                    args[q] = self.get(a[i])
            for k, v in enumerate(vs):
                v.args = [args[p][k] for p in b.preds]

    # ---------------------------------------------------------------- memory
    def arg(self, word, per_thread=False):
        """A word of the argument block; or the place of this thread in inputs or outputs."""
        v = self.op("ldp", self.op("iadd", self.op("movs", sub="arg"), 4 * word), sub="w")
        if per_thread:
            v = self.op("iadd", self.op("imul", self.op("movs", sub="thread"),
                                        self.size("in" if word == A_INPUTS else "out")), v)
        return v

    def size(self, what):
        """A number that is only known at the end: bytes of a thread in memory"""
        return self.sizes.setdefault(what, V("size", what, [], None))

    def st(self, addr, offset, value):
        self.emit("st", "w", [self.op("iadd", addr, offset), value])

    def scratch(self, size):
        base = self.op("iadd", self.op("imul", self.op("movs", sub="hart"), self.size("frame")), self.arg(A_SCRATCH))
        at = self.frame
        self.frame += size
        return self.op("iadd", base, at)

    def variable(self, i):
        m = self.m
        (_, storage, tid), _, init = m.vars[i]
        deco, t, home = m.deco.get(i, {}), m.types[tid], self.block
        self.block = self.blocks[0]
        name = m.names.get(i, f"v{i}")
        if storage in (FUNCTION, PRIVATE):
            size = 4 * m.count(tid)
            if init is None and i in self.once:
                init = self.once[i]
                self.constant_stores.add(i)
            if init is not None and (i not in self.stored or i in self.constant_stores):
                label = f"{self.name}_data{len(self.data)}"
                self.data.append((label, m.consts[init]))
                p = Ptr(tid, self.emit("symbol", label, []), "tight", pure=True)
            else:
                p = Ptr(tid, self.scratch(size), "tight")
                if init is not None:
                    self.block = home
                    self.store(p, self.get(init))
        elif storage in (2, 12, 9):  # uniform and storage buffers
            ssbo = storage == 12 or 3 in m.deco.get(tid, {})
            n = deco.get(33, 0)
            if storage == 9 or n > 15 or t[0] == "arr":
                raise Unsupported("push constants, arrays of blocks and bindings above 15")
            p = Ptr(tid, self.arg((A_SSBO if ssbo else A_UBO) + n), "ex", pure=not ssbo)
            p.binding = n
        elif storage == 0:
            at = sum(4 * m.count(x[1]) for x in self.uniforms.values())
            self.uniforms[name] = (at, tid)
            p = Ptr(tid, self.op("iadd", self.arg(A_UNIFORMS), at), "tight", pure=True)
        elif storage in (1, 3):
            p = self.interface(tid, deco, storage == 1)
        else:
            raise Unsupported("shared memory" if storage == 4 else f"storage class {storage}")
        self.values[i] = p
        self.block = home

    def interface(self, tid, deco, is_input):
        m, t = self.m, self.m.types[tid]
        if 11 in deco and is_input:
            v = self.builtin(deco[11])
            return Ptr(tid, None, "slot", values=v)
        base = self.arg(A_INPUTS if is_input else A_OUTPUTS, True)
        if 11 in deco:
            if deco[11] in (0, 22):  # Position and FragDepth are first.
                return Ptr(tid, base, "slot")
            return Ptr(tid, None, "slot", sink=True)
        if t[0] == "struct" and 11 in m.mdeco.get((t[2], 0), {}):
            return Ptr(tid, base, "slot")
        n = 1 + deco.get(30, 0)
        if is_input:
            self.in_slots = max(self.in_slots, n + m.slots(tid))
        else:
            self.out_slots = max(self.out_slots, n + m.slots(tid))
        return Ptr(tid, self.op("iadd", base, 16 * n + 4 * deco.get(31, 0)), "slot")

    def builtin(self, n):
        local = [self.m.modes[17][k] if 17 in self.m.modes else 1 for k in range(3)]
        thread = self.op("movs", sub="thread")
        if n in (42, 5):
            return [thread]
        if n in (43, 6):
            return [0]
        if n == 15:
            a = self.arg(A_INPUTS, True)
            return [self.op("ldp", self.op("iadd", a, 4 * k), sub="w") for k in range(4)]
        if n == 24:
            return [self.arg(A_GROUPS + k) for k in range(3)]
        if n == 25:
            return local
        size = local[0] * local[1] * local[2]
        index, group = self.op("urem", thread, size), self.op("udiv", thread, size)
        if n == 29:
            return [index]
        lid = [self.op("urem", index, local[0]) if local[1] * local[2] > 1 else index,
               self.op("urem", self.op("udiv", index, local[0]), local[1]), self.op("udiv", index, local[0] * local[1])]
        if n == 27:
            return lid
        nx, ny = self.arg(A_GROUPS), self.arg(A_GROUPS + 1)
        row = self.op("udiv", group, nx)
        wid = [self.op("urem", group, nx), self.op("urem", row, ny), self.op("udiv", row, ny)]
        if n == 26:
            return wid
        if n == 28:
            return [self.op("iadd", self.op("imul", w, s), i) for w, s, i in zip(wid, local, lid)]
        raise Unsupported(f"built-in input {n}")

    def access(self, p, i):
        m, t = self.m, self.m.types[p.type]
        if p.sink:
            return p.to(t[1][i] if t[0] == "struct" else t[1], None)
        if p.values is not None:
            n = m.count(t[1])
            if isinstance(i, int):
                return p.to(t[1], None, values=p.values[i * n:(i + 1) * n])
            return p.to(t[1], None, values=[self.pick(p.values[k::n], i) for k in range(n)])
        if t[0] == "struct":
            d = m.mdeco.get((t[2], i), {})
            if p.layout == "ex":
                return p.to(t[1][i], self.op("iadd", p.addr, d[35]), mat=(d.get(7), 4 in d))
            if 11 in d:
                return p.to(t[1][i], p.addr, sink=d[11] != 0)
            size = sum((16 * m.slots(x) if p.layout == "slot" else 4 * m.count(x)) for x in t[1][:i])
            return p.to(t[1][i], self.op("iadd", p.addr, size))
        step, comp = p.step, 4
        if t[0] == "arr":
            step = m.deco[t[3]][6] if p.layout == "ex" else 16 * m.slots(t[1]) if p.layout == "slot" else 4 * m.count(t[1])
        elif t[0] == "mat":
            if p.layout == "ex":
                step, comp = (4, p.mat[0]) if p.mat[1] else (p.mat[0], 4)
            else:
                step = 16 if p.layout == "slot" else 4 * m.count(t[1])
        return p.to(t[1], self.op("iadd", p.addr, self.op("imul", i, step)), step=comp)

    def parts(self, tid):
        t = self.m.types[tid]
        return len(t[1]) if t[0] == "struct" else t[2] if t[0] in ("vec", "mat", "arr") else 0

    def load(self, p):
        n = self.parts(p.type)
        if p.values is not None:
            return p.values
        if p.sink:
            return [0] * self.m.count(p.type)
        if not n:
            return [self.op("ldp" if p.pure else "ld", p.addr, sub="w")]
        return [v for i in range(n) for v in self.load(self.access(p, i))]

    def store(self, p, values):
        if p.sink:
            return
        n = self.parts(p.type)
        if not n:
            self.emit("st", "w", [p.addr, values[0]])
            return
        at = 0
        for i in range(n):
            q = self.access(p, i)
            k = self.m.count(q.type)
            self.store(q, values[at:at + k])
            at += k

    # ----------------------------------------------------------- instructions
    def get(self, i):
        v = self.values.get(i)
        return self.m.consts[i] if v is None else v

    def pick(self, values, i):
        r = values[-1]
        for k in range(len(values) - 2, -1, -1):
            r = self.op("sel", self.op("iset", i, k, sub="eq"), values[k], r)
        return r

    def dot(self, a, b, exact=False):
        s = self.op("fmul", a[0], b[0], exact=exact)
        for x, y in zip(a[1:], b[1:]):
            s = self.op("fadd", s, self.op("fmul", x, y, exact=exact), exact=exact)
        return s

    def offset(self, tid, path):
        """The place of a part in the list of values, and its type."""
        at = 0
        for i in path:
            t = self.m.types[tid]
            if t[0] == "struct":
                at += sum(self.m.count(x) for x in t[1][:i])
                tid = t[1][i]
            else:
                tid = t[1]
                at += i * self.m.count(tid)
        return at, self.m.count(tid)

    SAME = {128: "iadd", 130: "isub", 132: "imul", 129: "fadd", 133: "fmul", 134: "udiv", 135: "idiv", 136: "fdiv", 137: "urem",
            138: "irem", 194: "shr", 195: "asr", 196: "shl", 197: "or", 198: "xor", 199: "and", 166: "or", 167: "and", 165: "xor"}
    COMPARE = {170: ("iset", "eq"), 171: ("iset", "ne"), 172: ("uset", "gt"), 173: ("iset", "gt"), 174: ("uset", "ge"), 175: ("iset", "ge"),
               176: ("uset", "lt"), 177: ("iset", "lt"), 178: ("uset", "le"), 179: ("iset", "le"), 180: ("fset", "eq"),
               183: ("fset", "ne"), 184: ("fset", "lt"), 186: ("fset", "gt"), 188: ("fset", "le"), 190: ("fset", "ge"), 164: ("iset", "eq")}
    UNORDERED = {185: "ge", 187: "le", 189: "gt", 191: "lt"}

    def instruction(self, op, a):
        m, g, o = self.m, self.get, self.op
        if op == 59:
            m.vars[a[1]] = (m.types[a[0]], a[2], a[3] if len(a) > 3 else None)
            return self.variable(a[1])
        if op == 62 and a[0] in self.constant_stores:
            return None
        if op == 62:
            return self.store(self.values[a[0]], g(a[1]))
        if op == 63:
            return self.store(self.values[a[0]], self.load(self.values[a[1]]))
        if op == 225:  # memory barrier: every thread's accesses are in order
            return None
        if op in (224, 57) or 227 <= op <= 242:
            raise Unsupported({224: "barriers", 57: "calls that are not inlined"}.get(op, "atomic operations"))
        tid, res = a[0], a[1]
        x = a[2:]
        exact = 42 in m.deco.get(res, {})
        m.type_of[res] = tid
        if op in (65, 66):
            p = self.values[x[0]]
            for i in x[1:]:
                p = self.access(p, g(i)[0])
            r = p
        elif op == 61:
            r = self.load(self.values[x[0]])
        elif op == 68:
            p = self.values[x[0]]
            st = m.types[p.type]
            off, stride = m.mdeco[(st[2], x[1])][35], m.deco[m.types[st[1][x[1]]][3]][6]
            r = [o("udiv", o("isub", self.arg(A_SSBO_SIZE + p.binding), off), stride)]
        elif op in self.SAME:
            r = [o(self.SAME[op], p, q, exact=exact) for p, q in zip(g(x[0]), g(x[1]))]
        elif op == 131:
            r = [o("fadd", p, o("fneg", q), exact=exact) for p, q in zip(g(x[0]), g(x[1]))]
        elif op in self.COMPARE:
            n, s = self.COMPARE[op]
            r = [o(n, p, q, sub=s) for p, q in zip(g(x[0]), g(x[1]))]
        elif op in self.UNORDERED:
            r = [o("xor", o("fset", p, q, sub=self.UNORDERED[op]), 1) for p, q in zip(g(x[0]), g(x[1]))]
        elif op in (181, 182):
            r = [o("or", o("fset", p, q, sub="lt"), o("fset", p, q, sub="gt")) for p, q in zip(g(x[0]), g(x[1]))]
            r = [o("xor", v, 1) for v in r] if op == 181 else r
        elif op == 168:
            r = [o("xor", v, 1) for v in g(x[0])]
        elif op == 200:
            r = [o("xor", v, M32) for v in g(x[0])]
        elif op == 126:
            r = [o("isub", 0, v) for v in g(x[0])]
        elif op == 127:
            r = [o("fneg", v) for v in g(x[0])]
        elif op in (109, 110):
            r = [o("f2u" if op == 109 else "f2i", v, sub="rz") for v in g(x[0])]
        elif op in (111, 112):
            r = [o("i2f" if op == 111 else "u2f", v) for v in g(x[0])]
        elif op in (124, 83, 400):
            r = g(x[0])
        elif op == 80:
            r = [v for i in x for v in g(i)]
        elif op == 81:
            at, n = self.offset(m.type_of[x[0]], x[1:])
            r = g(x[0])[at:at + n]
        elif op == 82:
            at, n = self.offset(tid, x[2:])
            r = list(g(x[1]))
            r[at:at + n] = g(x[0])
        elif op == 79:
            both = list(g(x[0])) + list(g(x[1]))
            r = [both[i] if i != M32 else 0 for i in x[2:]]
        elif op == 77:
            r = [self.pick(g(x[0]), g(x[1])[0])]
        elif op == 78:
            i = g(x[2])[0]
            r = [o("sel", o("iset", i, k, sub="eq"), g(x[1])[0], v) for k, v in enumerate(g(x[0]))]
        elif op == 84:
            c = m.types[m.type_of[x[0]]]
            rows, v = m.types[c[1]][2], g(x[0])
            r = [v[k * rows + j] for j in range(rows) for k in range(c[2])]
        elif op == 139:
            r = []
            for p, q in zip(g(x[0]), g(x[1])):
                k = o("irem", p, q)
                wrong = o("and", o("iset", k, 0, sub="ne"), o("iset", o("xor", k, q), 0, sub="lt"))
                r.append(o("sel", wrong, o("iadd", k, q), k))
        elif op in (140, 141):
            r = [o("fadd", p, o("fneg", o("fmul", q, self.whole(o("fdiv", p, q), "rz" if op == 140 else "rd"))))
                 for p, q in zip(g(x[0]), g(x[1]))]
        elif op in (142, 143):
            r = [o("fmul", v, g(x[1])[0], exact=exact) for v in g(x[0])]
        elif op == 144:
            v, w = g(x[0]), g(x[1])
            r = [self.dot(v, w[k:k + len(v)], exact) for k in range(0, len(w), len(v))]
        elif op == 145:
            r = self.mat_vec(g(x[0]), g(x[1]), exact)
        elif op == 146:
            v, n = g(x[1]), m.types[m.type_of[x[0]]][2]
            r = [c for k in range(0, len(v), n) for c in self.mat_vec(g(x[0]), v[k:k + n], exact)]
        elif op == 147:
            r = [o("fmul", p, q, exact=exact) for q in g(x[1]) for p in g(x[0])]
        elif op == 148:
            r = [self.dot(g(x[0]), g(x[1]), exact)]
        elif op in (149, 150):
            p, q = g(x[0]), g(x[1])
            s = [o("iadd" if op == 149 else "isub", i, j) for i, j in zip(p, q)]
            r = s + [o("uset", i, j, sub="lt") for i, j in (zip(s, p) if op == 149 else zip(p, q))]
        elif op in (151, 152):
            p, q = g(x[0]), g(x[1])
            r = [o("imul", i, j) for i, j in zip(p, q)] + [o("umulh" if op == 151 else "imulh", i, j) for i, j in zip(p, q)]
        elif op in (154, 155):
            r = g(x[0])[:1]
            for v in g(x[0])[1:]:
                r = [o("or" if op == 154 else "and", r[0], v)]
        elif op == 156:
            r = [o("fset", v, v, sub="ne") for v in g(x[0])]
        elif op == 157:
            r = [o("iset", o("and", v, 0x7FFFFFFF), 0x7F800000, sub="eq") for v in g(x[0])]
        elif op == 169:
            c, p, q = g(x[0]), g(x[1]), g(x[2])
            r = [o("sel", c[k] if len(c) > 1 else c[0], p[k], q[k]) for k in range(len(p))]
        elif op == 201:
            at, n = g(x[2])[0], g(x[3])[0]
            mask = o("shl", self.ones(n), at)
            r = [o("or", o("and", p, o("xor", mask, M32)), o("and", o("shl", q, at), mask)) for p, q in zip(g(x[0]), g(x[1]))]
        elif op in (202, 203):
            at, n = g(x[1])[0], g(x[2])[0]
            r = []
            for v in g(x[0]):
                if op == 203:
                    r.append(o("and", o("shr", v, at), self.ones(n)))
                else:
                    k = o("isub", 32, n)
                    r.append(o("sel", o("iset", n, 0, sub="eq"), 0, o("asr", o("shl", o("shr", v, at), k), k)))
        elif op == 204:
            r = [self.reverse(v) for v in g(x[0])]
        elif op == 205:
            r = [self.bits(v) for v in g(x[0])]
        elif op == 1:
            r = [0] * m.count(tid)
        elif op == 12:
            if m.exts[x[0]] != "GLSL.std.450":
                return None
            r = self.ext(x[1], [self.values[i] if isinstance(self.values.get(i), Ptr) else g(i) for i in x[2:]], tid, exact)
        else:
            raise Unsupported(f"SPIR-V instruction {op}")
        self.values[res] = r
        return None

    def mat_vec(self, mat, v, exact):
        n = len(mat) // len(v)
        return [self.dot(mat[k::n], v, exact) for k in range(n)]

    def ones(self, n):
        return self.op("sel", self.op("uset", n, 31, sub="gt"), M32, self.op("iadd", self.op("shl", 1, n), M32))

    def reverse(self, v):
        o = self.op
        for s, k in ((1, 0x55555555), (2, 0x33333333), (4, 0x0F0F0F0F), (8, 0x00FF00FF)):
            v = o("or", o("and", o("shr", v, s), k), o("shl", o("and", v, k), s))
        return o("or", o("shr", v, 16), o("shl", v, 16))

    def bits(self, v):
        o = self.op
        v = o("isub", v, o("and", o("shr", v, 1), 0x55555555))
        v = o("iadd", o("and", v, 0x33333333), o("and", o("shr", v, 2), 0x33333333))
        v = o("and", o("iadd", v, o("shr", v, 4)), 0x0F0F0F0F)
        return o("shr", o("imul", v, 0x01010101), 24)

    # ------------------------------------------------------------- GLSL.std.450
    def f(self, x):
        return fbits(x)

    def mul(self, a, b):
        return self.op("fmul", a, b)

    def add(self, a, b):
        return self.op("fadd", a, b)

    def neg(self, a):
        return self.op("fneg", a)

    def poly(self, x, c):
        r = fbits(c[-1])
        for k in c[-2::-1]:
            r = self.op("fadd", self.op("fmul", r, x), fbits(k))
        return r

    def whole(self, x, mode):
        """Round to a whole number. Large numbers are whole already."""
        o = self.op
        big = o("fset", o("fabs", x), fbits(8388608.0), sub="lt")
        return o("sel", big, o("i2f", o("f2i", x, sub=mode)), x)

    def exp2(self, x):
        o = self.op
        x = o("fmin", o("fmax", x, self.f(-160.0)), self.f(160.0))
        n = o("f2i", x, sub="rn")
        p = self.poly(self.add(x, self.neg(o("i2f", n))),
                      [1.0, 0.693147207, 0.240226509, 0.0555032723, 0.00961805668, 0.00134004282, 0.000154614447])
        return self.scale(p, n)

    def scale(self, x, n):
        """x * 2^n in two steps, because 2^n alone may be too large or small."""
        o = self.op
        half = o("asr", n, 1)
        for k in (half, o("isub", n, half)):
            x = o("fmul", x, o("shl", o("iadd", k, 127), 23), exact=True)
        return x

    def log2(self, x):
        o = self.op
        tiny = o("fset", x, self.f(2.0**-126), sub="lt")
        y = o("sel", tiny, self.mul(x, self.f(8388608.0)), x)
        e = o("asr", o("iadd", y, -0x3F3504F3 & M32), 23)
        f = self.add(o("isub", y, o("shl", e, 23)), self.f(-1.0))
        p = self.poly(f, [1.44269504, -0.721347354, 0.48089852, -0.360696545, 0.288552569, -0.239608043, 0.204857424, -0.19138884,
                          0.18476215, -0.107499072])
        r = self.add(self.mul(f, p), o("i2f", o("iadd", e, o("sel", tiny, -23 & M32, 0))))
        r = o("sel", o("iset", x, 0x7F800000, sub="eq"), x, r)
        r = o("sel", o("fset", x, 0, sub="gt"), r, 0x7FC00000)
        return o("sel", o("fset", x, 0, sub="eq"), 0xFF800000, r)

    def sincos(self, x):
        o = self.op
        k = o("f2i", self.mul(x, self.f(0.636619772)), sub="rn")
        n = self.neg(o("i2f", k))
        r = x
        for c in (0x3FC90FDA, 0x33A22168, 0x27C234C4):  # pi / 2 in three parts
            r = self.add(self.mul(n, c), r)
        z = self.mul(r, r)
        s = self.mul(r, self.poly(z, [0.999999997, -0.166666507, 0.00833203558, -0.000195038773]))
        c = self.poly(z, [1.0, -0.499999996, 0.0416666167, -0.00138866176, 2.43797975e-05])
        odd = o("iset", o("and", k, 1), 0, sub="ne")

        def signed(v, q):
            return o("xor", v, o("shl", o("and", q, 2), 30))
        return signed(o("sel", odd, c, s), k), signed(o("sel", odd, s, c), o("iadd", k, 1))

    def atan2(self, y, x):
        o = self.op
        ax, ay = o("fabs", x), o("fabs", y)
        swap = o("fset", ay, ax, sub="gt")
        hi, lo = o("fmax", ax, ay), o("fmin", ax, ay)
        q = o("fdiv", lo, hi)
        q = o("sel", o("fset", hi, 0, sub="eq"), 0, q)
        z = self.mul(q, q)
        r = self.mul(q, self.poly(z, [0.999999982, -0.333330367, 0.19991872, -0.141977978, 0.106183706, -0.0745685483, 0.0421376236,
                                      -0.0157312491, 0.0027662835]))
        r = o("sel", swap, self.add(self.f(1.57079637), self.neg(r)), r)
        r = o("sel", o("iset", x, 0, sub="lt"), self.add(self.f(3.14159274), self.neg(r)), r)
        return o("xor", o("fabs", r), o("and", y, 0x80000000))

    def acos_part(self, x):
        """asin(|x|) for |x| up to 1/2, else acos(|x|), and which one it is"""
        o = self.op
        a = o("fabs", x)
        big = o("fset", a, self.f(0.5), sub="gt")
        z = o("sel", big, self.mul(self.f(0.5), self.add(self.f(1.0), self.neg(a))), self.mul(a, a))
        s = o("sel", big, o("fsqrt", z), a)
        p = self.mul(s, self.poly(z, [0.999999996, 0.16666782, 0.0749469669, 0.0455206356, 0.0239939997, 0.0424173738]))
        return o("sel", big, self.add(p, p), p), big

    def asin(self, x):
        o = self.op
        r, big = self.acos_part(x)
        r = o("sel", big, self.add(self.f(1.57079637), self.neg(r)), r)
        return o("or", r, o("and", x, 0x80000000))

    def acos(self, x):
        o = self.op
        r, big = self.acos_part(x)
        negative = o("iset", x, 0, sub="lt")
        near = self.add(self.f(1.57079637), self.neg(o("xor", r, o("and", x, 0x80000000))))
        far = o("sel", negative, self.add(self.f(3.14159274), self.neg(r)), r)
        return o("sel", big, far, near)

    def sqrt_sum(self, v):
        return self.op("fsqrt", self.dot(v, v))

    def unary(self, n, x):
        o, f = self.op, self.f
        if n in (1, 2):
            return self.whole(x, "rn")
        if n == 3:
            return self.whole(x, "rz")
        if n == 4:
            return o("fabs", x)
        if n == 5:
            return o("imax", x, o("isub", 0, x))
        if n == 6:
            return o("sel", o("fset", x, 0, sub="eq"), 0, o("or", o("and", x, 0x80000000), f(1.0)))
        if n == 7:
            return o("imax", o("imin", x, 1), M32)
        if n == 8:
            return self.whole(x, "rd")
        if n == 9:
            return self.whole(x, "ru")
        if n == 10:
            return self.add(x, self.neg(self.whole(x, "rd")))
        if n == 11:
            return self.mul(x, f(0.0174532925))
        if n == 12:
            return self.mul(x, f(57.2957795))
        if n in (13, 14):
            return self.sincos(x)[n - 13]
        if n == 15:
            return o("fdiv", *self.sincos(x))
        if n == 16:
            return self.asin(x)
        if n == 17:
            return self.acos(x)
        if n == 18:
            return self.atan2(x, f(1.0))
        if n in (19, 20, 21):
            p, q = self.exp2(self.mul(x, f(1.44269504))), self.exp2(self.mul(x, f(-1.44269504)))
            s, c = self.mul(f(0.5), self.add(p, self.neg(q))), self.mul(f(0.5), self.add(p, q))
            if n == 21:  # 1 for large x, where both are infinite
                return o("fmin", o("fmax", o("sel", o("fset", o("fabs", x), f(20.0), sub="gt"), x, o("fdiv", s, c)), f(-1.0)), f(1.0))
            return s if n == 19 else c
        if n in (22, 23):
            t = o("fsqrt", self.add(self.mul(x, x), f(1.0 if n == 22 else -1.0)))
            a = o("fabs", x)
            r = self.mul(self.log2(self.add(a, t)), f(0.693147181))
            return o("or", r, o("and", x, 0x80000000)) if n == 22 else r
        if n == 24:
            q = o("fdiv", self.add(f(1.0), x), self.add(f(1.0), self.neg(x)))
            return self.mul(self.log2(q), f(0.34657359))
        if n == 27:
            return self.exp2(self.mul(x, f(1.44269504)))
        if n == 28:
            return self.mul(self.log2(x), f(0.693147181))
        if n == 29:
            return self.exp2(x)
        if n == 30:
            return self.log2(x)
        if n == 31:
            return o("fsqrt", x)
        if n == 32:
            return o("fdiv", f(1.0), o("fsqrt", x))
        if n == 73:
            low = o("and", x, o("isub", 0, x))
            return o("sel", o("iset", x, 0, sub="eq"), M32, o("iadd", o("shr", o("u2f", low), 23), -127 & M32))
        if n in (74, 75):
            if n == 74:
                x = o("xor", x, o("asr", x, 31))
            top = o("and", x, o("xor", o("shr", x, 1), M32))  # so that u2f does not round up
            return o("sel", o("iset", x, 0, sub="eq"), M32, o("iadd", o("shr", o("u2f", top), 23), -127 & M32))
        raise Unsupported(f"GLSL.std.450 function {n}")

    BINARY = {37: "fmin", 38: "umin", 39: "imin", 40: "fmax", 41: "umax", 42: "imax", 79: "fmin", 80: "fmax"}
    CLAMP = {43: ("fmax", "fmin"), 44: ("umax", "umin"), 45: ("imax", "imin"), 81: ("fmax", "fmin")}

    def ext(self, n, a, tid, exact):
        o, f, add, mul, neg = self.op, self.f, self.add, self.mul, self.neg
        if n in self.BINARY:
            return [o(self.BINARY[n], p, q) for p, q in zip(*a)]
        if n in self.CLAMP:
            lo, hi = self.CLAMP[n]
            return [o(hi, o(lo, x, p), q) for x, p, q in zip(*a)]
        if n == 25:
            return [self.atan2(y, x) for y, x in zip(*a)]
        if n == 26:
            return [self.exp2(mul(y, self.log2(x))) for x, y in zip(*a)]
        if n == 46:
            return [add(mul(y, t), mul(x, add(f(1.0), neg(t)))) for x, y, t in zip(*a)]
        if n == 48:
            return [o("sel", o("fset", x, e, sub="lt"), 0, f(1.0)) for e, x in zip(*a)]
        if n == 49:
            r = []
            for p, q, x in zip(*a):
                t = o("fmin", o("fmax", o("fdiv", add(x, neg(p)), add(q, neg(p))), 0), f(1.0))
                r.append(mul(mul(t, t), add(f(3.0), neg(add(t, t)))))
            return r
        if n == 50:
            return [o("fma", *v) for v in zip(*a)]
        if n in (35, 36, 51, 52):
            if n in (35, 36):
                w = [self.whole(x, "rz") for x in a[0]]
                r = [add(x, neg(y)) for x, y in zip(a[0], w)]
            else:
                r, w = [], []
                for x in a[0]:
                    tiny = o("uset", o("and", x, 0x7FFFFFFF), 0x00800000, sub="lt")
                    y = o("sel", tiny, mul(x, f(8388608.0)), x)
                    zero = o("fset", x, 0, sub="eq")
                    e = o("iadd", o("iadd", o("and", o("shr", y, 23), 255), -126 & M32), o("sel", tiny, -23 & M32, 0))
                    w.append(o("sel", zero, 0, e))
                    r.append(o("sel", zero, x, o("or", o("and", y, 0x807FFFFF), 0x3F000000)))
            if n in (35, 51):
                self.store(a[1], w)
                return r
            return r + w
        if n == 53:
            return [self.scale(x, o("imin", o("imax", e, -300 & M32), 300)) for x, e in zip(*a)]
        if n in (54, 55, 56, 57):
            bits, lo = (8, 16)[n > 55], f(-1.0) if n in (54, 56) else 0
            top = f(float((1 << bits - (n in (54, 56))) - 1))
            r = 0
            for k, x in enumerate(a[0]):
                v = o("f2i", mul(o("fmin", o("fmax", x, lo), f(1.0)), top), sub="rn")
                r = o("or", r, o("shl", o("and", v, (1 << bits) - 1), bits * k))
            return [r]
        if n in (60, 61, 63, 64):
            bits, sign = 16 if n < 62 else 8, n in (60, 63)
            r = []
            for k in range(32 // bits):
                up = o("shl", a[0][0], 32 - bits - bits * k)
                v = o("i2f", o("asr" if sign else "shr", up, 32 - bits))
                v = o("fdiv", v, f(float((1 << bits - sign) - 1)))
                r.append(o("fmax", v, f(-1.0)) if sign else v)
            return r
        if n == 66:
            return [o("fabs", a[0][0]) if len(a[0]) == 1 else self.sqrt_sum(a[0])]
        if n == 67:
            d = [add(x, neg(y)) for x, y in zip(*a)]
            return [o("fabs", d[0]) if len(d) == 1 else self.sqrt_sum(d)]
        if n == 68:
            x, y = a
            return [add(mul(x[i], y[j]), neg(mul(x[j], y[i]))) for i, j in ((1, 2), (2, 0), (0, 1))]
        if n == 69:
            k = o("fdiv", f(1.0), self.sqrt_sum(a[0]))
            return [mul(x, k) for x in a[0]]
        if n == 70:
            c = o("fset", self.dot(a[2], a[1]), 0, sub="lt")
            return [o("sel", c, x, neg(x)) for x in a[0]]
        if n == 71:
            d = self.dot(a[1], a[0])
            return [add(i, neg(mul(add(d, d), k))) for i, k in zip(*a)]
        if n == 72:
            i, k, eta = a[0], a[1], a[2][0]
            d = self.dot(k, i)
            s = add(f(1.0), neg(mul(mul(eta, eta), add(f(1.0), neg(mul(d, d))))))
            t = add(mul(eta, d), o("fsqrt", s))
            return [o("sel", o("fset", s, 0, sub="lt"), 0, add(mul(eta, x), neg(mul(t, y)))) for x, y in zip(i, k)]
        if n == 33:
            return [self.determinant(a[0])]
        if n == 34:
            return self.inverse(a[0])
        if len(a) == 1:
            return [self.unary(n, x) for x in a[0]]
        raise Unsupported(f"GLSL.std.450 function {n}")

    def minor(self, m, n, row, col):
        return [m[c * n + r] for c in range(n) if c != col for r in range(n) if r != row]

    def determinant(self, m):
        n = {1: 1, 4: 2, 9: 3, 16: 4}[len(m)]
        if n == 1:
            return m[0]
        r = None
        for c in range(n):
            v = self.mul(m[c * n], self.determinant(self.minor(m, n, 0, c)))
            r = v if r is None else self.add(r, self.neg(v) if c & 1 else v)
        return r

    def inverse(self, m):
        n = {4: 2, 9: 3, 16: 4}[len(m)]
        k = self.op("fdiv", self.f(1.0), self.determinant(m))
        r = []
        for c in range(n):
            for w in range(n):
                v = self.mul(self.determinant(self.minor(m, n, c, w)), k)
                r.append(self.neg(v) if (c + w) & 1 else v)
        return r
