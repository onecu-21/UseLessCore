# Benchmarks from riscv-tests, and CoreMark. Included by the Makefile.
#
# Each program is built for the ISA of each core, in two kinds: `cosim` runs
# without output and is compared with Spike instruction by instruction, `run`
# measures. Measurements use two memories, a fast one and one that is as far
# away as real ones. The matrix program (mm) reads the counters itself and can
# only be measured; it checks its result.
BENCH_SRC  := $(TESTS_SRC)/benchmarks
COREMARK   := $(ROOT)/third_party/coremark
BENCH_OUT  := $(BUILD)/bench
BENCH_INT  := dhrystone median memcpy multiply qsort rsort towers vvadd
BENCH_FP   := mm spmv
BENCH_e_core := $(BENCH_INT) coremark
BENCH_p_core := $(BENCH_INT) $(BENCH_FP) coremark
BENCH_ELF  := $(foreach k,run cosim,$(foreach c,e_core p_core,$(addprefix $(BENCH_OUT)/$(k)/$(c)/,$(BENCH_$(c)))))

BENCH_ARCH_e_core := -march=$(E_ISA) -mabi=lp64
BENCH_ARCH_p_core := -march=$(P_ISA) -mabi=lp64d
BENCH_KIND_run    := -DITERATIONS=10
# TIME makes Dhrystone call time() instead of reading the cycle counter.
BENCH_KIND_cosim  := -DITERATIONS=1 -DCOSIM -DTIME
# Code is aligned to the 8-byte blocks that both cores fetch. Without this the
# speed of short loops depends on where the linker happens to put them.
BENCH_GCC  := riscv64-unknown-elf-gcc -static -mcmodel=medany -std=gnu99 -O2 -ffast-math -fno-common -fno-builtin \
              -fno-tree-loop-distribute-patterns -Wno-implicit-int -Wno-implicit-function-declaration \
              -falign-functions=8 -falign-loops=8 -DPREALLOCATE=1 -nostdlib -nostartfiles -isystem $(PICOLIBC) -I$(TESTS_SRC)/env \
              -I$(BENCH_SRC)/common -T$(BENCH_SRC)/common/test.ld -Wl,--no-warn-rwx-segments
BENCH_LIB  := $(ROOT)/tests/bench/bench.c $(BENCH_SRC)/common/crt.S
# The stem of build/bench/KIND/CORE/PROGRAM is KIND/CORE.
bench_flags = $(BENCH_KIND_$(word 1,$(subst /, ,$*))) $(BENCH_ARCH_$(word 2,$(subst /, ,$*)))

$(BENCH_OUT)/%/coremark: $(BENCH_LIB) $(wildcard $(ROOT)/tests/bench/coremark/*) $(wildcard $(COREMARK)/core_*.c)
	@mkdir -p $(@D)
	$(BENCH_GCC) $(bench_flags) -I$(ROOT)/tests/bench/coremark -I$(COREMARK) $(wildcard $(COREMARK)/core_*.c) \
	  $(ROOT)/tests/bench/coremark/core_portme.c $(BENCH_LIB) -lgcc -o $@

define BENCH_RULE
$(BENCH_OUT)/%/$(1): $(BENCH_LIB) $(wildcard $(BENCH_SRC)/$(1)/*)
	@mkdir -p $$(@D)
	$$(BENCH_GCC) $$(bench_flags) -I$(BENCH_SRC)/$(1) $(wildcard $(BENCH_SRC)/$(1)/*.c) $(BENCH_LIB) -lgcc -o $$@
endef
$(foreach b,$(BENCH_INT) $(BENCH_FP),$(eval $(call BENCH_RULE,$(b))))

.PHONY: bench bench_programs bench_cosim bench_run
bench: bench_cosim bench_run
bench_programs: $(BENCH_ELF)

define BENCH_COSIM
printf '%s\n' $(filter-out mm,$(BENCH_$(1))) > $(BENCH_OUT)/$(1).list
python3 $(ROOT)/tools/run_tests.py --name bench_$(1) --list $(BENCH_OUT)/$(1).list \
  --tests $(BENCH_OUT)/cosim/$(1) --jobs $(JOBS) --timeout 120 --out $(BUILD)/results/bench_$(1).json \
  -- python3 $(ROOT)/tools/cosim.py $(BUILD)/$(1)_fast/Vtb_top $(SPIKE) '$(2)' {elf} +max-cycles=20000000
endef
bench_cosim: $(BUILD)/e_core_fast/Vtb_top $(BUILD)/p_core_fast/Vtb_top
	$(MAKE) -s -j$(JOBS) bench_programs
	$(call BENCH_COSIM,e_core,$(E_SPIKE))
	$(call BENCH_COSIM,p_core,$(P_SPIKE))

BENCH_SIMS := $(foreach c,e_core p_core,$(foreach m,fast far,$(c)_$(m)))
bench_run: $(foreach s,$(BENCH_SIMS),$(BUILD)/$(s)/Vtb_top)
	$(MAKE) -s -j$(JOBS) bench_programs
	python3 $(ROOT)/tools/bench.py $(BUILD)/results/bench.json $(JOBS) \
	  $(foreach c,e_core p_core,$(foreach m,fast far,$(c)_$(m)=$(BUILD)/$(c)_$(m)/Vtb_top=$(BENCH_OUT)/run/$(c)))
