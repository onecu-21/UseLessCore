OUTPUT_ARCH(riscv)
ENTRY(_start)
SECTIONS {
  . = 0x80000000;
  .text : { *(.text.init) *(.text*) }
  . = ALIGN(4096);
  .tohost : { *(.tohost) }
  . = ALIGN(4096);
  .data : { *(.rodata*) *(.srodata*) __global_pointer$ = . + 0x800; *(.sdata*) *(.data*) }
  .bss : { *(.sbss*) *(.bss*) *(COMMON) }
}
