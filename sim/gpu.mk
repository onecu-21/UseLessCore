# The GPU. Included by the Makefile.
#
#   make -C sim gpu            all of its tests: the riscv-tests, kernels in C and random
#                              programs, each compared with a model step by step
#   make -C sim gpu_vs_cpu     the speed of the same kernels on the two CPU cores
#   make -C sim synth_gpu timing_gpu   as for the cores
GPU_RTL   := $(addprefix $(ROOT)/rtl/,shared/rv_ram.sv shared/rv_cache.sv shared/rv_mem_arb.sv \
               $(addprefix gpu/,g_pkg.sv g_decode.sv g_lane.sv g_div.sv g_fpu.sv g_f2x.sv g_lsu.sv g_core.sv g_top.sv))
SOFTFLOAT ?= $(HOME)/rv64-tools/src/berkeley-softfloat-3
GPU_T     := $(ROOT)/tests/gpu
GPU_OUT   := $(BUILD)/gpu
# Sizes and memories. The small one has less than one warp for every stage.
GPU_fast  := -GMEM_LATENCY=1
GPU_far   := -GMEM_LATENCY=40
GPU_slow  := -GMEM_LATENCY=5 -GMEM_STALL=1 -GDCACHE_WAYS=2
GPU_small := -GWARPS=2 -GLANES=2 -GMEM_LATENCY=3 -GMEM_STALL=1
GPU_wide  := -GWARPS=4 -GLANES=16 -GMEM_LATENCY=5
GPU_SIMS  := fast far slow small wide
GPU_SEEDS ?= 1:300

GPU_GCC   := riscv64-unknown-elf-gcc -march=rv32imf_zicsr -mabi=ilp32f -mcmodel=medany -static -nostdlib -nostartfiles -O2 \
             -ffreestanding -Wall -T$(GPU_T)/link.ld -Wl,--no-warn-rwx-segments $(GPU_T)/crt.S
