# Build and run everything from here:
#   make -C sim tests       build the official riscv-tests programs
#   make -C sim spike       run them on Spike (checks tools, tests and runner)
#   make -C sim selftest    check the Verilator harness against a dummy DUT
#   make -C sim cexp        check the expansion of every compressed instruction
#   make -C sim ucache      random accesses to the outer cache alone
#   make -C sim l2          random accesses of many agents to the shared, banked L2
#   make -C sim testfloat   check the floating-point units with Berkeley TestFloat
#   make -C sim e_core      run the E-core's required tests, with Spike comparison
#   make -C sim p_core      the same for the P-core
#   make -C sim rand        random programs on both cores, compared with Spike
#                           (RAND_SEEDS=first:count picks others)
#   make -C sim bench       benchmarks on both cores, compared with Spike and
#                           then measured (cycles and IPC)
#   make -C sim bench_levels  the P-core with memory 80 cycles away: without L2
#                           and L3, with L2, and with both
#   make -C sim synth_e_core  synthesize the E-core with Yosys (needs sv2v)
#   make -C sim synth_p_core  the same for the P-core (about 17 minutes, 5 GB of memory)
#   make -C sim synth_memsys  the same for L2 and L3
#   make -C sim gpu         the GPU: TestFloat, kernels and random programs, compared
#                           with a model step by step (see gpu.mk)
#   make -C sim synth_gpu   the same for the GPU
#   make -C sim soc         two P-cores and four E-cores: random programs, litmus tests, locks
#                           and queues, the required tests, boot ROM and devices, benchmarks
#                           (see soc.mk)
#   make -C sim linux linux_ee linux_qemu  boot Linux (see linux.mk)
#   make -C sim synth_soc   synthesize what connects the cores, without cores and caches
#   make -C sim check       all of the above
#   make -C sim timing_e_core timing_p_core timing_memsys timing_gpu  estimate the longest path with a
#                           standard cell library (needs LIBERTY)
ROOT      := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/..)
BUILD     := $(ROOT)/build
TESTS_SRC := $(ROOT)/third_party/riscv-tests
TESTS_OUT := $(BUILD)/tests
PICOLIBC  ?= /usr/lib/picolibc/riscv64-unknown-elf/include
SV2V      ?= $(HOME)/rv64-tools/bin/sv2v
TESTFLOAT ?= $(HOME)/rv64-tools/src/berkeley-testfloat-3/build/Linux-x86_64-GCC/testfloat_gen
LIBERTY   ?= $(HOME)/rv64-tools/lib/nangate45.lib
SPIKE     ?= $(HOME)/rv64-tools/spike/bin/spike
JOBS      ?= 8

# The v tests need C library headers only; nothing from picolibc is linked.
TEST_GCC_OPTS := -static -mcmodel=medany -fvisibility=hidden -nostdlib -nostartfiles -isystem $(PICOLIBC)

# SYNCASYNCNET misfires on assertions that use "disable iff (!rst_n)".
VFLAGS := --cc --exe --build -j $(JOBS) --assert -Wall -Wno-SYNCASYNCNET --timing -O3 -CFLAGS "-O2 -std=c++17"

# Every core runs with two memories, because timing changes expose hazards.
# The slow one has a tiny L2 and L3, so that lines are replaced all the time.
MEM_fast := -GMEM_LATENCY=1
MEM_slow := -GMEM_LATENCY=5 -GMEM_STALL=1 -GL2_SETS=8 -GL2_WAYS=2 -GL3_SETS=16 -GL3_WAYS=4
MEM_far  := -GMEM_LATENCY=20
# 512 KiB L2 and 2 MiB L3, memory at a realistic distance
MEM_soc  := -GMEM_LATENCY=80 -GL2_SETS=1024 -GL3_SETS=2048
# The same without the L3, and without both, to see what each level gives
MEM_l2   := -GMEM_LATENCY=80 -GL2_SETS=1024
MEM_none := -GMEM_LATENCY=80

