#!/usr/bin/env python3
"""Write the device tree of S1 Henosis: devicetree.py [options] > henosis.dts

The addresses and interrupts are those of rtl/soc/s_map.sv."""
import argparse
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MAP = {k: int(v.replace("_", ""), 16)
       for k, v in re.findall(r"(\w+_(?:BASE|SIZE)) *= 64'h([0-9a-fA-F_]+)", (ROOT / "rtl/soc/s_map.sv").read_text())}
IRQ = {k: int(v) for k, v in re.findall(r"(\w+)_IRQ *= (\d+)", (ROOT / "rtl/soc/s_map.sv").read_text())}


def tree(pcores=2, ecores=4, gcores=8, ram=64, timebase=10_000_000, uartclk=1_843_200, args="console=ttyS0,115200"):
    harts = pcores + ecores

    def reg(name):
        return f"reg = <0x0 {MAP[name + '_BASE']:#x} 0x0 {MAP[name + '_SIZE']:#x}>;"

    def ends(*lines):
        return " ".join(f"<&intc{h} {n}>," for h in range(harts) for n in lines).rstrip(",")

    cpus = ""
    for h in range(harts):
        p = h < pcores
        cpus += f"""
    cpu{h}: cpu@{h} {{
      device_type = "cpu";
      compatible = "uselesscore,{'kateros' if p else 'oxys'}", "riscv";
      reg = <{h}>;
      riscv,isa = "rv64imafdc_zicntr_zicsr_zifencei";
      riscv,isa-base = "rv64i";
      riscv,isa-extensions = "i", "m", "a", "f", "d", "c", "zicntr", "zicsr", "zifencei";
      mmu-type = "riscv,sv39";
      capacity-dmips-mhz = <{1024 if p else 278}>;  // from CoreMark
      intc{h}: interrupt-controller {{
        compatible = "riscv,cpu-intc";
        #interrupt-cells = <1>;
        interrupt-controller;
      }};
    }};"""
    clusters = ""
    for name, first, count in (("P", 0, pcores), ("E", pcores, ecores)):
        if count:
            cores = " ".join(f"core{i} {{ cpu = <&cpu{first + i}>; }};" for i in range(count))
            clusters += f"\n      cluster{int(name == 'E' and pcores > 0)} {{ {cores} }};"
    gpu = f"""
    gpu@{MAP['GPU_BASE']:x} {{
      compatible = "uselesscore,noyce";
      {reg('GPU')}
      interrupts = <{IRQ['GPU']}>;
      interrupt-parent = <&plic>;
    }};""" if gcores else ""
    return f"""/dts-v1/;
/ {{
  #address-cells = <2>;
  #size-cells = <2>;
  compatible = "uselesscore,henosis";
  model = "S1 Henosis";
  chosen {{
    stdout-path = "serial0:115200n8";
    bootargs = "{args}";
    opensbi-config {{
      compatible = "opensbi,config";
      cold-boot-harts = <{' '.join(f'&cpu{h}' for h in range(max(pcores, 1)))}>;  // the fast ones start the system
    }};
  }};
  aliases {{ serial0 = &uart; }};
  cpus {{
    #address-cells = <1>;
    #size-cells = <0>;
    timebase-frequency = <{timebase}>;{cpus}
    cpu-map {{{clusters}
    }};
  }};
  memory@80000000 {{
    device_type = "memory";
    reg = <0x0 0x80000000 0x0 {ram << 20:#x}>;
  }};
  soc {{
    compatible = "simple-bus";
    #address-cells = <2>;
    #size-cells = <2>;
    ranges;
    clint@{MAP['CLINT_BASE']:x} {{
      compatible = "sifive,clint0", "riscv,clint0";
      {reg('CLINT')}
      interrupts-extended = {ends(3, 7)};
    }};
    plic: interrupt-controller@{MAP['PLIC_BASE']:x} {{
      compatible = "sifive,plic-1.0.0", "riscv,plic0";
      {reg('PLIC')}
      interrupts-extended = {ends(11, 9)};
      interrupt-controller;
      #interrupt-cells = <1>;
      #address-cells = <0>;
      riscv,ndev = <31>;
    }};
    uart: serial@{MAP['UART_BASE']:x} {{
      compatible = "ns16550a";
      {reg('UART')}
      interrupts = <{IRQ['UART']}>;
      interrupt-parent = <&plic>;
      clock-frequency = <{uartclk}>;
      current-speed = <115200>;
    }};{gpu}
  }};
}};
"""


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--pcores", type=int, default=2)
    p.add_argument("--ecores", type=int, default=4)
    p.add_argument("--gcores", type=int, default=8)
    p.add_argument("--ram", type=int, default=64, help="MiB")
    p.add_argument("--timebase", type=int, default=10_000_000, help="steps of mtime in what the software calls a second")
    p.add_argument("--uartclk", type=int, default=1_843_200)
    p.add_argument("--args", default="console=ttyS0,115200", help="for the kernel")
    print(tree(**vars(p.parse_args())), end="")
