#!/usr/bin/env python3
"""Random programs for several harts that use the same few words of memory.

Every hart runs its own straight piece of code some times over: loads, stores,
atomics, LR/SC pairs and fences, with slow addresses and branches that are hard to
predict in between. Every value that is stored is new, so check.py can tell from
the value of a load which store it saw.

usage: rand_gen.py SEED HARTS > program.S
"""
import random
import sys

FENCES = ["rw,rw", "rw,rw", "w,w", "r,r", "w,r", "r,rw", "rw,w", "tso"]
# s0: shared words, s1: private lines, s2: barrier, s3: the last new value, s7: the step
# to the next one, s4: rounds, s5: number of the hart, s6: zero, but the core does
# not know
LOADED = ["a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7", "t3", "t4", "t5", "t6"]


class Hart:
    def __init__(self, rnd, words, mix):
        self.rnd, self.words, self.mix = rnd, words, mix
        self.out = []
        self.labels = 0
        self.last = "s6"  # result of the last load

    def emit(self, *lines):
        self.out += ["  " + x for x in lines]

    def address(self, size, plain=False):
        """Sets up an address; returns the operand. Sometimes it comes late."""
        r = self.rnd
        at = r.choice(self.words) + (r.choice((0, 4)) if size == 4 else 0)
        kind = r.random()
        if kind < self.mix["slow"]:
            self.emit(f"div t0, s3, {r.choice(('s4', 's5', self.last))}", "and t0, t0, s6", "add t0, t0, s0")
            base = "t0"
        elif kind < self.mix["slow"] + 0.1:  # depends on the last load
            self.emit(f"and t0, {self.last}, s6", "add t0, t0, s0")
            base = "t0"
        else:
            base = "s0"
        if plain:
            return f"{at}({base})"
        self.emit(f"addi t1, {base}, {at}")
        return "(t1)"

    def value(self):
        """A register with a new value; both halves are new, too."""
        self.emit("add s3, s3, s7")
        if self.rnd.random() < 0.15:
            self.emit(f"and t2, {self.last}, s6", "add t2, t2, s3")
            return "t2"
        return "s3"

    def load(self):
        r = self.rnd
        size = r.choice((8, 8, 4))
        reg = r.choice(LOADED)
        self.emit(f"{'ld' if size == 8 else 'lw'} {reg}, {self.address(size, True)}")
        self.last = reg

    def store(self):
        size = self.rnd.choice((8, 8, 4))
        v = self.value()
        self.emit(f"{'sd' if size == 8 else 'sw'} {v}, {self.address(size, True)}")

    def amo(self):
        r = self.rnd
        size = r.choice((8, 4))
        # Only these make new values.
        op = r.choice(("amoswap", "amoswap", "amoadd", "amoxor"))
        v = self.value()
        at = self.address(size)
        reg = r.choice(LOADED)
        self.emit(f"{op}.{'d' if size == 8 else 'w'}{r.choice(('', '.aq', '.rl', '.aqrl'))} {reg}, {v}, {at}")
        self.last = reg

    def lrsc(self):
        r = self.rnd
        size = r.choice((8, 4))
        s = "d" if size == 8 else "w"
        self.emit(f"mv t2, {self.value()}")
        at = self.address(size)
        reg = r.choice(LOADED)
        self.emit(f"lr.{s}{r.choice(('', '.aq', '.aqrl'))} {reg}, {at}")
        for _ in range(r.choice((0, 0, 1, 3))):
            r.choice((self.nops, self.nops, self.load, self.plain_store))()
            # They change neither t1, the address, nor t2.
        self.emit(f"sc.{s}{r.choice(('', '.rl', '.aqrl'))} {r.choice(LOADED)}, t2, {at}")

    def plain_store(self):
        self.emit("add s3, s3, s7", f"sd s3, {self.rnd.choice(self.words)}(s0)")

    def fence(self):
        f = self.rnd.choice(FENCES)
        self.emit("fence.tso" if f == "tso" else f"fence {f}")

    def nops(self):
        for _ in range(self.rnd.choice((1, 2, 5, 12))):
            self.emit("addi t0, t0, 1")

    def branch(self):
        """Over the next operation, or not: the loaded value decides."""
        self.labels += 1
        name = f"{self.labels}{'0' * 3}"
        self.emit(f"andi t0, {self.last}, {self.rnd.choice((64, 128, 256))}", f"{self.rnd.choice(('beqz', 'bnez'))} t0, {name}f")
        for _ in range(self.rnd.choice((1, 1, 3))):
            self.rnd.choice((self.load, self.load, self.store, self.amo))()
        self.out.append(f"{name}:")

    def private(self):
        """Pushes lines out of the caches."""
        r = self.rnd  # the same set in the L1 as a shared word
        self.emit(f"li t0, {r.randrange(4) * 4096 + (r.choice(self.words) & -64)}", "add t0, t0, s1", "ld t0, 0(t0)")

    def body(self, n):
        ops = [getattr(self, k) for k in self.mix["ops"]]
        weights = list(self.mix["ops"].values())
        for _ in range(n):
            self.rnd.choices(ops, weights)[0]()


