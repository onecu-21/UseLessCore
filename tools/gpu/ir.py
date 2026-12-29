"""The compiler's own program form: 32-bit values in SSA form, grouped in blocks.

A value is an int (a constant) or a V. Booleans are 0 or 1. The operations are those
of the GPU, plus `phi`, `fneg`, `fabs` and `ldp` (a load of memory that nobody
changes while the threads run)."""
import struct

M32 = 0xFFFFFFFF
COMMUTES = set("iadd imul imulh umulh and or xor imin imax umin umax fadd fmul fmin fmax".split())
FLOAT = set("fadd fmul fma fmin fmax fdiv fsqrt fset f2i f2u".split())
SWAP = {"eq": "eq", "ne": "ne", "lt": "gt", "gt": "lt", "le": "ge", "ge": "le"}
INVERT = {"eq": "ne", "ne": "eq", "lt": "ge", "ge": "lt", "gt": "le", "le": "gt"}
EFFECT = {"st"}


def fbits(x):
    try:
        return struct.unpack("<I", struct.pack("<f", x))[0]
    except OverflowError:
        return 0x7F800000 if x > 0 else 0xFF800000


def bitsf(x):
    return struct.unpack("<f", struct.pack("<I", x & M32))[0]


def signed(x):
    x &= M32
    return x - (1 << 32) if x >> 31 else x


class V:
    __slots__ = ("op", "sub", "args", "block", "exact", "id")
    count = 0

    def __init__(self, op, sub, args, block, exact=False):
        V.count += 1
        self.op, self.sub, self.args, self.block, self.exact, self.id = op, sub, args, block, exact, V.count

    def __repr__(self):
        return f"%{self.id}={self.op}.{self.sub}({', '.join(f'%{a.id}' if isinstance(a, V) else hex(a) for a in self.args)})"


class Block:
    def __init__(self, name):
        self.name, self.code, self.preds, self.succs = name, [], [], []
        self.phis = []
        self.cond = None      # with two successors: goes to the first one if true
        self.merge = self.cont = None
        self.known, self.idom = {}, None

    def __repr__(self):
        return f"Block({self.name})"


INT2 = {
    "iadd": lambda a, b: a + b, "isub": lambda a, b: a - b, "imul": lambda a, b: a * b,
    "imulh": lambda a, b: signed(a) * signed(b) >> 32, "umulh": lambda a, b: a * b >> 32,
    "and": lambda a, b: a & b, "or": lambda a, b: a | b, "xor": lambda a, b: a ^ b,
    "shl": lambda a, b: a << (b & 31), "shr": lambda a, b: a >> (b & 31), "asr": lambda a, b: signed(a) >> (b & 31),
    "imin": lambda a, b: min(signed(a), signed(b)), "imax": lambda a, b: max(signed(a), signed(b)), "umin": min, "umax": max,
    "udiv": lambda a, b: a // b if b else M32, "urem": lambda a, b: a % b if b else a,
}
TEST = {"eq": lambda a, b: a == b, "ne": lambda a, b: a != b, "lt": lambda a, b: a < b, "le": lambda a, b: a <= b,
        "gt": lambda a, b: a > b, "ge": lambda a, b: a >= b}


