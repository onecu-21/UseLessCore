# Benchmarks from riscv-tests, CoreMark, and our own bigdata and hugedata, which
# miss the L1 and the L2 all the time. Included by the Makefile.
#
# Each program is built in two kinds: `cosim` runs without output and is
# compared with Spike instruction by instruction, `run` measures. Measurements
# use a fast memory, one that is further away, and a far one behind L2 and L3. The
# matrix program (mm) reads the counters itself and can only be measured; it
# checks its result.
BENCH_SRC  := $(TESTS_SRC)/benchmarks
COREMARK   := $(ROOT)/third_party/coremark
BENCH_OUT  := $(BUILD)/bench
BENCH_TESTS := dhrystone median memcpy mm multiply qsort rsort spmv towers vvadd
BENCHES    := $(BENCH_TESTS) coremark bigdata hugedata
BENCH_ELF  := $(foreach k,run cosim,$(addprefix $(BENCH_OUT)/$(k)/,$(BENCHES)))

BENCH_KIND_run    := -DITERATIONS=10
# TIME makes Dhrystone call time() instead of reading the cycle counter.
BENCH_KIND_cosim  := -DITERATIONS=1 -DCOSIM -DTIME
# Code is aligned to the 8-byte blocks that both cores fetch. Without this the
# speed of short loops depends on where the linker happens to put them.
BENCH_GCC  := riscv64-unknown-elf-gcc -march=$(ISA) -mabi=lp64d -static -mcmodel=medany -std=gnu99 -O2 -ffast-math -fno-common -fno-builtin \
              -fno-tree-loop-distribute-patterns -Wno-implicit-int -Wno-implicit-function-declaration \
              -falign-functions=8 -falign-loops=8 -DPREALLOCATE=1 -nostdlib -nostartfiles -isystem $(PICOLIBC) -I$(TESTS_SRC)/env \
              -I$(BENCH_SRC)/common -T$(BENCH_SRC)/common/test.ld -Wl,--no-warn-rwx-segments
BENCH_LIB  := $(ROOT)/tests/bench/bench.c $(BENCH_SRC)/common/crt.S

$(BENCH_OUT)/%/coremark: $(BENCH_LIB) $(wildcard $(ROOT)/tests/bench/coremark/*) $(wildcard $(COREMARK)/core_*.c)
	@mkdir -p $(@D)
	$(BENCH_GCC) $(BENCH_KIND_$*) -I$(ROOT)/tests/bench/coremark -I$(COREMARK) $(wildcard $(COREMARK)/core_*.c) \
	  $(ROOT)/tests/bench/coremark/core_portme.c $(BENCH_LIB) -lgcc -o $@

$(BENCH_OUT)/%/bigdata: $(BENCH_LIB) $(ROOT)/tests/bench/bigdata/bigdata.c
	@mkdir -p $(@D)
	$(BENCH_GCC) $(BENCH_KIND_$*) $(ROOT)/tests/bench/bigdata/bigdata.c $(BENCH_LIB) -lgcc -o $@

$(BENCH_OUT)/%/hugedata: $(BENCH_LIB) $(ROOT)/tests/bench/bigdata/bigdata.c
	@mkdir -p $(@D)
	$(BENCH_GCC) $(BENCH_KIND_$*) -DKIB=1024 $(ROOT)/tests/bench/bigdata/bigdata.c $(BENCH_LIB) -lgcc -o $@

define BENCH_RULE
$(BENCH_OUT)/%/$(1): $(BENCH_LIB) $(wildcard $(BENCH_SRC)/$(1)/*)
	@mkdir -p $$(@D)
	$$(BENCH_GCC) $$(BENCH_KIND_$$*) -I$(BENCH_SRC)/$(1) $(wildcard $(BENCH_SRC)/$(1)/*.c) $(BENCH_LIB) -lgcc -o $$@
endef
$(foreach b,$(BENCH_TESTS),$(eval $(call BENCH_RULE,$(b))))

.PHONY: bench bench_levels bench_programs bench_cosim bench_run
bench: bench_cosim bench_run
bench_programs: $(BENCH_ELF)

define BENCH_COSIM
printf '%s\n' $(filter-out mm,$(BENCHES)) > $(BENCH_OUT)/$(1).list
python3 $(ROOT)/tools/run_tests.py --name bench_$(1) --list $(BENCH_OUT)/$(1).list \
  --tests $(BENCH_OUT)/cosim --jobs $(JOBS) --timeout 120 --out $(BUILD)/results/bench_$(1).json \
  -- python3 $(ROOT)/tools/cosim.py $(BUILD)/$(1)_fast/Vtb_top $(SPIKE) '$(SPIKE_ARGS)' {elf} +max-cycles=20000000
endef
bench_cosim: $(BUILD)/e_core_fast/Vtb_top $(BUILD)/p_core_fast/Vtb_top
	$(MAKE) -s -j$(JOBS) bench_programs
	$(call BENCH_COSIM,e_core)
	$(call BENCH_COSIM,p_core)

BENCH_SIMS := $(foreach c,$(CORES),$(foreach m,fast far soc,$(c)_$(m)))
bench_run: $(foreach s,$(BENCH_SIMS),$(BUILD)/$(s)/Vtb_top)
	$(MAKE) -s -j$(JOBS) bench_programs
	python3 $(ROOT)/tools/bench.py $(BUILD)/results/bench.json $(JOBS) \
	  $(foreach s,$(BENCH_SIMS),$(s)=$(BUILD)/$(s)/Vtb_top=$(BENCH_OUT)/run)

LEVEL_SIMS := $(foreach m,none l2 soc,p_core_$(m))
bench_levels: $(foreach s,$(LEVEL_SIMS),$(BUILD)/$(s)/Vtb_top)
	$(MAKE) -s -j$(JOBS) bench_programs
	python3 $(ROOT)/tools/bench.py $(BUILD)/results/bench_levels.json $(JOBS) \
	  $(foreach s,$(LEVEL_SIMS),$(s)=$(BUILD)/$(s)/Vtb_top=$(BENCH_OUT)/run)
