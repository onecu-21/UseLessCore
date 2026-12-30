#!/usr/bin/env python3
"""Was this execution allowed? A reference model of the memory for several harts.

Input is what the testbench of the SoC writes: the completed instructions of every
hart, and all writes in the order in which they took effect in the L2. From the
instructions this script finds all accesses with their addresses and values. The
values tell which write a load saw, and the writes have an order for every address.
The rest is the axioms of RVWMO:

  - There is one order of all accesses (the global memory order) that contains the
    preserved program order of every hart; a load returns the last write before it
    in this order, or a later one of its own hart. This holds if the graph of
    these relations has no cycle.
  - Nobody writes between the read and the write of an AMO, or, from another hart,
    between an LR and its SC.

The cores promise more than RVWMO: loads take effect in program order, and before
later stores. The graph contains that, so dependencies need no edges of their own.

usage: check.py ELF TRACES WRITES
"""
import re
import struct
import sys
from bisect import bisect_right
from collections import defaultdict
from pathlib import Path

LOAD, LOAD_FP, STORE, STORE_FP, AMO, FENCE = 0x03, 0x07, 0x23, 0x27, 0x2F, 0x0F
M64 = 2**64 - 1
RAM = 0x80000000


def signed(x, bits):
    return x - (1 << bits) if x >> (bits - 1) & 1 else x


class Op:
    """One access. `reads` and `writes`: 4-byte words with their values."""
    __slots__ = ("hart", "index", "pc", "kind", "reads", "writes", "aq", "rl", "pred", "succ", "id")

    def __init__(self, hart, index, pc, kind):
        self.hart, self.index, self.pc, self.kind = hart, index, pc, kind
        self.reads, self.writes = {}, {}
        self.aq = self.rl = False
        self.pred = self.succ = 0

    def __str__(self):
        show = lambda d: " ".join(f"{a:x}={v:08x}" for a, v in d.items())
        return (f"hart {self.hart} #{self.index} pc {self.pc:x} {self.kind}"
                + (f" reads {show(self.reads)}" if self.reads else "") + (f" writes {show(self.writes)}" if self.writes else "")
                + " aq" * self.aq + " rl" * self.rl)