# Both cores have the same ISA, pass the same tests, and are compared with the
# same model.
REQUIRED   := $(ROOT)/tb/required.list
# These check themselves: their timing cannot match Spike's.
SELF_CHECK := $(ROOT)/tb/self_check.list
ISA        := rv64gc
SPIKE_ARGS := -m2 --isa=$(ISA)_zicntr_zicclsm --priv=msu --pmpregions=16 --pmpgranularity=64 --triggers=0
CORES      := e_core p_core
SHARED_RTL := $(addprefix $(ROOT)/rtl/shared/,rv_pkg.sv rv_cexp.sv rv_decoder.sv rv_alu.sv rv_div.sv rv_priv.sv \
                rv_pmp.sv rv_tlb.sv rv_ptw.sv rv_amo_alu.sv rv_fp_pkg.sv rv_fpu.sv rv_fdiv.sv \
                rv_ram.sv rv_cache.sv)
E_RTL      := $(SHARED_RTL) $(addprefix $(ROOT)/rtl/e_core/,e_fetch.sv e_lsu.sv e_muldiv.sv e_fpu.sv e_core.sv)
P_RTL      := $(SHARED_RTL) \
              $(addprefix $(ROOT)/rtl/p_core/,p_pkg.sv p_fifo.sv p_ibuf.sv p_bhash.sv p_bpred.sv p_fetch.sv p_align.sv p_decode.sv \
                p_rename.sv p_iq.sv p_dcache.sv p_agu.sv p_lsu.sv p_muldiv.sv p_fpu.sv p_core.sv)
# The system around the core
MEM_RTL    := $(addprefix $(ROOT)/rtl/shared/,rv_mem_arb.sv rv_ucache.sv rv_amo_seq.sv rv_memsys.sv)
TB_SRC     := $(MEM_RTL) $(ROOT)/rtl/shared/rv_clint.sv \
              $(addprefix $(ROOT)/tb/,rv_mem.sv rv_platform.sv sim_main.cpp)

