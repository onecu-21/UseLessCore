# The GPU. Included by the Makefile.
#
#   make -C sim gpu            all of its tests: kernels and random programs, each
#                              compared with a model step by step
#   make -C sim gpu_vs_cpu     the speed of the same kernels on the two CPU cores
#   make -C sim synth_gpu timing_gpu   as for the cores
GPU_RTL   := $(addprefix $(ROOT)/rtl/,shared/rv_ram.sv shared/rv_cache.sv shared/rv_mem_arb.sv \
               $(addprefix gpu/,g_pkg.sv g_decode.sv g_lane.sv g_pipe.sv g_div.sv g_lsu.sv g_ve.sv g_arb.sv g_core.sv g_top.sv))
SOFTFLOAT ?= $(HOME)/rv64-tools/src/berkeley-softfloat-3
GPU_T     := $(ROOT)/tests/gpu
GPU_OUT   := $(BUILD)/gpu
# Sizes and memories. The small one has less than one warp for every stage.
GPU_fast  := -GMEM_LATENCY=1
GPU_far   := -GMEM_LATENCY=40
GPU_slow  := -GMEM_LATENCY=5 -GMEM_STALL=1 -GDCACHE_WAYS=2
GPU_small := -GENGINES=2 -GWARPS=2 -GLANES=2 -GMEM_LATENCY=3 -GMEM_STALL=1
GPU_wide  := -GENGINES=1 -GWARPS=4 -GLANES=16 -GMEM_LATENCY=5
GPU_SIMS  := fast far slow small wide
GPU_SEEDS ?= 1:300

GPU_ASM   := $(ROOT)/tools/gpu/gasm.py
GPU_KERNELS := $(filter-out gpu,$(basename $(notdir $(wildcard $(GPU_T)/kernels/*.s))))
# These exist in C too.
GPU_HOST  := $(basename $(notdir $(wildcard $(GPU_T)/kernels/*.c)))

$(GPU_KERNELS:%=$(GPU_OUT)/bin/%.gbin): $(GPU_OUT)/bin/%.gbin: $(GPU_T)/kernels/%.s $(GPU_T)/kernels/gpu.s $(GPU_ASM)
	@mkdir -p $(@D)
	python3 $(GPU_ASM) $< -o $@

$(GPU_HOST:%=$(GPU_OUT)/want/%): $(GPU_OUT)/want/%: $(GPU_T)/kernels/%.c $(GPU_T)/kernels/gpu.h $(GPU_T)/host.c
	@mkdir -p $(@D) $(GPU_OUT)/native
	gcc -O2 -ffp-contract=off -DNATIVE -I$(GPU_T)/kernels $(GPU_T)/host.c $< -lm -o $(GPU_OUT)/native/$*
	$(GPU_OUT)/native/$* > $@.tmp && mv $@.tmp $@

$(GPU_SIMS:%=$(GPU_OUT)/%/Vtb_gpu): $(GPU_OUT)/%/Vtb_gpu: $(GPU_RTL) $(ROOT)/tb/rv_mem.sv $(GPU_T)/tb_gpu.sv $(GPU_T)/gpu_main.cpp
	@mkdir -p $(@D)
	verilator $(VFLAGS) -CFLAGS -I$(SOFTFLOAT)/source/include -LDFLAGS $(SOFTFLOAT)/build/Linux-x86_64-GCC/softfloat.a --top-module tb_gpu $(GPU_$*) --Mdir $(@D) $^

.PHONY: gpu gpu_testfloat gpu_kernels gpu_rand gpu_shaders gpu_vs_cpu
gpu: gpu_testfloat gpu_kernels gpu_rand gpu_shaders
gpu_kernels: $(GPU_SIMS:%=$(GPU_OUT)/%/Vtb_gpu) $(GPU_KERNELS:%=$(GPU_OUT)/bin/%.gbin) $(GPU_HOST:%=$(GPU_OUT)/want/%)
	python3 $(GPU_T)/run.py --jobs $(JOBS) --sims '$(GPU_SIMS)' --dir $(GPU_OUT) --programs '$(GPU_KERNELS)'
gpu_rand: $(GPU_SIMS:%=$(GPU_OUT)/%/Vtb_gpu)
	python3 $(GPU_T)/run.py --jobs $(JOBS) --sims '$(GPU_SIMS)' --dir $(GPU_OUT) --seeds $(GPU_SEEDS)

# The shader compiler; needs glslangValidator and spirv-opt. The random shaders run on
# two configurations: the hardware has random tests of its own.
SHADER_SEEDS ?= 1:300
gpu_shaders: $(GPU_SIMS:%=$(GPU_OUT)/%/Vtb_gpu) $(GPU_HOST:%=$(GPU_OUT)/want/%)
	for t in stages misc math kernels; do python3 $(GPU_T)/shaders.py $$t --jobs $(JOBS) --sims '$(GPU_SIMS)' --dir $(GPU_OUT) || exit 1; done
	python3 $(GPU_T)/shaders.py random --jobs $(JOBS) --sims 'fast small' --dir $(GPU_OUT) --seeds $(SHADER_SEEDS)

$(GPU_HOST:%=$(GPU_OUT)/host/%): $(GPU_OUT)/host/%: $(GPU_T)/kernels/%.c $(GPU_T)/kernels/gpu.h $(GPU_T)/host.c $(BENCH_LIB)
	@mkdir -p $(@D)
	$(BENCH_GCC) -I$(GPU_T)/kernels $(GPU_T)/host.c $< $(BENCH_LIB) -lgcc -o $@
gpu_vs_cpu: $(CORES:%=$(BUILD)/%_fast/Vtb_top) $(GPU_HOST:%=$(GPU_OUT)/host/%)
	@for k in $(GPU_HOST); do for c in $(CORES); do echo "$$c $$k"; done; done | xargs -P $(JOBS) -L1 sh -c \
	  'echo "$$0 $$1 $$($(BUILD)/$$0_fast/Vtb_top $(GPU_OUT)/host/$$1 +max-cycles=400000000 2>&1 | tr "\n" " ")"' | sort

# The floating-point units alone, against Berkeley TestFloat
$(GPU_OUT)/fpu/Vtb_gfpu: $(addprefix $(ROOT)/rtl/,shared/rv_ram.sv gpu/g_pkg.sv gpu/g_decode.sv gpu/g_lane.sv gpu/g_pipe.sv gpu/g_div.sv) $(GPU_T)/fpu/tb_gfpu.sv $(GPU_T)/fpu/gfpu_main.cpp
	@mkdir -p $(@D)
	verilator $(VFLAGS) --top-module tb_gfpu --Mdir $(@D) $^
gpu_testfloat: $(GPU_OUT)/fpu/Vtb_gfpu
	python3 $(ROOT)/tests/fpu/run.py $< $(TESTFLOAT) $(JOBS) $(FPU_CASES) gpu