class Builder:
    """Appends to `block`. Calculates what it can and does not do the same twice."""

    def __init__(self):
        self.block = None

    def op(self, op, *args, sub="", exact=False):
        r = self.simplify(op, sub, list(args), exact)
        return r if r is not None else self.emit(op, sub, list(args), exact)

    def emit(self, op, sub, args, exact=False):
        if op in COMMUTES and isinstance(args[0], int):
            args[0], args[1] = args[1], args[0]
        if op in ("iset", "uset", "fset") and isinstance(args[0], int):
            args[0], args[1], sub = args[1], args[0], SWAP[sub]
        key = (op, sub, exact, *args)
        pure = op not in ("ld", "st", "phi") and not (op == "movs" and sub == "cycle")
        if pure:
            b = self.block
            while b:
                if key in b.known:
                    return b.known[key]
                b = b.idom
        v = V(op, sub, args, self.block, exact)
        self.block.code.append(v)
        if pure:
            self.block.known[key] = v
        return v

    def simplify(self, op, sub, a, exact):
        c = [isinstance(x, int) for x in a]
        if op in INT2:
            if all(c):
                return INT2[op](a[0] & M32, a[1] & M32) & M32
            x, y = a
            if op in COMMUTES and c[0]:
                x, y = y, x
            cy = isinstance(y, int)
            if op == "isub" and cy:
                return self.op("iadd", x, -y & M32)
            if cy:
                y &= M32
                if y == 0 and op in ("iadd", "or", "xor", "shl", "shr", "asr"):
                    return x
                if y == 0 and op in ("imul", "and", "umulh", "imulh"):
                    return 0
                if y == M32 and op == "and" or y == 1 and op == "imul":
                    return x
                if op == "imul" and y & (y - 1) == 0:
                    return self.op("shl", x, y.bit_length() - 1)
                if op in ("udiv", "urem") and y:
                    q = self.udiv(x, y)
                    return q if op == "udiv" else self.op("isub", x, self.op("imul", q, y))
                if isinstance(x, V) and op == x.op and op in ("iadd", "imul", "and", "or", "xor") and isinstance(x.args[1], int):
                    return self.op(op, x.args[0], INT2[op](x.args[1], y) & M32)
                if op == "xor" and y == 1 and isinstance(x, V) and x.op in ("iset", "uset"):  # not
                    return self.op(x.op, *x.args, sub=INVERT[x.sub])
                if op == "xor" and y == 1 and isinstance(x, V) and x.op == "fset" and x.sub in ("eq", "ne"):
                    return self.op(x.op, *x.args, sub=INVERT[x.sub])
                # Constants go to the outside, where a load or store can take them.
                if op == "shl" and isinstance(x, V) and x.op == "iadd" and isinstance(x.args[1], int):
                    return self.op("iadd", self.op("shl", x.args[0], y), x.args[1] << (y & 31) & M32)
            elif op == "iadd":
                for p, q in ((x, y), (y, x)):
                    if isinstance(p, V) and p.op == "iadd" and isinstance(p.args[1], int):
                        return self.op("iadd", self.op("iadd", p.args[0], q), p.args[1])
            elif x is y and op in ("isub", "xor"):
                return 0
            elif x is y and op in ("and", "or", "imin", "imax", "umin", "umax"):
                return x
            return None
        if op in ("iset", "uset"):
            if all(c):
                f = signed if op == "iset" else lambda x: x & M32
                return int(TEST[sub](f(a[0]), f(a[1])))
            if a[0] is a[1]:
                return int(sub in ("eq", "le", "ge"))
        elif op == "fset" and all(c):
            return int(TEST[sub](bitsf(a[0]), bitsf(a[1])))
        elif op == "sel":
            if c[0]:
                return a[1] if a[0] else a[2]
            if a[1] is a[2] or (c[1] and c[2] and a[1] == a[2]):
                return a[1]
            if a[1] == 1 and a[2] == 0 and c[1] and c[2]:
                return a[0]
            if a[1] == 0 and a[2] == 1 and c[1] and c[2]:
                return self.op("xor", a[0], 1)
        elif op == "fneg":
            if c[0]:
                return a[0] ^ 0x80000000
            if a[0].op == "fneg":
                return a[0].args[0]
        elif op == "fabs":
            if c[0]:
                return a[0] & 0x7FFFFFFF
            if a[0].op in ("fneg", "fabs"):
                return self.op("fabs", a[0].args[0])
        elif op in ("fadd", "fmul"):
            if all(c) and not any((x >> 23 & 255) in (0, 255) and x & 0x7FFFFFFF for x in a):
                x, y = bitsf(a[0]), bitsf(a[1])
                r = fbits(x + y if op == "fadd" else x * y)
                # Twice the digits are enough for a correct result, unless it is tiny.
                if (r >> 23 & 255) not in (0, 255) or r & 0x7FFFFFFF == 0 and (op == "fadd" or x == 0 or y == 0):
                    return r
            for x, y in ((a[0], a[1]), (a[1], a[0])):
                if isinstance(y, int):
                    if op == "fmul" and y == 0x3F800000:
                        return x
                    if op == "fmul" and y == 0xBF800000:
                        return self.op("fneg", x)
                    if op == "fadd" and (y == 0x80000000 or y == 0 and not exact):
                        return x
        elif op == "i2f" and c[0]:
            return fbits(float(signed(a[0])))
        elif op == "u2f" and c[0]:
            return fbits(float(a[0] & M32))
        return None

    def udiv(self, x, d):
        """x / d for a constant d, with a multiplication."""
        if d & (d - 1) == 0:
            return self.op("shr", x, d.bit_length() - 1)
        for s in range(32):
            m = ((1 << (32 + s)) + d - 1) // d
            if m > M32:
                break
            if m * d - (1 << (32 + s)) <= 1 << s:
                return self.op("shr", self.op("umulh", x, m), s)
        s = d.bit_length()
        m = ((1 << (32 + s)) + d - 1) // d - (1 << 32)
        q = self.op("umulh", x, m)
        return self.op("shr", self.op("iadd", self.op("shr", self.op("isub", x, q), 1), q), s - 1)
