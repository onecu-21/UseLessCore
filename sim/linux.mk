# Linux on the SoC. Included by the Makefile; not a part of `check`, for it needs things
# from outside and a lot of time.
#
#   make -C sim linux_qemu   boots the same software on QEMU, which has the same addresses:
#                            seconds. For finding mistakes in the software
#   make -C sim linux_ee     on two E-cores
#   make -C sim linux        on two P-cores and four E-cores, from the boot ROM: hours
#
# Debian has the parts: linux-source-6.12, opensbi, gcc-riscv64-linux-gnu,
# device-tree-compiler, qemu-system-misc, and busybox-static for riscv64.
LINUX_SRC ?= $(HOME)/rv64-tools/src/linux
OPENSBI   ?= /usr/lib/riscv64-linux-gnu/opensbi/generic/fw_jump.bin
BUSYBOX   ?= $(HOME)/rv64-tools/busybox-riscv64
SW_LINUX  := $(ROOT)/sw/linux
LINUX_OUT := $(BUILD)/linux
LINUX_MK  := $(MAKE) -C $(LINUX_SRC) ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu- O=$(LINUX_OUT)/obj
LINUX_UP  := == Henosis is up

$(LINUX_OUT)/Image: $(SW_LINUX)/henosis.config $(SW_LINUX)/init $(SW_LINUX)/initramfs.list
	@mkdir -p $(LINUX_OUT)/obj
	sed 's# INIT # $(SW_LINUX)/init #; s# BUSYBOX # $(BUSYBOX) #' $(SW_LINUX)/initramfs.list > $(LINUX_OUT)/initramfs.list
	$(LINUX_MK) -s tinyconfig
	cat $(SW_LINUX)/henosis.config >> $(LINUX_OUT)/obj/.config
	echo 'CONFIG_INITRAMFS_SOURCE="$(LINUX_OUT)/initramfs.list"' >> $(LINUX_OUT)/obj/.config
	echo 'CONFIG_INITRAMFS_COMPRESSION_NONE=y' >> $(LINUX_OUT)/obj/.config
	$(LINUX_MK) -s olddefconfig
	$(LINUX_MK) -s Image
	cp $(LINUX_OUT)/obj/arch/riscv/boot/Image $@

# The device tree of the whole chip is in the boot ROM. Others come with the program.
LINUX_DT_ee   := --pcores 0 --ecores 2 --gcores 0
LINUX_DT_qemu := --gcores 0
$(LINUX_OUT)/%.dtb: $(ROOT)/tools/devicetree.py $(ROOT)/rtl/soc/s_map.sv
	@mkdir -p $(@D)
	python3 $< $(LINUX_DT_$*) | dtc -O dtb -o $@

# Firmware at the start of the memory, the kernel 2 MiB behind it
LINUX_LD = riscv64-unknown-elf-gcc -march=rv64gc -mabi=lp64d -nostdlib -static '-DFIRMWARE="$(OPENSBI)"' '-DKERNEL="$(LINUX_OUT)/Image"' \
           -Wl,-n -Wl,-e,0x80000000 -Wl,--section-start=.firmware=0x80000000 -Wl,--section-start=.kernel=0x80200000 -Wl,--no-warn-rwx-segments
$(LINUX_OUT)/full.elf: $(SW_LINUX)/bundle.S $(LINUX_OUT)/Image
	$(LINUX_LD) $< -o $@
$(LINUX_OUT)/ee.elf: $(SW_LINUX)/bundle.S $(LINUX_OUT)/Image $(LINUX_OUT)/ee.dtb
	$(LINUX_LD) '-DDTB="$(LINUX_OUT)/ee.dtb"' -Wl,--section-start=.dtb=0x83f00000 $< -o $@

# The simulator is built twice: the second time the compiler knows from a short run what is
# done often. That makes it about three times as fast.
LINUX_SIM_full :=
LINUX_SIM_ee   := -GPCORES=0 -GECORES=2 -GBANKS=4 "-GDTB_ADDR=64'h83f00000"
define LINUX_VERILATE
verilator --cc --exe --build -j $(JOBS) --assert -Wall -Wno-SYNCASYNCNET -Wno-VARHIDDEN --timing -O3 --x-assign fast --x-initial fast \
	  -CFLAGS "-O3 -march=x86-64-v3 -std=c++17 $(1)" -LDFLAGS "$(1)" --top-module tb_top -GRAM_KIB=65536 $(LINUX_SIM_$*)
endef
$(LINUX_OUT)/sim_%/Vtb_top: $(SOC_RTL) $(SOC_TB) $(LINUX_OUT)/%.elf
	@mkdir -p $(@D)
	$(call LINUX_VERILATE,-fprofile-generate -fprofile-update=atomic -fprofile-dir=$(@D)/profile) --Mdir $(@D) $(SOC_RTL) $(SOC_TB)
	-$@ $(LINUX_OUT)/$*.elf +max-cycles=60000
	$(call LINUX_VERILATE,-fprofile-use=$(@D)/profile -fprofile-partial-training -Wno-missing-profile) -MAKEFLAGS -B --Mdir $(@D) $(SOC_RTL) $(SOC_TB)

.PHONY: linux linux_ee linux_qemu
linux: $(LINUX_OUT)/sim_full/Vtb_top $(LINUX_OUT)/full.elf
	$< $(LINUX_OUT)/full.elf +uart '+stop=$(LINUX_UP)' +stats +stats2 +max-cycles=2000000000
linux_ee: $(LINUX_OUT)/sim_ee/Vtb_top $(LINUX_OUT)/ee.elf
	$< $(LINUX_OUT)/ee.elf +uart '+stop=$(LINUX_UP)' +stats +stats2 +max-cycles=2000000000
linux_qemu: $(LINUX_OUT)/Image $(LINUX_OUT)/qemu.dtb
	qemu-system-riscv64 -machine virt -smp 6 -m 64 -nographic -bios $(OPENSBI) -kernel $(LINUX_OUT)/Image -dtb $(LINUX_OUT)/qemu.dtb
