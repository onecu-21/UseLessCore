#!/usr/bin/env python3
"""Print the test programs of the required riscv-tests suites, one per line."""
import re
import sys
from pathlib import Path

SUITES = ("rv64ui", "rv64um", "rv64ua", "rv64uf", "rv64ud", "rv64uc", "rv64mi", "rv64si")


def main():
    isa = Path(sys.argv[1])
    for suite in SUITES:
        text = (isa / suite / "Makefrag").read_text().replace("\\\n", " ")
        names = re.search(rf"^{suite}_sc_tests\s*=(.*)$", text, re.M)[1].split()
        assert names, f"no tests found for {suite}"
        for env in ("p", "v"):
            if re.search(rf"^{suite}_{env}_tests\s*=", text, re.M):
                for name in names:
                    print(f"{suite}-{env}-{name}")


if __name__ == "__main__":
    main()