# Our own tests, named dir-p-*, next to the official ones.
DIRECTED := $(patsubst $(ROOT)/tests/directed/%.S,dir-p-%,$(wildcard $(ROOT)/tests/directed/*.S))

RAND       := $(CORES:%=rand_%) $(CORES:%=rand_irq_%)
RAND_SEEDS ?= 1:300
RAND_GCC   := -mabi=lp64 -static -mcmodel=medany -nostdlib -nostartfiles \
              -Wl,--no-warn-rwx-segments -I$(TESTS_SRC)/env/p -I$(TESTS_SRC)/isa/macros/scalar \
              -T$(TESTS_SRC)/env/p/link.ld

.PHONY: check tests spike selftest cexp ucache l2 testfloat e_core p_core rand $(RAND) synth_e_core synth_p_core synth_memsys synth_gpu synth_soc timing_e_core timing_p_core timing_memsys timing_gpu clean
check: spike selftest cexp ucache l2 testfloat e_core p_core rand bench gpu soc synth_e_core synth_p_core synth_memsys synth_gpu synth_soc

include $(ROOT)/sim/bench.mk
include $(ROOT)/sim/gpu.mk
include $(ROOT)/sim/soc.mk
include $(ROOT)/sim/linux.mk

$(BUILD)/tests.list: $(ROOT)/tools/list_tests.py $(wildcard $(TESTS_SRC)/isa/rv64*/Makefrag)
	@mkdir -p $(BUILD)
	python3 $< $(TESTS_SRC)/isa > $@.tmp && mv $@.tmp $@

$(TESTS_OUT)/dir-p-%: $(ROOT)/tests/directed/%.S
	@mkdir -p $(TESTS_OUT)
	riscv64-unknown-elf-gcc -march=rv64g -mabi=lp64d $(TEST_GCC_OPTS) -Wl,--no-warn-rwx-segments \
	  -I$(TESTS_SRC)/env/p -I$(TESTS_SRC)/isa/macros/scalar -T$(TESTS_SRC)/env/p/link.ld $< -o $@

tests: $(BUILD)/tests.list $(addprefix $(TESTS_OUT)/,$(DIRECTED))
	@mkdir -p $(TESTS_OUT)
	$(MAKE) -s -j$(JOBS) -C $(TESTS_OUT) -f $(TESTS_SRC)/isa/Makefile \
	  src_dir=$(TESTS_SRC)/isa XLEN=64 RISCV_GCC_OPTS='$(TEST_GCC_OPTS)' $$(cat $<)
	@echo "built $$(wc -w < $<) tests"

spike: tests
	python3 $(ROOT)/tools/run_tests.py --name spike --list $(BUILD)/tests.list \
	  --tests $(TESTS_OUT) --jobs $(JOBS) --out $(BUILD)/results/spike.json \
	  -- $(SPIKE) --isa=$(ISA)_zicntr_zicclsm {elf}

# The floating-point units alone, against Berkeley TestFloat
FPU_CASES ?= 1000000
FPU_SRC   := $(addprefix $(ROOT)/rtl/,shared/rv_fp_pkg.sv shared/rv_fpu.sv shared/rv_fdiv.sv e_core/e_muldiv.sv e_core/e_fpu.sv)
FPU_UNITS := e_core p_core
$(FPU_UNITS:%=$(BUILD)/fpu_%/Vtb_fpu): $(BUILD)/fpu_%/Vtb_fpu: $(FPU_SRC) $(ROOT)/tests/fpu/tb_fpu.sv $(ROOT)/tests/fpu/fpu_main.cpp
	verilator --cc --exe --build -j $(JOBS) --assert -Wall -Wno-SYNCASYNCNET -O3 -CFLAGS "-O2 -std=c++17" --top-module tb_fpu \
	  -GE_CORE=1\'b$(if $(filter e_core,$*),1,0) --Mdir $(@D) $^

testfloat: $(FPU_UNITS:%=$(BUILD)/fpu_%/Vtb_fpu)
	for u in $^; do echo $$u; python3 $(ROOT)/tests/fpu/run.py $$u $(TESTFLOAT) $(JOBS) $(FPU_CASES) || exit 1; done

# Every compressed instruction, checked with the GNU tools
$(BUILD)/cexp/Vtb_cexp: $(ROOT)/rtl/shared/rv_cexp.sv $(ROOT)/tests/cexp/tb_cexp.sv
	verilator --binary --timing -Wall -Wno-DECLFILENAME -Wno-STMTDLY --Mdir $(@D) --top-module tb_cexp $^

cexp: $(BUILD)/cexp/Vtb_cexp
	python3 $(ROOT)/tests/cexp/check.py $<

# The outer cache alone, one level or two, with near, slow and far memory
UC_1 := -GLEVELS=1 -GMEM_LAT=1
UC_2 := -GLEVELS=1 -GMEM_LAT=20 -GMEM_STALL=1
UC_3 := -GLEVELS=2 -GMEM_LAT=5 -GMEM_STALL=1
UC_4 := -GLEVELS=2 -GMEM_LAT=40
UC_SEEDS ?= 1 2 3 4 5
$(BUILD)/ucache_%/Vtb_ucache: $(ROOT)/rtl/shared/rv_ram.sv $(ROOT)/rtl/shared/rv_amo_alu.sv $(ROOT)/rtl/shared/rv_ucache.sv $(ROOT)/tb/rv_mem.sv $(ROOT)/tests/ucache/tb_ucache.sv
	@mkdir -p $(BUILD)
	verilator --binary -j $(JOBS) --timing --assert -Wall -Wno-SYNCASYNCNET -Wno-BLKSEQ -Wno-UNUSEDSIGNAL -O3 -CFLAGS -O2 \
	  --top-module tb_ucache $(UC_$*) --Mdir $(@D) $^

ucache: $(foreach c,1 2 3 4,$(BUILD)/ucache_$(c)/Vtb_ucache)
	@for t in $^; do for s in $(UC_SEEDS); do echo "$$t +seed=$$s"; done; done | xargs -P $(JOBS) -L1 timeout 300 > $(BUILD)/ucache.log 2>&1; \
	  grep -v "^- " $(BUILD)/ucache.log; test $$(grep -c "^PASS" $(BUILD)/ucache.log) = $$((4 * $(words $(UC_SEEDS))))

# The shared L2 of the SoC: near memory, slow memory, and the whole system (six
# cores, eight others, eight banks). Besides the random test: does everybody get
# a turn (+fair), and how much do the banks deliver (+speed)?
L2_fast := -GMEM_LAT=1
L2_slow := -GMEM_STALL=1 -GCHANNELS=2
L2_full := -GCORES=6 -GOTHERS=8 -GBANKS=8 -GCHANNELS=4 -GSMALL=0
# The memory so far away that the queues of the AXI port fill up
L2_far  := -GCORES=6 -GOTHERS=8 -GBANKS=8 -GMEM_LAT=300 -GMEM_STALL=1
L2_SEEDS ?= 1 2 3 4
$(BUILD)/l2_%/Vtb_l2: $(ROOT)/rtl/soc/s_pkg.sv $(addprefix $(ROOT)/rtl/shared/,rv_ram.sv rv_amo_alu.sv rv_ucache.sv) $(addprefix $(ROOT)/rtl/soc/,s_l2.sv s_axi.sv) $(ROOT)/tb/axi_mem.sv $(ROOT)/tests/l2/tb_l2.sv
	@mkdir -p $(BUILD)
	verilator --binary -j $(JOBS) --timing --assert -Wall -Wno-SYNCASYNCNET -Wno-BLKSEQ -Wno-UNUSEDSIGNAL -O3 -CFLAGS -O2 \
	  --top-module tb_l2 $(L2_$*) --Mdir $(@D) $^

l2: $(foreach c,fast slow full far,$(BUILD)/l2_$(c)/Vtb_l2)
	@(for t in $(filter-out %/l2_far/Vtb_l2,$^); do for a in +fair +speed $(L2_SEEDS:%=+seed=%); do echo "$$t $$a"; done; done; \
	  for s in $(L2_SEEDS); do echo "$(BUILD)/l2_far/Vtb_l2 +seed=$$s +n=200000"; done) | xargs -P $(JOBS) -L1 timeout 300 > $(BUILD)/l2.log 2>&1; \
	  grep -v "^- " $(BUILD)/l2.log; test $$(grep -c "^PASS" $(BUILD)/l2.log) = $$((4 * $(words $(L2_SEEDS)) + 3))

$(BUILD)/selftest/Vtb_top: $(ROOT)/tb/selftest/tb_top.sv $(ROOT)/tb/rv_mem.sv $(ROOT)/tb/sim_main.cpp
	verilator $(VFLAGS) --top-module tb_top --Mdir $(BUILD)/selftest $^

selftest: $(BUILD)/selftest/Vtb_top tests
	python3 $(ROOT)/tb/selftest/run.py $< $(TESTS_OUT)/rv64ui-p-add

$(BUILD)/e_core_%/Vtb_top: $(E_RTL) $(ROOT)/tb/e_core/tb_top.sv $(TB_SRC)
	@mkdir -p $(BUILD)
	verilator $(VFLAGS) --top-module tb_top $(MEM_$*) --Mdir $(@D) $^

$(BUILD)/p_core_%/Vtb_top: $(P_RTL) $(ROOT)/tb/p_core/tb_top.sv $(TB_SRC)
	@mkdir -p $(BUILD)
	verilator $(VFLAGS) --top-module tb_top $(MEM_$*) --Mdir $(@D) $^

$(CORES): %: $(BUILD)/%_fast/Vtb_top $(BUILD)/%_slow/Vtb_top tests
	for l in fast slow; do python3 $(ROOT)/tools/run_tests.py --name $@_$$l --list $(REQUIRED) \
	  --tests $(TESTS_OUT) --jobs $(JOBS) --out $(BUILD)/results/$@_$$l.json \
	  -- python3 $(ROOT)/tools/cosim.py $(BUILD)/$@_$$l/Vtb_top $(SPIKE) '$(SPIKE_ARGS)' {elf} || exit 1; \
	  python3 $(ROOT)/tools/run_tests.py --name $@_$${l}_self --list $(SELF_CHECK) \
	  --tests $(TESTS_OUT) --jobs $(JOBS) --out $(BUILD)/results/$@_$${l}_self.json \
	  -- $(BUILD)/$@_$$l/Vtb_top {elf} || exit 1; done

# Random programs; the irq ones also run with random external interrupts.
define RAND_RUN
python3 $(ROOT)/tools/rand_run.py --seeds $(RAND_SEEDS) --out $(BUILD)/rand/$@ --jobs $(JOBS) \
	  --march $(ISA) --priv $(1) --spike $(SPIKE) --spike-args '$(SPIKE_ARGS)' --gcc-args '$(RAND_GCC)' $^
endef

rand: $(RAND)
$(CORES:%=rand_%): rand_%: $(BUILD)/%_fast/Vtb_top $(BUILD)/%_slow/Vtb_top
	$(call RAND_RUN,su)
$(CORES:%=rand_irq_%): rand_irq_%: $(BUILD)/%_fast/Vtb_top $(BUILD)/%_slow/Vtb_top
	$(call RAND_RUN,irq)

$(BUILD)/synth/e_core.v: $(E_RTL)
$(BUILD)/synth/p_core.v: $(P_RTL)
$(BUILD)/synth/g_top.v: $(GPU_RTL)
$(BUILD)/synth/rv_memsys.v: $(addprefix $(ROOT)/rtl/shared/,rv_ram.sv rv_amo_alu.sv) $(MEM_RTL)
$(BUILD)/synth/s_top.v: $(SOC_RTL)
$(BUILD)/synth/s_l2.v: $(addprefix $(ROOT)/rtl/shared/,rv_ram.sv rv_amo_alu.sv rv_ucache.sv) $(filter %s_pkg.sv %s_l2.sv,$(SOC_ONLY))
$(patsubst %,$(BUILD)/synth/%.v,$(CORES) rv_memsys g_top s_l2 s_top):
	@mkdir -p $(@D)
	$(SV2V) $^ > $@.tmp && mv $@.tmp $@

# The RAMs stay black boxes; in a chip they are macros, not gates.
synth_memsys: synth_rv_memsys
synth_gpu: synth_g_top
timing_gpu: timing_g_top
timing_memsys: timing_rv_memsys
synth_e_core synth_p_core synth_rv_memsys synth_g_top: synth_%: $(BUILD)/synth/%.v
	yosys -q -l $(BUILD)/synth/$*.log -p 'read_verilog $<; hierarchy -check -top $*; blackbox *rv_ram*; script $(ROOT)/sim/synth.ys'
	@grep -E 'umber of cells' $(BUILD)/synth/$*.log | tail -1

# What is new in the SoC: the ports of the cores, the crossbar, the devices, the AXI4
# port and what gives work to the cores of the GPU. The cores and the caches in the banks
# are black boxes here.
SYNTH_BOX_s_top := *p_core* *e_core* *g_core* *s_l2*
SYNTH_BOX_s_l2  := *rv_ucache*
synth_soc: synth_s_top synth_s_l2
synth_s_top synth_s_l2: synth_%: $(BUILD)/synth/%.v
	yosys -q -l $(BUILD)/synth/$*.log -p 'read_verilog $<; hierarchy -check -top $*; blackbox $(SYNTH_BOX_$*); script $(ROOT)/sim/synth.ys'
	@grep -E 'umber of cells' $(BUILD)/synth/$*.log | tail -1

# Delay of the logic between registers, without the registers themselves, wires
# and RAMs. abc optimizes for speed only: its area scripts make paths longer. The
# two netlists are for listing more paths: gates, and the names of the registers.
TIMING_YS = read_verilog $<; hierarchy -check -top $*; blackbox *rv_ram*; \
            synth -flatten -run begin:abc; write_blif -icells -cname $(BUILD)/synth/$*_names.blif; dfflibmap -liberty $(LIBERTY); \
            abc -liberty $(LIBERTY) -script $(ROOT)/sim/timing.abc; opt_clean; stat -liberty $(LIBERTY); \
            write_blif -cname -gates $(BUILD)/synth/$*_mapped.blif
timing_e_core timing_p_core timing_rv_memsys timing_g_top: timing_%: $(BUILD)/synth/%.v
	yosys -q -l $(BUILD)/synth/$*_timing.log -p '$(TIMING_YS)'
	@grep -o 'Delay = *[0-9.]* ps' $(BUILD)/synth/$*_timing.log | tail -1
	@grep -h 'Chip area\|Start-point' $(BUILD)/synth/$*_timing.log | tail -2

clean:
	rm -rf $(TESTS_OUT) $(BUILD)/tests.list $(BUILD)/results $(BUILD)/selftest $(BUILD)/cexp $(BUILD)/fpu $(BUILD)/fpu_* $(BUILD)/e_core_* $(BUILD)/p_core_* $(BUILD)/gpu $(BUILD)/rand $(BUILD)/synth
