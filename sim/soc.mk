# The SoC: several cores on the shared L2. Included by the Makefile.
#
#   soc_riscv  the required tests on hart 0 in the SoC, compared with Spike. In the
#              tests with virtual memory the other harts disturb it all the time.
#   soc_sync   litmus tests, locks, queues and more, written in C
#   soc_rand   random programs on all harts, checked against the memory model
#   soc_boot   from the boot ROM, over the serial port, with interrupts from the PLIC
#   soc_share  how much do cores that work at the same time slow each other? (no test)
#   soc_bench  one core in the SoC: what does the way to the shared L2 cost?
#
# full: two P-cores, four E-cores and all caches. small: caches so small that lines
# leave them all the time, and a slow memory. In the others hart 0 is a P-core or an E-core.
SOC_full  :=
SOC_small := -GPCORES=2 -GECORES=2 -GBANKS=2 -GL2_SETS=4 -GL2_WAYS=2 -GL3_SETS=8 -GL3_WAYS=4 -GMEM_LATENCY=5 -GMEM_STALL=1
SOC_pe    := -GBOOT_ROM=0 -GPCORES=1 -GECORES=1 -GBANKS=4 -GMEM_LATENCY=5 -GMEM_STALL=1
SOC_ee    := -GBOOT_ROM=0 -GPCORES=0 -GECORES=2 -GBANKS=4 -GMEM_LATENCY=5 -GMEM_STALL=1
SOC_1p    := -GPCORES=1 -GECORES=0
SOC_1e    := -GPCORES=0 -GECORES=1
SOC_HARTS_full  := 6
SOC_HARTS_small := 4
SOC_HARTS_pe    := 2
SOC_HARTS_ee    := 2

SOC_ONLY := $(addprefix $(ROOT)/rtl/soc/,s_pkg.sv s_map.sv s_l2.sv s_port.sv s_soc.sv s_axi.sv s_plic.sv s_uart.sv \
              s_bootrom.sv s_periph.sv s_top.sv)
SOC_RTL  := $(P_RTL) $(filter-out $(SHARED_RTL),$(E_RTL)) $(addprefix $(ROOT)/rtl/shared/,rv_mem_arb.sv rv_ucache.sv rv_clint.sv) $(SOC_ONLY)
SOC_TB   := $(addprefix $(ROOT)/tb/,axi_mem.sv soc/tb_top.sv sim_main.cpp)
# With two P-cores Verilator believes that names in their modules hide each other.
$(BUILD)/soc_%/Vtb_top: $(SOC_RTL) $(SOC_TB)
	@mkdir -p $(BUILD)
	verilator $(subst -O2,-O3 -march=x86-64-v3,$(VFLAGS)) -Wno-VARHIDDEN --top-module tb_top $(SOC_$*) --Mdir $(@D) $^

SOC_SRC   := $(ROOT)/tests/soc
SOC_SEEDS ?= 1:300
.PHONY: soc soc_riscv soc_sync soc_rand soc_boot soc_bench soc_share
soc: soc_riscv soc_sync soc_rand soc_boot soc_bench

SOC_CONF := full small pe ee
soc_rand: $(SOC_CONF:%=$(BUILD)/soc_%/Vtb_top)
	python3 $(SOC_SRC)/run_rand.py --seeds $(SOC_SEEDS) --jobs $(JOBS) --out $(BUILD)/soc_rand \
	  $(foreach c,$(SOC_CONF),$(c)=$(BUILD)/soc_$(c)/Vtb_top=$(SOC_HARTS_$(c)))

# Programs in C, for each configuration: how often each test repeats. The small one
# has to do without most of the litmus tests, for its harts are too slow to meet.
SOC_GCC  := riscv64-unknown-elf-gcc -march=$(ISA) -mabi=lp64d -static -mcmodel=medany -O2 -ffreestanding -fno-common -fno-builtin -Wall -Wno-unused-function \
            -fno-tree-loop-distribute-patterns -nostdlib -nostartfiles -DSTACK_BITS=13 -Wl,--no-warn-rwx-segments -T$(SOC_SRC)/soc.ld
SOC_ROUNDS_litmus_full  ?= 64
SOC_ROUNDS_litmus_small ?= 32
SOC_ROUNDS_litmus_pe    ?= 320
SOC_ROUNDS_litmus_ee    ?= 960
SOC_ROUNDS_sync_full    ?= 60
SOC_ROUNDS_sync_small   ?= 60
SOC_ROUNDS_sync_pe      ?= 200
SOC_ROUNDS_sync_ee      ?= 300
SOC_ROUNDS_boot_full    ?= 300
SOC_ROUNDS_boot_small   ?= 300
SOC_ROUNDS_boot_pe      ?= 1000
SOC_ROUNDS_boot_ee      ?= 1000
# pe and ee start in the RAM, as the required tests want it.
SOC_FLAGS_boot_full     := -DECHO
SOC_FLAGS_boot_small    := -DECHO
SOC_FLAGS_boot_pe       := -DNO_ROM
SOC_FLAGS_boot_ee       := -DNO_ROM
define SOC_PROGRAM
$(BUILD)/soc_prog/$(1)_$(2): $(SOC_SRC)/$(1).c $(SOC_SRC)/crt.S $(SOC_SRC)/soc.h $(SOC_SRC)/soc.ld
	@mkdir -p $$(@D)
	$(SOC_GCC) -DHARTS=$(SOC_HARTS_$(2)) -DROUNDS=$(SOC_ROUNDS_$(1)_$(2)) $(SOC_FLAGS_$(1)_$(2)) $(SOC_SRC)/crt.S $$< -lgcc -o $$@
