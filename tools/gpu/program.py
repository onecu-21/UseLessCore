"""Puts compiled shaders and their buffers into one program for the testbench.

The argument of the threads is a block of words in memory (see A_* in lower.py):
    0 scratch memory   2 plain uniforms   3 inputs   4 outputs   5-7 work groups
    8-23 uniform buffers   24-39 storage buffers   40-55 sizes of the storage buffers"""
from lower import A_SSBO, A_SSBO_SIZE, A_UBO, A_WORDS

HARTS = 256   # hardware threads of the largest configuration


class Program:
    def __init__(self):
        self.shaders, self.runs, self.buffers = {}, [], {}

    def buffer(self, name, size=0, words=None):
        self.buffers[name] = (size or 4 * len(words), words)

    def shader(self, name, shader):
        self.shaders[name] = shader

    def run(self, name, groups=(1, 1, 1), storage={}, uniform={}, plain=0, inputs=0, outputs=0, threads=None, flags=0):
        x, y, z = (tuple(groups) + (1, 1))[:3]
        a, b, c = self.shaders[name].local_size
        self.runs.append((name, (x, y, z), storage, uniform, plain, inputs, outputs, threads or x * y * z * a * b * c, flags))

    def text(self):
        out = [s.text for s in self.shaders.values()]
        out += [".align 64", "launches:"]
        for k, r in enumerate(self.runs):
            out.append(f"  .word {r[0]}, {r[7]}, {r[8]}, args{k}")
        out.append("  .word 0")
        for k, (_, groups, storage, uniform, plain, inputs, outputs, _, _) in enumerate(self.runs):
            w = [0] * A_WORDS
            w[0], w[2], w[3], w[4], w[5:8] = "scratch", plain, inputs, outputs, groups
            for n, b in uniform.items():
                w[A_UBO + n] = b
            for n, b in storage.items():
                name, _, at = b.partition("+")
                w[A_SSBO + n], w[A_SSBO_SIZE + n] = b, self.buffers[name][0] - int(at or 0)
            out += [".align 64", f"args{k}: .word {', '.join(map(str, w))}"]
        for name, (size, words) in self.buffers.items():
            out += [".align 64", f"{name}:"]
            if words is None:
                out.append(f"  .space {size}")
            else:
                out += [f"  .word {', '.join(str(w) for w in words[k:k + 16])}" for k in range(0, len(words), 16)]
        out += [".align 64", f"scratch: .space {HARTS * max([s.scratch for s in self.shaders.values()] + [4])}"]
        return "\n".join(out) + "\n"