def program(seed, harts):
    rnd = random.Random(seed)
    lines = rnd.choice((1, 2, 2, 3, 4, 6))
    # Neighbours, the same bank, or anywhere in the 2 KiB that an offset reaches
    where = rnd.choice(([64 * i for i in range(8)], [512 * i for i in range(4)], [64 * i for i in range(32)]))
    picked = rnd.sample(where, min(lines, len(where)))
    words = [line + 8 * w for line in picked for w in rnd.sample(range(8), rnd.choice((1, 1, 2, 4)))]
    rounds = rnd.choice((4, 8, 12))
    out = [f"# seed {seed}, {harts} harts, words {words}", '.option norvc', ".globl _start, tohost", ".text", "_start:",
           "  csrr s5, mhartid", f"  li t0, {harts}", "1: bgeu s5, t0, 1b", "  la s0, shared", "  la s2, barrier",
           "  la s1, private", "  slli t0, s5, 14", "  add s1, s1, t0", "  li s6, 0",
           "  la t0, tables", "  slli t1, s5, 3", "  add t0, t0, t1", "  ld t0, 0(t0)", "  jr t0"]
    for h in range(harts):
        base = {"load": 10, "store": 6, "amo": 2, "lrsc": 1, "fence": 2, "nops": 2, "branch": 2, "private": 1}
        ops = {k: v * rnd.choice((0, 1, 1, 2, 4)) if k not in ("load", "store") else v * rnd.choice((1, 1, 2)) for k, v in base.items()}
        if rnd.random() < 0.2:
            ops = {"load": 10, "store": 1, "fence": 1, "nops": 1}
        hart = Hart(rnd, words, {"ops": ops, "slow": rnd.choice((0, 0.1, 0.3))})
        hart.body(rnd.choice((20, 40, 80)))
        # Odd steps, so that no value comes twice in a hart. In two harts it is unlikely.
        step, first = (rnd.getrandbits(64) | 0x100000001 for _ in range(2))
        out += [f"hart{h}:", f"  li s7, {step:#x}", f"  li s3, {first:#x}", f"  li s4, {rounds}", "2:",
                # Every round starts when all harts are there.
                "  li t0, 1", "  amoadd.d.aqrl t1, t0, (s2)", f"  li t0, {rounds + 1}", "  sub t0, t0, s4",
                f"  li t1, {harts}", "  mul t0, t0, t1", "3: ld t1, 0(s2)", "  bltu t1, t0, 3b", "  fence rw,rw"]
        out += hart.out
        out += ["  addi s4, s4, -1", "  beqz s4, 4f", "  j 2b", "4: j end"]
    out += ["end:", "  fence rw,rw", "  li t0, 1", "  amoadd.d.aqrl t1, t0, (s2)", f"  li t0, {harts * (rounds + 1)}",
            "3: ld t1, 0(s2)", "  bltu t1, t0, 3b", "  bnez s5, 5f", "  la t0, tohost", "  li t1, 1", "  fence rw,rw",
            "  sd t1, 0(t0)", "5: j 5b",
            ".data", ".balign 64", "tohost: .dword 0", ".balign 64", "barrier: .dword 0", ".balign 64",
            "tables: " + "\n".join(f"  .dword hart{h}" for h in range(harts)), ".balign 4096", "shared:"]
    # The first values are different, too.
    for i in range(256):
        out.append(f"  .word {0x70000000 + 2 * i}, {0x70000001 + 2 * i}")
    out += [".balign 4096", "private: .space " + str((harts + 1) << 14)]
    return "\n".join(out) + "\n"


if __name__ == "__main__":
    sys.stdout.write(program(int(sys.argv[1]), int(sys.argv[2])))