endef
$(foreach p,litmus sync boot share,$(foreach c,$(SOC_CONF),$(eval $(call SOC_PROGRAM,$(p),$(c)))))

soc_sync: $(foreach c,$(SOC_CONF),$(BUILD)/soc_$(c)/Vtb_top $(BUILD)/soc_prog/litmus_$(c) $(BUILD)/soc_prog/sync_$(c))
	@printf '%s\n' $(foreach c,$(SOC_CONF),litmus_$(c) sync_$(c)) | xargs -P $(JOBS) -I{} sh -c \
	  't={}; $(BUILD)/soc_$${t#*_}/Vtb_top $(BUILD)/soc_prog/$$t +max-cycles=100000000 +stats2 > $(BUILD)/soc_prog/$$t.log 2>&1; echo "exit $$?" >> $(BUILD)/soc_prog/$$t.log'
	@for t in $(foreach c,$(SOC_CONF),litmus_$(c) sync_$(c)); do echo "== $$t"; cat $(BUILD)/soc_prog/$$t.log; done
	@test $$(cat $(foreach c,$(SOC_CONF),$(BUILD)/soc_prog/litmus_$(c).log $(BUILD)/soc_prog/sync_$(c).log) | grep -c '^exit 0$$') = $(words $(foreach c,$(SOC_CONF),1 1))

# boot.c checks the devices from the inside; what really went over the line is checked here.
soc_boot: $(foreach c,$(SOC_CONF),$(BUILD)/soc_$(c)/Vtb_top $(BUILD)/soc_prog/boot_$(c))
	python3 $(ROOT)/tools/bootrom.py --check
	@printf '%s\n' $(SOC_CONF) | xargs -P $(JOBS) -I{} sh -c \
	  '$(BUILD)/soc_{}/Vtb_top $(BUILD)/soc_prog/boot_{} +uart +echo +max-cycles=20000000 > $(BUILD)/soc_prog/boot_{}.log 2>&1; echo "exit $$?" >> $(BUILD)/soc_prog/boot_{}.log'
	@for t in $(SOC_CONF); do echo "== boot_$$t"; cat $(BUILD)/soc_prog/boot_$$t.log; done
	@for t in $(SOC_CONF); do grep -q '^exit 0$$' $(BUILD)/soc_prog/boot_$$t.log || exit 1; done
	@for t in full small; do for w in '^S1-3 Henosis' '^serial port works$$' '^ABCDEFGHIJKLMNOPQRST'; do \
	  grep -q "$$w" $(BUILD)/soc_prog/boot_$$t.log || { echo "boot_$$t: $$w is not on the serial line"; exit 1; }; done; done

soc_share: $(BUILD)/soc_full/Vtb_top $(BUILD)/soc_prog/share_full
	$(BUILD)/soc_full/Vtb_top $(BUILD)/soc_prog/share_full +max-cycles=30000000

SOC_ISA := soc_riscv_pe soc_riscv_ee
.PHONY: $(SOC_ISA)
soc_riscv: $(SOC_ISA)
$(SOC_ISA): soc_riscv_%: $(BUILD)/soc_%/Vtb_top tests
	python3 $(ROOT)/tools/run_tests.py --name soc_$* --list $(REQUIRED) \
	  --tests $(TESTS_OUT) --jobs $(JOBS) --timeout 240 --out $(BUILD)/results/soc_$*.json \
	  -- python3 $(ROOT)/tools/cosim.py $< $(SPIKE) '$(SPIKE_ARGS)' {elf} +max-cycles=3000000
	python3 $(ROOT)/tools/run_tests.py --name soc_$*_self --list $(SELF_CHECK) \
	  --tests $(TESTS_OUT) --jobs $(JOBS) --out $(BUILD)/results/soc_$*_self.json -- $< {elf}

# The same caches and the same memory, once behind rv_memsys and once behind s_l2
SOC_BENCH := p_core_soc soc_1p e_core_soc soc_1e
soc_bench: $(foreach s,$(SOC_BENCH),$(BUILD)/$(s)/Vtb_top)
	$(MAKE) -s -j$(JOBS) bench_programs
	python3 $(ROOT)/tools/bench.py $(BUILD)/results/soc_bench.json $(JOBS) \
	  $(foreach s,$(SOC_BENCH),$(s)=$(BUILD)/$(s)/Vtb_top=$(BENCH_OUT)/run)