def halves(addr, value, size):
    return {addr + 4 * i: value >> 32 * i & 0xFFFFFFFF for i in range(size // 4)}


def amo(funct5, size, old, src):
    bits = 8 * size
    a, b = old & (1 << bits) - 1, src & (1 << bits) - 1
    sa, sb = signed(a, bits), signed(b, bits)
    r = {0: a + b, 1: b, 4: a ^ b, 8: a | b, 12: a & b, 16: a if sa < sb else b, 20: b if sa < sb else a,
         24: min(a, b), 28: max(a, b)}[funct5]
    return r & (1 << bits) - 1


def accesses(hart, path):
    """The memory accesses and fences of a hart, in program order."""
    regs = defaultdict(int)
    for index, line in enumerate(open(path)):
        f = line.split()
        pc, text = int(f[0], 16), f[1]
        ins = int(text.lstrip("c"), 16)
        opcode, funct3 = ins & 0x7F, ins >> 12 & 7
        rs1 = regs[f"x{ins >> 15 & 31}"]
        size = 1 << (funct3 & 3)
        rd = int(f[3], 16) if len(f) == 4 else None
        op = None
        if pc < RAM:
            pass  # the boot ROM uses only itself and the serial port
        elif opcode in (LOAD, LOAD_FP) and rd is not None:
            addr = rs1 + signed(ins >> 20, 12) & M64
            if size >= 4 and addr % size == 0:
                op = Op(hart, index, pc, "load")
                op.reads = halves(addr, rd, size)
        elif opcode in (STORE, STORE_FP):
            addr = rs1 + signed(ins >> 25 << 5 | ins >> 7 & 31, 12) & M64
            if size < 4 or addr % size:
                sys.exit(f"check.py does not know small or unaligned stores: pc {pc:x}")
            op = Op(hart, index, pc, "store")
            op.writes = halves(addr, regs[f"{'x' if opcode == STORE else 'f'}{ins >> 20 & 31}"], size)
        elif opcode == AMO:
            funct5, src = ins >> 27, regs[f"x{ins >> 20 & 31}"]
            if funct5 == 2:
                op = Op(hart, index, pc, "lr")
                op.reads = halves(rs1, rd, size)
            elif funct5 == 3:
                op = Op(hart, index, pc, "failed sc" if rd else "sc")
                if rd == 0:
                    op.writes = halves(rs1, src, size)
            else:
                op = Op(hart, index, pc, "amo")
                if rd is not None:
                    op.reads = halves(rs1, rd, size)
                    op.writes = halves(rs1, amo(funct5, size, rd, src), size)
                else:
                    op.kind, op.writes = "blind", {rs1 + 4 * i: None for i in range(size // 4)}
            if op:
                op.aq, op.rl = bool(ins >> 26 & 1), bool(ins >> 25 & 1)
        elif opcode == FENCE and funct3 == 0:
            op = Op(hart, index, pc, "fence")
            op.pred, op.succ = ins >> 24 & 3, ins >> 20 & 3  # 2 reads, 1 writes
            if ins >> 28 == 8:
                op.kind = "tso"
        if op:
            yield op
        if rd is not None and f[2] != "x0":
            regs[f[2]] = rd


def elf_words(path):
    """What the memory holds at the start."""
    f = Path(path).read_bytes()
    phoff, = struct.unpack_from("<Q", f, 32)
    size, num = struct.unpack_from("<HH", f, 54)
    mem = {}
    for i in range(num):
        kind, _, off, _, pa, filesz, _, _ = struct.unpack_from("<IIQQQQQQ", f, phoff + i * size)
        if kind == 1:
            data = f[off:off + filesz] + bytes(-filesz % 4)
            for k in range(0, len(data), 4):
                mem[pa + k] = int.from_bytes(data[k:k + 4], "little")
    return mem


def symbol(path, name):
    f = Path(path).read_bytes()
    shoff, = struct.unpack_from("<Q", f, 40)
    size, num = struct.unpack_from("<HH", f, 58)
    sections = [struct.unpack_from("<IIQQQQIIQQ", f, shoff + i * size) for i in range(num)]
    for _, kind, _, _, off, length, link, _, _, entry in sections:
        if kind == 2:
            names = sections[link][4]
            for at in range(off, off + length, entry):
                n, _, _, _, value, _ = struct.unpack_from("<IBBHQQ", f, at)
                if f[names + n:].split(b"\0", 1)[0] == name.encode():
                    return value
    sys.exit(f"no symbol {name}")


class Bad(Exception):
    pass


def check(elf, traces, writes):
    start = elf_words(elf)
    tohost = symbol(elf, "tohost")
    order = defaultdict(list)  # of each word: the values that it had
    for line in open(writes):
        addr, data, strb = (int(x, 16) for x in line.split())
        for half in (0, 1):
            s = strb >> 4 * half & 15
            if s == 15:
                order[addr + 4 * half].append(data >> 32 * half & 0xFFFFFFFF)
            elif s:
                raise Bad(f"a small write at {addr:x}")

    ops = []
    harts = []
    while Path(f"{traces}.{len(harts)}").exists():
        # The write that ends the simulation does not get as far as the L2.
        harts.append([op for op in accesses(len(harts), f"{traces}.{len(harts)}") if tohost not in op.writes])
        ops += harts[-1]
    # Harts wait at the end until all is done, so no write is missing.
    writer = defaultdict(dict)  # word -> place in the order -> op
    place = {}                  # (word, value) -> place; -1 is the start
    for a, vals in order.items():
        for i, v in enumerate(vals):
            place[a, v] = i if (a, v) not in place else None
    for a in {a for op in ops for a in op.reads} | set(order):
        v = start.get(a, 0)
        place[a, v] = -1 if (a, v) not in place else None

    for i, op in enumerate(ops):
        op.id = i
        for a, v in op.writes.items():
            if v is None:
                continue
            p = place.get((a, v), -2)
            if p == -2 or p == -1:
                raise Bad(f"{op}: never took effect")
            if p is None:
                continue
            if p in writer[a]:
                raise Bad(f"{op}: the same write as {writer[a][p]}")
            writer[a][p] = op

    blind = {a for op in ops if op.kind == "blind" for a in op.writes}
    for a in set(order) - blind:
        for i, v in enumerate(order[a]):
            if place[a, v] is not None and i not in writer[a]:
                raise Bad(f"nobody wrote {v:08x} to {a:x}")

    edges = [[] for _ in ops]

    def edge(a, b):
        if a is not b:
            edges[a.id].append(b.id)

    # Order of the writes to a word
    for a, by in writer.items():
        last = None
        for p in sorted(by):
            if last:
                edge(last, by[p])
            last = by[p]

    # What loads saw
    places = {a: sorted(by) for a, by in writer.items()}
    seen = 0
    for op in ops:
        for a, v in op.reads.items():
            p = place.get((a, v), -2)
            if p == -2:
                raise Bad(f"{op}: {v:08x} was never at {a:x}")
            if p is None:
                continue
            seen += 1
            src = writer[a].get(p)
            if src and src.hart != op.hart:
                edge(src, op)
            elif src and src.index >= op.index:
                raise Bad(f"{op}: a value from the future, {src}")
            after = places.get(a, [])
            k = bisect_right(after, p)
            if k < len(after) and writer[a][after[k]] is not op:
                edge(op, writer[a][after[k]])
            if op.kind == "amo" and place.get((a, op.writes[a])) not in (None, p + 1):
                raise Bad(f"{op}: somebody wrote in between")

    fences = 0
    for hart in harts:
        last_read = lr = None
        last_at = {}            # word -> last op there
        newest = {}             # word -> last own write
        writes_open = []        # writes that no fence has ordered yet
        full = []               # fences and acquires, with what they order
        released = None
        for op in hart:
            reads, wrote = bool(op.reads), bool(op.writes)
            if op.kind in ("fence", "tso"):
                fences += 1
                # The fence is a node of its own. Reads before it are in order anyway.
                if last_read and op.pred & 2:
                    edge(last_read, op)
                if op.pred & 1:
                    if op.kind == "tso":  # its writes come only before writes
                        op.succ = 1
                    for w in writes_open:
                        edge(w, op)
                    for f, kinds in full:  # a chain of fences
                        if kinds & 1:
                            edge(f, op)
                    full = [(f, k) for f, k in full if k & ~op.succ] + [(op, op.succ)]
                    if op.succ == 3:
                        writes_open = []
                continue
            if last_read:
                edge(last_read, op)
            for f, kinds in full:
                if (reads and kinds & 2) or (wrote and kinds & 1):
                    edge(f, op)
            for a, v in op.reads.items():
                w = newest.get(a)
                if w and op.kind != "amo":
                    p, q = place.get((a, v)), place.get((a, w.writes[a]))
                    if p is not None and q is not None and p < q:
                        raise Bad(f"{op}: older than the own write {w}")
                if w and w.kind in ("amo", "sc") and w.writes[a] == v:
                    edge(w, op)
            if wrote:
                for a in op.writes:
                    if a in last_at:
                        edge(last_at[a], op)
            if op.rl:
                for w in writes_open:
                    edge(w, op)
            if op.aq and released:
                edge(released, op)
            if op.kind == "lr":
                lr = op
            if op.kind == "failed sc":
                lr = None
                continue
            if op.kind == "sc":
                if lr is None or not set(op.writes) <= set(lr.reads):
                    raise Bad(f"{op}: without an LR")
                for a in op.writes:
                    p, q = place.get((a, lr.reads[a])), place.get((a, op.writes[a]))
                    if p is not None and q is not None:
                        for k in range(p + 1, q):
                            w = writer[a].get(k)
                            if w is None or w.hart != op.hart:
                                raise Bad(f"{op}: after {lr}, but {w} came in between")
                lr = None
            for a in set(op.reads) | set(op.writes):
                last_at[a] = op
            for a in op.writes:
                newest[a] = op
            if reads:
                last_read = op
            if wrote:
                writes_open.append(op)
            if op.aq:
                full.append((op, 3))
            if op.rl:
                released = op

    # One order for all
    todo = [0] * len(ops)
    for e in edges:
        for b in e:
            todo[b] += 1
    ready = [i for i, n in enumerate(todo) if n == 0]
    done = 0
    while ready:
        i = ready.pop()
        done += 1
        for b in edges[i]:
            todo[b] -= 1
            if todo[b] == 0:
                ready.append(b)
    if done != len(ops):
        raise Bad("no order fits:\n" + "\n".join(f"  {ops[i]}" for i in cycle(edges, todo)))
    return len(ops), seen, fences


def cycle(edges, todo):
    """The shortest cycle through one of the first operations that are left."""
    left = {i for i, n in enumerate(todo) if n}
    best = None
    for start in sorted(left)[:300]:
        back, queue = {start: None}, [start]
        for i in queue:
            for b in edges[i]:
                if b == start:
                    path = [i]
                    while back[path[-1]] is not None:
                        path.append(back[path[-1]])
                    if best is None or len(path) < len(best):
                        best = path[::-1]
                    queue = []
                    break
                if b in left and b not in back and len(back) < 5000:
                    back[b] = i
                    queue.append(b)
            if not queue:
                break
    return best or []


if __name__ == "__main__":
    try:
        n, seen, fences = check(*sys.argv[1:])
    except Bad as e:
        sys.exit(f"not allowed: {e}")
    print(f"{n} operations, {seen} values, {fences} fences")
