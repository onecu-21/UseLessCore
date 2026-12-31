#!/usr/bin/env python3
"""Assemble rtl/soc/bootrom.S into the ROM module rtl/soc/s_bootrom.sv, with the device tree
of the whole chip (see devicetree.py) behind the code. Needs dtc.

With --check only compare: the module in the repository has to match its source.
"""
import subprocess
import sys
import tempfile
from pathlib import Path

import devicetree

SOC = Path(__file__).resolve().parent.parent / "rtl/soc"
WORDS = 1024  # of 8 bytes
CODE = 61     # words of code; three parameters follow
GNU = "riscv64-unknown-elf-"


def module():
    with tempfile.TemporaryDirectory() as tmp:
        elf, raw = Path(tmp, "rom"), Path(tmp, "rom.bin")
        blob = subprocess.run(["dtc", "-I", "dts", "-O", "dtb"], input=devicetree.tree().encode(), check=True,
                              capture_output=True).stdout
        subprocess.run([GNU + "gcc", "-march=rv64i_zicsr", "-mabi=lp64", "-nostdlib", "-static", "-Wl,-Ttext=0x10000",
                        "-Wl,--no-relax", f"-DDTB_WORDS={(len(blob) + 7) // 8}", SOC / "bootrom.S", "-o", elf], check=True)
        subprocess.run([GNU + "objcopy", "-O", "binary", "-j", ".text", elf, raw], check=True)
        data = raw.read_bytes()
    assert len(data) <= 8 * CODE, "the boot code is too long"
    data += bytes(8 * (CODE + 3) - len(data)) + blob
    assert len(data) <= 8 * WORDS, "the device tree is too long"
    data += bytes(-len(data) % 8)
    lines = [f"      10'd{i // 8}: data = 64'h{int.from_bytes(data[i:i + 8], 'little'):016x};" for i in range(0, len(data), 8)
             if any(data[i:i + 8])]
    return f"""// Boot ROM with the device tree. Made by tools/bootrom.py from bootrom.S; do not edit.
module s_bootrom #(
    parameter logic [15:0] UART_DIV = 16'd1,
    parameter logic [63:0] DTB_ADDR = 64'h1_0200,  // of the device tree: here, or somewhere else
    parameter logic [63:0] DTB_COPY = 64'h0        // where to copy it to; 0: it stays
) (
    input  logic [12:3] addr,
    output logic [63:0] data
);
  always_comb begin
    case (addr)
{chr(10).join(lines)}
      10'd{CODE}: data = DTB_COPY;
      10'd{CODE + 1}: data = DTB_ADDR;
      10'd{CODE + 2}: data = 64'(UART_DIV);
      default: data = '0;
    endcase
  end
endmodule
"""


if __name__ == "__main__":
    out = SOC / "s_bootrom.sv"
    if "--check" in sys.argv:
        sys.exit(out.read_text() != module() and "s_bootrom.sv is not what bootrom.S says: run tools/bootrom.py")
    out.write_text(module())
