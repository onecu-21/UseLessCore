# Build and run everything from here:
#   make -C sim tests       build the official riscv-tests programs
#   make -C sim spike       run them on Spike (checks tools, tests and runner)
#   make -C sim selftest    check the Verilator harness against a dummy DUT
#   make -C sim cexp        check the expansion of every compressed instruction
#   make -C sim testfloat   check the floating-point units with Berkeley TestFloat
#   make -C sim e_core      run the E-core's required tests, with Spike comparison
#   make -C sim p_core      the same for the P-core
#   make -C sim rand        random programs on both cores, compared with Spike
#                           (RAND_SEEDS=first:count picks others)
#   make -C sim bench       benchmarks on both cores, compared with Spike and
#                           then measured (cycles and IPC)
#   make -C sim synth_e_core  synthesize the E-core with Yosys (needs sv2v)
#   make -C sim synth_p_core  the same for the P-core (about three minutes)
#   make -C sim timing_e_core timing_p_core  estimate the longest path with a
#                           standard cell library (needs LIBERTY)
#   make -C sim check       all of the above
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
MEM_fast := -GMEM_LATENCY=1
MEM_slow := -GMEM_LATENCY=5 -GMEM_STALL=1
MEM_far  := -GMEM_LATENCY=20

# Tests each core must pass now, and the ISA it is compared with. Both only
# ever grow.
M_ONLY     := --priv=m --pmpregions=0
M_S_U      := --priv=msu --pmpregions=16 --pmpgranularity=64 --triggers=0
E_REQUIRED := $(ROOT)/tb/e_core/required.list
E_ISA      := rv64im_zicsr_zifencei
E_SPIKE    := --isa=$(E_ISA)_zicclsm $(M_ONLY)
E_RTL      := $(addprefix $(ROOT)/rtl/shared/,rv_pkg.sv rv_decoder.sv rv_alu.sv rv_div.sv rv_csr.sv rv_mem_arb.sv) \
              $(addprefix $(ROOT)/rtl/e_core/,e_fetch.sv e_lsu.sv e_mul.sv e_core.sv)
P_REQUIRED := $(ROOT)/tb/p_core/required.list
# These check themselves: their timing cannot match Spike's.
P_SELF     := $(ROOT)/tb/p_core/self_check.list
P_ISA      := rv64gc
P_SPIKE    := -m2 --isa=$(P_ISA)_zicntr_zicclsm $(M_S_U)
P_RTL      := $(addprefix $(ROOT)/rtl/shared/,rv_pkg.sv rv_cexp.sv rv_decoder.sv rv_alu.sv rv_div.sv rv_priv.sv rv_pmp.sv rv_tlb.sv rv_ptw.sv rv_ram.sv rv_mem_arb.sv rv_amo_alu.sv rv_fp_pkg.sv rv_fpu.sv rv_fdiv.sv) \
              $(addprefix $(ROOT)/rtl/p_core/,p_pkg.sv p_fifo2.sv p_cache.sv p_bhash.sv p_bpred.sv p_fetch.sv p_align.sv p_decode.sv \
                p_rename.sv p_iq.sv p_lsu.sv p_muldiv.sv p_fpu.sv p_core.sv)

