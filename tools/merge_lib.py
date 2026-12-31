#!/usr/bin/env python3
"""Merge Liberty files into one: merge_lib.py OUT IN... [--skip REGEX]

ASAP7 comes in five files, but the scripts take one. The head is that of the first file;
templates and cells of all files follow. Cells whose names match --skip are left out."""
import argparse
import re
from pathlib import Path

p = argparse.ArgumentParser(description=__doc__)
p.add_argument("out", type=Path)
p.add_argument("libs", nargs="+", type=Path)
p.add_argument("--skip", default="$^")
a = p.parse_args()


def groups(text):
    """The statements inside of library(...) {...}, each as a string."""
    at = text.index("{", text.index("library")) + 1
    end = text.rindex("}")
    while at < end:
        m = re.compile(r"[;{]|/\*").search(text, at, end)
        if not m:
            break
        if m[0] == "/*":
            at = text.index("*/", m.end()) + 2
        elif m[0] == ";":
            yield text[at:m.end()].strip()
            at = m.end()
        else:
            depth, k = 1, m.end()
            for t in re.compile(r"[{}]").finditer(text, m.end()):
                depth += 1 if t[0] == "{" else -1
                if depth == 0:
                    k = t.end()
                    break
            yield text[at:k].strip()
            at = k


head, seen, cells, skipped = [], set(), [], 0
for n, lib in enumerate(a.libs):
    for g in groups(lib.read_text()):
        name = re.match(r"(\w+)\s*\(\s*\"?([^\")]*)", g)
        if name and name[1] == "cell":
            if re.search(a.skip, name[2]):
                skipped += 1
            else:
                cells.append(g)
        elif name and "{" in g:
            if (name[1], name[2]) not in seen:
                seen.add((name[1], name[2]))
                head.append(g)
        elif n == 0:
            head.append(g)
a.out.write_text("library (merged) {\n" + "\n".join(head + cells) + "\n}\n")
print(f"{len(cells)} cells, {skipped} left out")
