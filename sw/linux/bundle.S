# Everything that has to be in the memory when Linux starts, for the simulation: the
# firmware (OpenSBI fw_jump), the kernel, and if DTB is defined a device tree, for chips with
# other sizes than the one in the boot ROM.
  .section .firmware, "ax"
  .incbin FIRMWARE
  .section .kernel, "ax"
  .incbin KERNEL
#ifdef DTB
  .section .dtb, "a"
  .incbin DTB
#endif
# The simulation wants this symbol; nobody writes to an odd address.
  .globl tohost
  .set tohost, 1