# Our own tests, named dir-p-*, next to the official ones.
DIRECTED := $(patsubst $(ROOT)/tests/directed/%.S,dir-p-%,$(wildcard $(ROOT)/tests/directed/*.S))

RAND_SEEDS ?= 1:300
RAND_GCC   := -mabi=lp64 -static -mcmodel=medany -nostdlib -nostartfiles \
              -Wl,--no-warn-rwx-segments -I$(TESTS_SRC)/env/p -I$(TESTS_SRC)/isa/macros/scalar \
              -T$(TESTS_SRC)/env/p/link.ld

.PHONY: check tests spike selftest cexp testfloat e_core p_core rand rand_e_core rand_p_core rand_irq_p_core synth_e_core synth_p_core timing_e_core timing_p_core clean
check: spike selftest cexp testfloat e_core p_core rand bench synth_e_core synth_p_core

include $(ROOT)/sim/bench.mk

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
	  -- $(SPIKE) --isa=rv64gc_zicntr_zicclsm {elf}

# The floating-point units alone, against Berkeley TestFloat
FPU_CASES ?= 1000000
$(BUILD)/fpu/Vtb_fpu: $(addprefix $(ROOT)/rtl/shared/,rv_fp_pkg.sv rv_fpu.sv rv_fdiv.sv) $(ROOT)/tests/fpu/tb_fpu.sv $(ROOT)/tests/fpu/fpu_main.cpp
	verilator --cc --exe --build -j $(JOBS) -Wall -Wno-SYNCASYNCNET -O3 -CFLAGS "-O2 -std=c++17" --top-module tb_fpu --Mdir $(@D) $^

testfloat: $(BUILD)/fpu/Vtb_fpu
	python3 $(ROOT)/tests/fpu/run.py $< $(TESTFLOAT) $(JOBS) $(FPU_CASES)

# Every compressed instruction, checked with the GNU tools
$(BUILD)/cexp/Vtb_cexp: $(ROOT)/rtl/shared/rv_cexp.sv $(ROOT)/tests/cexp/tb_cexp.sv
	verilator --binary --timing -Wall -Wno-DECLFILENAME -Wno-STMTDLY --Mdir $(@D) --top-module tb_cexp $^

cexp: $(BUILD)/cexp/Vtb_cexp
	python3 $(ROOT)/tests/cexp/check.py $<

$(BUILD)/selftest/Vtb_top: $(ROOT)/tb/selftest/tb_top.sv $(ROOT)/tb/rv_mem.sv $(ROOT)/tb/sim_main.cpp
	verilator $(VFLAGS) --top-module tb_top --Mdir $(BUILD)/selftest $^

selftest: $(BUILD)/selftest/Vtb_top tests
	python3 $(ROOT)/tb/selftest/run.py $< $(TESTS_OUT)/rv64ui-p-add

$(BUILD)/e_core_%/Vtb_top: $(E_RTL) $(ROOT)/tb/e_core/tb_top.sv $(ROOT)/tb/rv_mem.sv $(ROOT)/tb/sim_main.cpp
	verilator $(VFLAGS) --top-module tb_top $(MEM_$*) --Mdir $(@D) $^

e_core: $(BUILD)/e_core_fast/Vtb_top $(BUILD)/e_core_slow/Vtb_top tests
	for l in fast slow; do python3 $(ROOT)/tools/run_tests.py --name e_core_$$l --list $(E_REQUIRED) \
	  --tests $(TESTS_OUT) --jobs $(JOBS) --out $(BUILD)/results/e_core_$$l.json \
	  -- python3 $(ROOT)/tools/cosim.py $(BUILD)/e_core_$$l/Vtb_top $(SPIKE) '$(E_SPIKE)' {elf} || exit 1; done

$(BUILD)/p_core_%/Vtb_top: $(P_RTL) $(ROOT)/rtl/shared/rv_clint.sv $(ROOT)/tb/p_core/tb_top.sv $(ROOT)/tb/rv_mem.sv $(ROOT)/tb/sim_main.cpp
	verilator $(VFLAGS) --top-module tb_top $(MEM_$*) --Mdir $(@D) $^

p_core: $(BUILD)/p_core_fast/Vtb_top $(BUILD)/p_core_slow/Vtb_top tests
	for l in fast slow; do python3 $(ROOT)/tools/run_tests.py --name p_core_$$l --list $(P_REQUIRED) \
	  --tests $(TESTS_OUT) --jobs $(JOBS) --out $(BUILD)/results/p_core_$$l.json \
	  -- python3 $(ROOT)/tools/cosim.py $(BUILD)/p_core_$$l/Vtb_top $(SPIKE) '$(P_SPIKE)' {elf} || exit 1; \
	  python3 $(ROOT)/tools/run_tests.py --name p_core_$${l}_self --list $(P_SELF) \
	  --tests $(TESTS_OUT) --jobs $(JOBS) --out $(BUILD)/results/p_core_$${l}_self.json \
	  -- $(BUILD)/p_core_$$l/Vtb_top {elf} || exit 1; done

# Each core gets programs that use all the extensions it has.
define RAND_RUN
python3 $(ROOT)/tools/rand_run.py --seeds $(RAND_SEEDS) --out $(BUILD)/rand/$@ --jobs $(JOBS) \
	  --march $(1) --priv $(3) --spike $(SPIKE) --spike-args '$(2)' --gcc-args '$(RAND_GCC)' $^
endef

rand: rand_e_core rand_p_core rand_irq_p_core
rand_e_core: $(BUILD)/e_core_fast/Vtb_top $(BUILD)/e_core_slow/Vtb_top
	$(call RAND_RUN,$(E_ISA),$(E_SPIKE),m)
rand_p_core: $(BUILD)/p_core_fast/Vtb_top $(BUILD)/p_core_slow/Vtb_top
	$(call RAND_RUN,$(P_ISA),$(P_SPIKE),su)
rand_irq_p_core: $(BUILD)/p_core_fast/Vtb_top $(BUILD)/p_core_slow/Vtb_top
	$(call RAND_RUN,$(P_ISA),$(P_SPIKE),irq)

$(BUILD)/synth/e_core.v: $(E_RTL)
	@mkdir -p $(@D)
	$(SV2V) $^ > $@.tmp && mv $@.tmp $@

synth_e_core: $(BUILD)/synth/e_core.v
	yosys -q -l $(BUILD)/synth/e_core.log -p 'read_verilog $<; hierarchy -check -top e_core; script $(ROOT)/sim/synth.ys'
	@grep -E 'number of cells|Number of cells' $(BUILD)/synth/e_core.log | tail -1

$(BUILD)/synth/p_core.v: $(P_RTL)
	@mkdir -p $(@D)
	$(SV2V) $^ > $@.tmp && mv $@.tmp $@

# The RAMs stay black boxes; in a chip they are macros, not gates.
synth_p_core: $(BUILD)/synth/p_core.v
	yosys -q -l $(BUILD)/synth/p_core.log -p 'read_verilog $<; hierarchy -check -top p_core; blackbox *rv_ram*; script $(ROOT)/sim/synth.ys'
	@grep -E 'umber of cells' $(BUILD)/synth/p_core.log | tail -1

# Delay of the logic between registers, without the registers themselves, wires
# and RAMs. abc optimizes for speed only: its area scripts make paths longer.
TIMING_YS = read_verilog $<; hierarchy -check -top $*; $(if $(filter p_core,$*),blackbox *rv_ram*;) \
            synth -flatten -run begin:abc; dfflibmap -liberty $(LIBERTY); \
            abc -liberty $(LIBERTY) -script $(ROOT)/sim/timing.abc; opt_clean; stat -liberty $(LIBERTY)
timing_e_core timing_p_core: timing_%: $(BUILD)/synth/%.v
	yosys -q -l $(BUILD)/synth/$*_timing.log -p '$(TIMING_YS)'
	@grep -o 'Delay = *[0-9.]* ps' $(BUILD)/synth/$*_timing.log | tail -1
	@grep -h 'Chip area\|Start-point' $(BUILD)/synth/$*_timing.log | tail -2

clean:
	rm -rf $(TESTS_OUT) $(BUILD)/tests.list $(BUILD)/results $(BUILD)/selftest $(BUILD)/cexp $(BUILD)/fpu $(BUILD)/e_core_* $(BUILD)/p_core_* $(BUILD)/rand $(BUILD)/synth
