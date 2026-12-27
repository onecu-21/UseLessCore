# Build and run everything from here:
#   make -C sim tests       build the official riscv-tests programs
#   make -C sim spike       run them on Spike (checks tools, tests and runner)
#   make -C sim selftest    check the Verilator harness against a dummy DUT
#   make -C sim check       all of the above
ROOT      := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/..)
BUILD     := $(ROOT)/build
TESTS_SRC := $(ROOT)/third_party/riscv-tests
TESTS_OUT := $(BUILD)/tests
PICOLIBC  ?= /usr/lib/picolibc/riscv64-unknown-elf/include
SPIKE     ?= $(HOME)/rv64-tools/spike/bin/spike
JOBS      ?= 8

# The v tests need C library headers only; nothing from picolibc is linked.
TEST_GCC_OPTS := -static -mcmodel=medany -fvisibility=hidden -nostdlib -nostartfiles -isystem $(PICOLIBC)

VFLAGS := --cc --exe --build -j $(JOBS) --assert -Wall --timing -O3 -CFLAGS "-O2 -std=c++17"

.PHONY: check tests spike selftest clean
check: spike selftest

$(BUILD)/tests.list: $(ROOT)/tools/list_tests.py $(wildcard $(TESTS_SRC)/isa/rv64*/Makefrag)
	@mkdir -p $(BUILD)
	python3 $< $(TESTS_SRC)/isa > $@.tmp && mv $@.tmp $@

tests: $(BUILD)/tests.list
	@mkdir -p $(TESTS_OUT)
	$(MAKE) -s -j$(JOBS) -C $(TESTS_OUT) -f $(TESTS_SRC)/isa/Makefile \
	  src_dir=$(TESTS_SRC)/isa XLEN=64 RISCV_GCC_OPTS='$(TEST_GCC_OPTS)' $$(cat $<)
	@echo "built $$(wc -w < $<) tests"

spike: tests
	python3 $(ROOT)/tools/run_tests.py --name spike --list $(BUILD)/tests.list \
	  --tests $(TESTS_OUT) --jobs $(JOBS) --out $(BUILD)/results/spike.json \
	  -- $(SPIKE) --isa=rv64gc_zicntr_zicclsm {elf}

$(BUILD)/selftest/Vtb_top: $(ROOT)/tb/selftest/tb_top.sv $(ROOT)/tb/rv_mem.sv $(ROOT)/tb/sim_main.cpp
	verilator $(VFLAGS) --top-module tb_top --Mdir $(BUILD)/selftest $^

selftest: $(BUILD)/selftest/Vtb_top tests
	python3 $(ROOT)/tb/selftest/run.py $< $(TESTS_OUT)/rv64ui-p-add

clean:
	rm -rf $(TESTS_OUT) $(BUILD)/tests.list $(BUILD)/results $(BUILD)/selftest
