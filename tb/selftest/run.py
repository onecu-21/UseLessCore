#!/usr/bin/env python3
"""Check that the Verilator harness reports pass, fail, timeout and bad input."""
import struct
import subprocess
import sys


def first_word(path):
    """Read the 8 bytes at 0x80000000 independently of the C++ loader."""
    data = open(path, "rb").read()
    phoff, = struct.unpack_from("<Q", data, 32)
    phentsize, phnum = struct.unpack_from("<HH", data, 54)
    for i in range(phnum):
        kind, _, off, _, paddr, filesz = struct.unpack_from("<IIQQQQ", data, phoff + i * phentsize)
        if kind == 1 and paddr == 0x80000000 and filesz >= 8:
            return struct.unpack_from("<Q", data, off)[0]
    sys.exit("no segment at 0x80000000")


def main():
    sim, elf = sys.argv[1:]
    word = f"+expect={first_word(elf):x}"
    short = "+max-cycles=200"
    cases = [
        ("pass", 0, [elf, word, short]),
        ("fail", 1, [elf, word, "+value=7", short]),
        ("timeout when tohost stays 0", 2, [elf, word, "+value=0", short]),
        ("timeout when memory is wrong", 2, [elf, "+expect=dead", short]),
        ("missing file", 3, ["/nonexistent.elf"]),
        ("not an ELF", 3, [__file__]),
    ]
    bad = 0
    for name, want, args in cases:
        got = subprocess.run([sim, *args], capture_output=True, text=True).returncode
        bad += got != want
        print(f"  {'ok ' if got == want else 'BAD'} {name}: exit {got}, expected {want}")
    print(f"harness self-test: {len(cases) - bad} / {len(cases)} passed")
    sys.exit(bad != 0)


if __name__ == "__main__":
    main()