GPU_KERNELS := $(basename $(notdir $(wildcard $(GPU_T)/kernels/*.c)))
# Without fence_i and ma_data: the GPU has no instructions that change code, and
# an access that is not aligned is a fault.
GPU_UI1   := sb sh sw st_ld ld_st
GPU_UI    := simple add addi and andi auipc beq bge bgeu blt bltu bne fence jal jalr lb lbu lh lhu lw lui or ori sll slli slt slti \
             sltiu sltu sra srai srl srli sub xor xori
GPU_UM    := div divu mul mulh mulhsu mulhu rem remu
# Without move, which tests fcsr. The others check the exception flags too; the GPU
# has none, so these two lines are taken out of the macros.
GPU_UF    := fadd fclass fcmp fcvt fcvt_w fdiv fmadd fmin recoding ldst
GPU_ISA   := $(addprefix rv32ui-,$(GPU_UI1) $(GPU_UI)) $(addprefix rv32um-,$(GPU_UM)) $(addprefix rv32uf-,$(GPU_UF))
GPU_ELFS  := $(addprefix $(GPU_OUT)/elf/,$(GPU_ISA) $(GPU_KERNELS))

$(GPU_OUT)/env/test_macros.h: $(TESTS_SRC)/isa/macros/scalar/test_macros.h
	@mkdir -p $(@D)
	sed 's/^ *fsflags .*\\$$/  \\/; s/^ *bne a1, a2, fail; *\\$$/  \\/' $< > $@

$(GPU_OUT)/elf/rv32%: $(GPU_OUT)/env/test_macros.h $(GPU_T)/env/riscv_test.h $(GPU_T)/crt.S $(GPU_T)/link.ld
	@mkdir -p $(@D)
	$(GPU_GCC) -DTHREADS=$(if $(filter $(GPU_UI1:%=ui-%) uf-ldst,$*),1,100) -I$(GPU_T)/env -I$(GPU_OUT)/env \
	  $(TESTS_SRC)/isa/rv32$(firstword $(subst -, ,$*))/$(lastword $(subst -, ,$*)).S -o $@

$(GPU_KERNELS:%=$(GPU_OUT)/elf/%): $(GPU_OUT)/elf/%: $(GPU_T)/kernels/%.c $(GPU_T)/kernels/gpu.h $(GPU_T)/crt.S $(GPU_T)/link.ld
	@mkdir -p $(@D)
	$(GPU_GCC) -isystem $(PICOLIBC) $< -lgcc -o $@

$(GPU_SIMS:%=$(GPU_OUT)/%/Vtb_gpu): $(GPU_OUT)/%/Vtb_gpu: $(GPU_RTL) $(ROOT)/tb/rv_mem.sv $(GPU_T)/tb_gpu.sv $(GPU_T)/gpu_main.cpp
	@mkdir -p $(@D)
	verilator $(VFLAGS) -CFLAGS -I$(SOFTFLOAT)/source/include -LDFLAGS $(SOFTFLOAT)/build/Linux-x86_64-GCC/softfloat.a --top-module tb_gpu $(GPU_$*) --Mdir $(@D) $^

.PHONY: gpu gpu_testfloat gpu_isa gpu_kernels gpu_rand gpu_vs_cpu
gpu: gpu_testfloat gpu_isa gpu_kernels gpu_rand
gpu_isa gpu_kernels: gpu_%: $(GPU_SIMS:%=$(GPU_OUT)/%/Vtb_gpu) $(GPU_ELFS)
	python3 $(GPU_T)/run.py --jobs $(JOBS) --sims '$(GPU_SIMS)' --dir $(GPU_OUT) \
	  --programs '$(if $(filter gpu_isa,$@),$(GPU_ISA),$(GPU_KERNELS))'
gpu_rand: $(GPU_SIMS:%=$(GPU_OUT)/%/Vtb_gpu)
	python3 $(GPU_T)/run.py --jobs $(JOBS) --sims '$(GPU_SIMS)' --dir $(GPU_OUT) --seeds $(GPU_SEEDS) --gcc '$(GPU_GCC)'

# hostdata needs a host that writes while the program runs.
GPU_HOST := $(filter-out hostdata,$(GPU_KERNELS))
$(GPU_HOST:%=$(GPU_OUT)/host/%): $(GPU_OUT)/host/%: $(GPU_T)/kernels/%.c $(GPU_T)/kernels/gpu.h $(GPU_T)/host.c $(BENCH_LIB)
	@mkdir -p $(@D)
	$(BENCH_GCC) -I$(GPU_T)/kernels $(GPU_T)/host.c $< $(BENCH_LIB) -lgcc -o $@
gpu_vs_cpu: $(CORES:%=$(BUILD)/%_fast/Vtb_top) $(GPU_HOST:%=$(GPU_OUT)/host/%)
	@for k in $(GPU_HOST); do for c in $(CORES); do echo "$$c $$k"; done; done | xargs -P $(JOBS) -L1 sh -c \
	  'echo "$$0 $$1 $$($(BUILD)/$$0_fast/Vtb_top $(GPU_OUT)/host/$$1 +max-cycles=400000000 2>&1 | tr "\n" " ")"' | sort

# The floating-point units alone, against Berkeley TestFloat
$(GPU_OUT)/fpu/Vtb_gfpu: $(addprefix $(ROOT)/rtl/,shared/rv_ram.sv gpu/g_pkg.sv gpu/g_fpu.sv gpu/g_f2x.sv gpu/g_div.sv) $(GPU_T)/fpu/tb_gfpu.sv $(GPU_T)/fpu/gfpu_main.cpp
	@mkdir -p $(@D)
	verilator $(VFLAGS) --top-module tb_gfpu --Mdir $(@D) $^
gpu_testfloat: $(GPU_OUT)/fpu/Vtb_gfpu
	python3 $(ROOT)/tests/fpu/run.py $< $(TESTFLOAT) $(JOBS) $(FPU_CASES) single
