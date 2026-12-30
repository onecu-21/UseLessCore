#!/usr/bin/env python3
"""Assemble rtl/soc/bootrom.S into the ROM module rtl/soc/s_bootrom.sv.

With --check only compare: the module in the repository has to match its source.
"""
import subprocess
import sys
import tempfile
from pathlib import Path

SOC = Path(__file__).resolve().parent.parent / "rtl/soc"
WORDS = 32  # of 8 bytes; the last one is a parameter
GNU = "riscv64-unknown-elf-"


def module():
    with tempfile.TemporaryDirectory() as tmp:
        elf, raw = Path(tmp, "rom"), Path(tmp, "rom.bin")
        subprocess.run([GNU + "gcc", "-march=rv64i_zicsr", "-mabi=lp64", "-nostdlib", "-static", "-Wl,-Ttext=0x10000",
                        "-Wl,--no-relax", SOC / "bootrom.S", "-o", elf], check=True)
        subprocess.run([GNU + "objcopy", "-O", "binary", "-j", ".text", elf, raw], check=True)
        data = raw.read_bytes()
    assert len(data) <= 8 * (WORDS - 1), "the boot code is too long"
    data += bytes(-len(data) % 8)
    lines = [f"      5'd{i // 8}: data = 64'h{int.from_bytes(data[i:i + 8], 'little'):016x};" for i in range(0, len(data), 8)]
    return f"""// Boot ROM. Made by tools/bootrom.py from bootrom.S; do not edit.
module s_bootrom #(
    parameter logic [15:0] UART_DIV = 16'd1
) (
    input  logic [7:3]  addr,
    output logic [63:0] data
);
  always_comb begin
    case (addr)
{chr(10).join(lines)}
      5'd31: data = 64'(UART_DIV);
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
