"""From ir.py to assembly: chooses instructions, gives values registers, and orders blocks.

Threads of a warp that took different ways meet again, because the lowest PC runs
first and `Lower.graph` puts the merge blocks behind everything that leads to them."""
from ir import EFFECT, FLOAT, TEST, V, signed

REGS = 64
ONE = {"f2i", "f2u", "i2f", "u2f", "fsqrt", "mov"}          # one operand
NO_IMM = {"f2i", "f2u", "i2f", "u2f", "fsqrt"}
SETS = {"iset": "icmp", "uset": "ucmp", "fset": "fcmp"}
SIGNS = FLOAT | {"mov"}


class I:
    """A machine instruction. Registers are numbers of values until `color`."""
    __slots__ = ("op", "sub", "dst", "src", "imm", "neg", "abs", "guard", "target")

    def __init__(self, op, sub="", dst=None, src=(), imm=None, neg=0, abs=0, guard=None, target=None):
        self.op, self.sub, self.dst, self.src, self.imm = op, sub, dst, list(src), imm
        self.neg, self.abs, self.guard, self.target = neg, abs, guard, target

    def key(self):
        return self.op, self.sub, tuple(self.src), self.imm, self.neg, self.abs

    def text(self):
        g = "" if self.guard is None else f"({'!' if self.guard else ''}p1) "
        name = self.op + (f".{self.sub}" if self.sub and self.op != "movs" else "")
        imm = self.imm if not isinstance(self.imm, int) else self.imm if self.imm < 4096 else hex(self.imm)
        if self.op == "br":
            return f"{g}br {self.target}"
        if self.op == "exit":
            return f"{g}exit"
        if self.op in ("ld", "st"):
            r = self.dst if self.op == "ld" else self.src[1]
            off = signed(self.imm) if isinstance(self.imm, int) else self.imm
            return f"{g}{name} r{r}, [r{self.src[0]}{'' if off == 0 else f'{off:+d}' if isinstance(off, int) else '+' + off}]"
        if self.op == "movs":
            return f"{g}movs r{self.dst}, {self.sub}"
        ops = []
        for k, r in enumerate(self.src):
            r = f"r{r}"
            if self.abs >> k & 1:
                r = f"|{r}|"
            ops.append("-" + r if self.neg >> k & 1 else r)
        if self.imm is not None:
            ops.insert(0 if self.op == "mov" else 1, f"#{imm}")
        dst = "p1" if self.dst is None else f"r{self.dst}"
        return f"{g}{name} {dst}, {', '.join(ops)}"


def fresh():
    V.count += 1
    return V.count


class Backend:
    def __init__(self, low):
        self.low = low
        self.live_values()
        self.lists = {}
        self.needed = {a.id for b in low.blocks for p in b.phis if p in self.alive for a in p.args if isinstance(a, V)}
        self.base = None          # register with the scratch memory of spilled values
        for b in low.blocks[::-1]:
            self.select_block(b)
        self.phis()
        self.linear()
        self.allocate()
        self.finish()

    # ------------------------------------------------------- instruction selection
    def live_values(self):
        """What has an effect in the end, and how often each value is used."""
        self.alive, todo = set(), []
        for b in self.low.blocks:
            todo += [v for v in b.code if v.op in EFFECT]
            if isinstance(b.cond, V):
                todo.append(b.cond)
        while todo:
            v = todo.pop()
            if v not in self.alive:
                self.alive.add(v)
                todo += [a for a in v.args if isinstance(a, V)]
        self.uses = {}
        for b in self.low.blocks:
            for v in b.code + b.phis:
                if v in self.alive:
                    for a in v.args:
                        self.uses[a] = self.uses.get(a, 0) + 1
            if isinstance(b.cond, V):
                self.uses[b.cond] = self.uses.get(b.cond, 0) + 1

    def reg(self, x):
        """The register of a value; constants are put into one at the start of their use."""
        if isinstance(x, V):
            if x.op == "size":
                return self.constant(x.sub.upper())
            self.needed.add(x.id)
            return x.id
        return self.constant(x)

    def constant(self, c):
        if c not in self.consts:
            self.consts[c] = fresh()
        return self.consts[c]

    def peel(self, x):
        neg = absolute = 0
        if isinstance(x, V) and x.op == "fneg":
            neg, x = 1, x.args[0]
        if isinstance(x, V) and x.op == "fabs":
            absolute, x = 1, x.args[0]
        return x, neg, absolute

    def is_imm(self, x):
        return isinstance(x, int) or x.op == "size"

    def imm(self, x):
        return x if isinstance(x, int) else x.sub.upper()

    def make(self, op, sub, dst, args, guard=None):
        """An instruction with these operands, with an immediate one if possible."""
        src, neg, absolute, imm = [], 0, 0, None
        args = [self.peel(a) if op in SIGNS else (a, 0, 0) for a in args]
        plain = not any(n or b for _, n, b in args)
        if op == "mov" and self.is_imm(args[0][0]):
            return I(op, sub, dst, [], self.imm(args[0][0]), guard=guard)
        if op == "fma" and isinstance(args[0][0], int) and not isinstance(args[1][0], int):
            args[0], args[1] = args[1], args[0]
        if len(args) > 1 and self.is_imm(args[1][0]) and op not in NO_IMM:
            if not plain and op in ("fmul", "fma") and not args[0][2] and not (len(args) > 2 and args[2][1]):
                args = [(args[0][0], 0, 0), (args[1][0] ^ args[0][1] << 31, 0, 0)] + args[2:]  # the sign moves to the constant
                plain = True
            if plain and not (op == "fma" and args[2][2]):
                imm = self.imm(args[1][0])
                args = args[:1] + args[2:]
        for k, (x, n, b) in enumerate(args):
            if k == 2 and b:  # no |x| for the third operand
                v = fresh()
                self.out.append(I("mov", "", v, [self.reg(x)], abs=1))
                src.append(v)
                neg |= n << k
                continue
            src.append(self.reg(x))
            neg |= n << k
            absolute |= b << k
        return I(op, sub, dst, src, imm, neg, absolute, guard)

    def compare(self, v, guard=None):
        op, sub, (a, b) = v.op, v.sub, v.args
        self.out.append(self.make(SETS[op], sub, None, [a, b], guard))

    def test(self, c):
        """Puts a condition into p1. Returns True if p1 is its opposite."""
        if c.op in SETS:
            self.compare(c)
            return False
        if c.op == "xor" and c.args[1] == 1 and isinstance(c.args[0], V) and self.boolean(c.args[0]):
            return not self.test(c.args[0])
        if c.op in ("and", "or") and self.uses.get(c, 0) == 1:
            for x, y in (c.args, c.args[::-1]):
                if isinstance(x, V) and isinstance(y, V) and y.op in SETS and x.op in SETS:
                    self.compare(x)
                    self.compare(y, c.op == "or")
                    return False
        self.out.append(I("icmp", "ne", None, [self.reg(c)], 0))
        return False

    def boolean(self, v):
        return v.op in SETS or v.op == "phi" and v.sub == "bool" or v.op in ("and", "or", "xor") and all(a in (0, 1) if isinstance(a, int) else self.boolean(a) for a in v.args)

    def single(self, x, op):
        return isinstance(x, V) and x.op == op and self.uses.get(x, 0) == 1

    def select(self, v):
        op, sub, args = v.op, v.sub, v.args
        out = self.out
        if op in ("ld", "ldp", "st"):
            base, off = args[0], 0
            if isinstance(base, V) and base.op == "iadd" and isinstance(base.args[1], int):
                base, off = base.args
            if isinstance(base, V) and base.op == "iadd":
                for x, y in (base.args, base.args[::-1]):
                    if isinstance(y, V) and y.op == "symbol":
                        base, off = x, y.sub + (f"{signed(off):+d}" if off else "")
                        break
            if isinstance(base, V) and base.op == "symbol" and not isinstance(off, str):
                base, off = 0, base.sub + (f"{signed(off):+d}" if off else "")
            if op == "st":
                out.append(I("st", sub, None, [self.reg(base), self.reg(args[1])], off))
            else:
                out.append(I("ld", sub, v.id, [self.reg(base)], off))
        elif op == "symbol":
            out.append(I("mov", "", v.id, [], sub))
        elif op == "movs":
            out.append(I("movs", sub, v.id))
        elif op == "sel":
            c, a, b = args
            inv = self.test(c)
            if self.is_imm(a) and not self.is_imm(b):
                a, b, inv = b, a, not inv
            out.append(self.make("sel", "!p1" if inv else "p1", v.id, [a, b]))
        elif op in ("fneg", "fabs"):
            out.append(self.make("mov", "", v.id, [v]))
        elif op == "fadd" and not v.exact and self.fma(v):
            pass
        elif op == "iadd" and self.imad(v):
            pass
        else:
            out.append(self.make(op, sub, v.id, args))

    def fma(self, v):
        for x, y in (v.args, v.args[::-1]):
            n = 0
            if self.single(x, "fneg"):
                n, x = 1, x.args[0]
            if self.single(x, "fmul") and not x.exact:
                a, b = x.args
                if n:
                    a = a.args[0] if isinstance(a, V) and a.op == "fneg" else V("fneg", "", [a], None) if isinstance(a, V) else a ^ 0x80000000
                self.out.append(self.make("fma", "", v.id, [a, b, y]))
                return True
        return False

    def imad(self, v):
        for x, y in (v.args, v.args[::-1]):
            if isinstance(y, int):
                continue
            if self.single(x, "imul"):
                self.out.append(self.make("imad", "", v.id, [*x.args, y]))
                return True
            if self.single(x, "shl") and isinstance(x.args[1], int):
                self.out.append(self.make("imad", "", v.id, [x.args[0], 1 << (x.args[1] & 31), y]))
                return True
        return False

    def select_block(self, b):
        parts, self.consts = [], {}
        self.out = []
        b.inv = False
        if isinstance(b.cond, V):
            b.inv = self.test(b.cond)
        parts.append(self.out)
        for v in b.code[::-1]:
            if v.op in EFFECT or v.id in self.needed:
                self.out = []
                self.select(v)
                parts.append(self.out)
        code = [i for p in parts[::-1] for i in p]
        self.lists[b] = self.place(code, self.consts)

    def place(self, code, consts):
        """Constants go right in front of their first use."""
        left, out = {r: c for c, r in consts.items()}, []
        for i in code:
            for r in i.src:
                if r in left:
                    out.append(I("mov", "", r, [], left.pop(r)))
            out.append(i)
        return out

    # ---------------------------------------------------------------- phis
    def phis(self):
        """A phi becomes copies: at the end of each block before it into a value of its
        own, and from there to the phi. If the block goes another way, nobody reads it."""
        self.heads = {}
        for b in self.low.blocks:
            phis = [p for p in b.phis if p in self.alive]
            temps = [fresh() for _ in phis]
            self.heads[b] = [I("mov", "", p.id, [t]) for p, t in zip(phis, temps)]
            for k, p in enumerate(b.preds):
                for v, t in zip(phis, temps):
                    a = v.args[k]
                    self.lists[p].append(I("mov", "", t, [], self.imm(a)) if self.is_imm(a) else I("mov", "", t, [a.id]))
        for b in self.low.blocks:
            self.lists[b] = self.heads[b] + self.lists[b]

    def linear(self):
        """All blocks in order, with their branches."""
        self.order, self.next = self.low.blocks, {}
        for b, after in zip(self.order, self.order[1:] + [None]):
            c = self.lists[b]
            if not b.succs:
                c.append(I("exit"))
            elif len(b.succs) == 1 or isinstance(b.cond, int):
                t = b.succs[0 if len(b.succs) == 1 or b.cond else 1]
                if t is not after:
                    c.append(I("br", target=t))
            else:
                yes, no = b.succs
                if yes is after:
                    c.append(I("br", target=no, guard=not b.inv))
                else:
                    c.append(I("br", target=yes, guard=b.inv))
                    if no is not after:
                        c.append(I("br", target=no))
        # A comparison that p1 already has is not made again.
        for b in self.order:
            have, out = None, []
            for i in self.lists[b]:
                if i.op in SETS.values():
                    if i.guard is None and i.key() == have:
                        continue
                    have = i.key() if i.guard is None else None
                out.append(i)
            self.lists[b] = out

    # ------------------------------------------------------- register allocation
    def liveness(self):
        gen, kill = {}, {}
        for b in self.order:
            g = k = 0
            for i in self.lists[b]:
                for r in i.src:
                    if not k >> r & 1:
                        g |= 1 << r
                if i.dst is not None:
                    k |= 1 << i.dst
            gen[b], kill[b] = g, k
        self.live_in = {b: 0 for b in self.order}
        changed = True
        while changed:
            changed = False
            for b in self.order[::-1]:
                out = 0
                for s in b.succs:
                    out |= self.live_in[s]
                new = gen[b] | out & ~kill[b]
                if new != self.live_in[b]:
                    self.live_in[b], changed = new, True

    def interference(self):
        self.liveness()
        adj, self.pressure, cost = {}, 0, {}
        for n, b in enumerate(self.order):
            live = 0
            for s in b.succs:
                live |= self.live_in[s]
            depth = 10 ** min(self.depth[b], 6)
            for i in self.lists[b][::-1]:
                d = i.dst
                if d is not None:
                    others = live & ~(1 << d)
                    if i.op == "mov" and i.imm is None and not i.neg and not i.abs:
                        others &= ~(1 << i.src[0])
                    adj[d] = adj.get(d, 0) | others
                    live &= ~(1 << d)
                    cost[d] = cost.get(d, 0) + depth
                for r in i.src:
                    live |= 1 << r
                    adj.setdefault(r, 0)
                    cost[r] = cost.get(r, 0) + depth
                self.pressure = max(self.pressure, live.bit_count())
        for d in list(adj):
            x = adj[d]
            while x:
                low = x & -x
                r = low.bit_length() - 1
                adj[r] = adj.get(r, 0) | 1 << d
                x ^= low
        return adj, cost

    def loops(self):
        """How many loops a block is in, from the edges that go back."""
        num = {b: i for i, b in enumerate(self.order)}
        self.depth = dict.fromkeys(self.order, 0)
        ends = {}
        for b in self.order:
            for s in b.succs:
                if num[s] <= num[b]:
                    ends[s] = max(ends.get(s, 0), num[b])
        for h, e in ends.items():
            for b in self.order[num[h]:e + 1]:
                self.depth[b] += 1

    def allocate(self):
        self.loops()
        self.spilled = 0
        keep = set()
        for _ in range(40):
            adj, cost = self.interference()
            name = {r: r for r in adj}
            members = {r: 1 << r for r in adj}

            def find(r):
                while name[r] != r:
                    name[r] = name[name[r]]
                    r = name[r]
                return r
            for b in sorted(self.order, key=lambda b: -self.depth[b]):
                for i in self.lists[b]:
                    if i.op == "mov" and i.imm is None and not i.neg and not i.abs:
                        x, y = find(i.dst), find(i.src[0])
                        if x != y and not adj[x] & members[y] and not adj[y] & members[x]:
                            name[y] = x
                            adj[x] |= adj.pop(y)
                            members[x] |= members.pop(y)
                            cost[x] += cost.pop(y)
                            if y in keep:
                                keep.add(x)
            # The neighbours by their new names
            near = {}
            for r, x in adj.items():
                s = set()
                while x:
                    low = x & -x
                    s.add(find(low.bit_length() - 1))
                    x ^= low
                near[r] = s - {r}
            degree = {r: len(s) for r, s in near.items()}
            stack, left = [], set(near)
            easy = [r for r in left if degree[r] < REGS]
            while left:
                while easy:
                    r = easy.pop()
                    if r not in left:
                        continue
                    left.remove(r)
                    stack.append(r)
                    for n in near[r]:
                        if n in left:
                            degree[n] -= 1
                            if degree[n] == REGS - 1:
                                easy.append(n)
                if left:  # perhaps there will be a register anyway
                    easy.append(min(left, key=lambda r: (r in keep, cost[r] / (degree[r] + 1))))
            color, failed = {}, []
            for r in stack[::-1]:
                used = {color[n] for n in near[r] if n in color}
                c = next((c for c in range(REGS) if c not in used), None)
                if c is None:
                    failed.append(r)
                else:
                    color[r] = c
            if not failed:
                break
            groups = {f: {r for r in name if find(r) == f} for f in failed}
            for f in failed:
                if groups[f] & keep:
                    raise RuntimeError("cannot spill")
                keep |= self.spill(groups[f])
        else:
            raise RuntimeError("no registers")
        for b in self.order:
            for i in self.lists[b]:
                i.src = [color[find(r)] for r in i.src]
                if i.dst is not None:
                    i.dst = color[find(i.dst)]
        self.registers = 1 + max(color.values(), default=0)

    def spill(self, group):
        """These values live in memory. Returns the new, short-lived registers."""
        new = set()
        if self.base is None:
            self.base, hart, a, size, block = (fresh() for _ in range(5))
            self.lists[self.order[0]][:0] = [
                I("movs", "arg", a), I("ld", "w", block, [a], 0), I("movs", "hart", hart), I("mov", "", size, [], "FRAME"),
                I("imad", "", self.base, [hart, size, block])]
            new |= {self.base, hart, a, size, block}
        at = self.low.frame
        self.low.frame += 4
        self.spilled += 1
        for b in self.order:
            out = []
            for i in self.lists[b]:
                if any(r in group for r in i.src):
                    t = fresh()
                    new.add(t)
                    out.append(I("ld", "w", t, [self.base], at, guard=i.guard if i.op not in SETS.values() else None))
                    i.src = [t if r in group else r for r in i.src]
                out.append(i)
                if i.dst in group:
                    t = i.dst = fresh()
                    new.add(t)
                    out.append(I("st", "w", None, [self.base, t], at, guard=i.guard))
            self.lists[b] = out
        return new

    # ------------------------------------------------------------------ the end
    def finish(self):
        name, low = self.low.name, self.low
        for b in self.order:
            self.lists[b] = [i for i in self.lists[b] if not (i.op == "mov" and i.imm is None and i.src == [i.dst] and not i.neg and not i.abs)]
        frame = low.frame
        sizes = {"FRAME": frame, "IN": 16 * low.in_slots, "OUT": 16 * low.out_slots}
        lines = [f"{name}:"]
        self.count = 0
        for i in self.tidy():
            if isinstance(i, I):
                if isinstance(i.imm, str) and i.imm in sizes:
                    i.imm = sizes[i.imm]
                if i.op == "br":
                    i.target = f"{name}_{i.target.name}"
                lines.append("  " + i.text())
                self.count += 1
            else:
                lines.append(f"{name}_{i.name}:")
        if low.data:
            lines.append(".align 64")
            for label, words in low.data:
                lines.append(f"{label}:")
                for k in range(0, len(words), 8):
                    lines.append("  .word " + ", ".join(str(w) for w in words[k:k + 8]))
            lines.append(".align 8")
        self.text = "\n".join(lines) + "\n"

    def tidy(self):
        """Fewer branches. Works on one list with instructions and, as labels, blocks."""
        code = [x for b in self.order for x in [b, *self.lists[b]]]
        # A loop that starts with a short test tests again at its end instead of
        # going back to the start.
        for h in self.order:
            head = self.lists[h]
            n = next((k for k, i in enumerate(head) if i.op == "br"), None)
            if n is None or n > 4 or head[n].guard is None or n + 1 != len(head):
                continue
            k = self.order.index(h) + 1
            for at in range(len(code) - 1, code.index(h), -1):
                i = code[at]
                if isinstance(i, I) and i.op == "br" and i.target is h and i.guard is None:
                    copy = [I(x.op, x.sub, x.dst, x.src, x.imm, x.neg, x.abs, x.guard) for x in head[:n]]
                    code[at:at + 1] = copy + [I("br", target=self.order[k], guard=not head[n].guard), I("br", target=head[n].target)]
        changed = True
        while changed:
            changed = False
            where = {x: k for k, x in enumerate(code) if not isinstance(x, I)}

            def after(k):
                while k < len(code) and not isinstance(code[k], I):
                    k += 1
                return k
            for i in code:  # a branch to a branch
                if isinstance(i, I) and i.op == "br":
                    k = after(where[i.target])
                    if k < len(code) and code[k].op == "br" and code[k].guard is None and code[k].target is not i.target and code[k] is not i:
                        i.target, changed = code[k].target, True
            used = {i.target for i in code if isinstance(i, I) and i.op == "br"}
            out, dead = [], False
            for k, i in enumerate(code):
                if not isinstance(i, I):
                    if i not in used:
                        changed = True
                        continue
                    dead = False
                elif dead or i.op == "br" and after(k + 1) == after(where[i.target]):
                    changed = True
                    continue
                elif i.op in ("br", "exit") and i.guard is None:
                    dead = True
                out.append(i)
            code = out
            changed |= self.known_tests(code)
            where = {x: k for k, x in enumerate(code) if not isinstance(x, I)}
            for k, i in enumerate(code):
                if not (isinstance(i, I) and i.op == "br" and i.guard is not None):
                    continue
                end = where[i.target]
                body = code[k + 1:end]
                if end < k or not all(isinstance(x, I) for x in body):
                    continue
                if len(body) == 1 and body[0].op in ("br", "exit") and body[0].guard is None:  # turn it around
                    body[0].guard = not i.guard
                elif len(body) <= 6 and all(x.guard is None and x.op not in ("br", "exit", *SETS.values()) for x in body):
                    for x in body:  # short: guards instead of a branch
                        x.guard = not i.guard
                else:
                    continue
                del code[k]
                changed = True
                break
        return code

    def known_tests(self, code):
        """Removes the first test of a loop if it is always true, as in most `for` loops."""
        known, k = {}, 0
        while k < len(code):
            i = code[k]
            if not isinstance(i, I):
                known = {}
            elif i.op in ("icmp", "ucmp") and i.guard is None and i.imm is not None and known.get(i.src[0]) is not None:
                # p1 is not used after the branch: every block sets it itself.
                end = k + 1
                while end < len(code) and isinstance(code[end], I) and code[end].guard is None and code[end].op not in ("sel", "br", "exit", *SETS.values()):
                    end += 1
                if end < len(code) and isinstance(code[end], I) and code[end].op == "br" and code[end].guard is not None and isinstance(i.imm, int):
                    f = signed if i.op == "icmp" else lambda x: x
                    go = TEST[i.sub](f(known[i.src[0]]), f(i.imm)) != code[end].guard
                    code[end:end + 1] = [I("br", target=code[end].target)] if go else []
                    del code[k]
                    return True
            elif i.dst is not None and i.op not in SETS.values():
                x = known.get(i.src[0]) if i.src else None
                value = None
                if i.guard is None and i.op == "mov" and not i.neg and not i.abs:
                    value = i.imm if i.imm is not None else x
                known[i.dst] = value if isinstance(value, int) else None
            k += 1
        return False
