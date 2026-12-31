# UseLessCore

SystemVerilog로 처음부터 만드는 64비트 RISC-V 코어 두 개: 고성능 P-core와 저전력 E-core. 전용 명령어 집합을 쓰는 GPU, 그리고 P-core 2개, E-core 4개, GPU 코어 8개를 한 메모리로 묶은 SoC S1 Henosis.

| 부분 | 지금 세대 | 이름 |
|---|---|---|
| P-core | P22 | Kateros |
| E-core | E7 | Oxys |
| GPU | G3 | Noyce |
| SoC | S1-5 | Henosis |

- 설계 계획: [docs/spec_plan.md](docs/spec_plan.md)
- GPU 설계: [docs/gpu.md](docs/gpu.md), 명령어 집합: [docs/gpu_isa.md](docs/gpu_isa.md), 셰이더 컴파일러: [docs/gpu_compiler.md](docs/gpu_compiler.md)
- SoC(S1 Henosis) 설계: [docs/soc.md](docs/soc.md)
- 구현 현황: [docs/status.md](docs/status.md) (`docs/status.json`에서 생성)

## 받기

```sh
git submodule update --init --recursive
```

`third_party/riscv-tests`는 공식 저장소 <https://github.com/riscv-software-src/riscv-tests>의, `third_party/coremark`는 <https://github.com/eembc/coremark>의 고정된 커밋이다.

## 도구 설치 (Ubuntu 26.04)

```sh
sudo apt-get install make g++ autoconf ccache verilator yosys device-tree-compiler \
  gcc-riscv64-unknown-elf binutils-riscv64-unknown-elf picolibc-riscv64-unknown-elf \
  glslang-tools spirv-tools

# 기준 모델 Spike. 확인한 버전: 7d673bdd2582a39e39d128167c80d0e068124f5d
git clone https://github.com/riscv-software-src/riscv-isa-sim ~/rv64-tools/riscv-isa-sim
cd ~/rv64-tools/riscv-isa-sim
git checkout 7d673bdd2582a39e39d128167c80d0e068124f5d
git submodule update --init --recursive
git apply <이 저장소>/tools/spike-*.patch   # 비교에 필요. 이유는 설계 계획 7장
mkdir ../build-spike && cd ../build-spike
../riscv-isa-sim/configure --prefix=$HOME/rv64-tools/spike && make -j8 && make install
```

`picolibc`는 `-v-` 테스트가 쓰는 C 헤더 때문에 필요하다. 라이브러리는 링크하지 않는다.

부동소수점 검사(`make -C sim testfloat`)에는 Berkeley TestFloat가 필요하다.

```sh
mkdir -p ~/rv64-tools/src && cd ~/rv64-tools/src
git clone https://github.com/ucb-bar/berkeley-softfloat-3.git && git -C berkeley-softfloat-3 checkout c7108fe3ed4138751b141840b1cc359af0f1d445
git clone https://github.com/ucb-bar/berkeley-testfloat-3.git && git -C berkeley-testfloat-3 checkout 5dc488743ce3a2a39eb405a061e6b3696a945ac8
make -C berkeley-softfloat-3/build/Linux-x86_64-GCC SPECIALIZE_TYPE=RISCV
make -C berkeley-testfloat-3/build/Linux-x86_64-GCC testfloat_gen SPECIALIZE_TYPE=RISCV
```

합성 확인에는 `sv2v`도 필요하다. Ubuntu의 Yosys가 읽지 못하는 SystemVerilog 문법을 Verilog로 바꿔 준다. [sv2v 릴리스](https://github.com/zachjs/sv2v/releases)의 `sv2v-Linux.zip`(확인한 버전: v0.0.13)에서 `sv2v`를 꺼내 `~/rv64-tools/bin/sv2v`에 둔다.

내 컴퓨터에서 돌리지 않아도 된다. `main`에서 RTL이 바뀌면 GitHub Actions(`.github/workflows/synth.yml`)가 두 코어와 L2, L3의 합성과 타이밍 추정을 같은 버전의 도구로 실행한다. 바뀌지 않은 부분은 다시 합성하지 않고 전의 결과를 쓴다. 결과는 [Actions](https://github.com/onecu-21/UseLessCore/actions/workflows/synth.yml)에 남긴다.

타이밍 추정에는 표준 셀 라이브러리가 필요하다. [OpenROAD-flow-scripts](https://github.com/The-OpenROAD-Project/OpenROAD-flow-scripts)의 `flow/platforms/nangate45/lib/NangateOpenCellLibrary_typical.lib`를 `~/rv64-tools/lib/nangate45.lib`에 둔다.

## 테스트
```sh
make -C sim check      # 아래를 모두 실행
make -C sim spike      # 공식 테스트 246개를 Spike에서 실행
make -C sim selftest   # Verilator 하네스 자체 검사 (CPU 없음)
make -C sim cexp       # 압축 명령 전부를 펼쳐서 GNU 어셈블러와 비교
make -C sim ucache     # L2, L3 캐시에 무작위 접근
make -C sim l2         # SoC에서 여러 코어가 나눠 쓰는 L2에 무작위 접근
make -C sim testfloat  # 부동소수점 연산기를 TestFloat와 비교
make -C sim e_core     # E-core 필수 테스트. 명령마다 Spike와 비교
make -C sim p_core     # P-core 필수 테스트. 명령마다 Spike와 비교
make -C sim rand       # 랜덤 프로그램을 두 코어에서 실행하고 Spike와 비교
make -C sim soc        # P-core 2개와 E-core 4개: 메모리 순서, 잠금과 큐, 필수 테스트, 부트 ROM과 장치, GPU에 일 시키기, 지연 측정
make -C sim linux_qemu linux_ee linux  # Linux 부팅. `check`에는 들어 있지 않다 (sim/linux.mk)
make -C sim gpu        # GPU: TestFloat, 커널, 랜덤 프로그램과 셰이더를 기준 모델과 비교
make -C sim bench      # 벤치마크를 Spike와 비교하고 IPC를 측정
make -C sim synth_e_core synth_p_core  # 합성 확인 (Yosys). P-core는 약 17분
make -C sim timing_e_core timing_p_core  # 가장 느린 경로 추정. `check`에는 들어 있지 않다
```

필수 테스트 목록은 `tb/required.list`이고 두 코어가 같이 쓴다. `dir-p-*`는 `tests/directed/`에 직접 만든 테스트다. 모든 코어 테스트는 빠른 메모리(fast)와, 느리고 무작위로 멈추는 메모리(slow)에서 각각 실행한다.

여러 코어의 무작위 테스트는 `make -C sim soc_rand SOC_SEEDS=시드:개수`로 따로 돌린다. 메모리 모델에 맞지 않는 실행이 나오면 서로 모순되는 접근들을 출력하고, 프로그램과 기록은 `build/soc_rand/` 아래에 남는다.

랜덤 테스트가 실패하면 시드가 출력된다. `make -C sim rand_p_core RAND_SEEDS=시드:1`(또는 `rand_irq_p_core`, `rand_e_core`, `rand_irq_e_core`)로 다시 실행할 수 있고, 프로그램은 `build/rand/` 아래에 남는다.

## 현황 페이지

```sh
python3 tools/status/build_site.py   # docs/status.md와 build/site/index.html 생성
tools/status/serve.sh                # http://127.0.0.1:8064, 터널이 설정돼 있으면 함께 실행
```

웹 서버는 `build/site`만 공개한다. 저장소 파일은 공개되지 않는다.

## 라이선스

소스는 공개하지만 오픈소스는 아니다(source-available). Copyright (c) 2026 Jiho Kim, [PolyForm Strict License 1.0.0](LICENSE.md): 비상업 목적으로 읽고 실행할 수 있다. 상업적 사용, 수정, 재배포는 허용하지 않는다. 다른 조건이 필요하면 저작권자에게 문의한다.

This project is source-available, not open source. You may read and run it for noncommercial purposes under the [PolyForm Strict License 1.0.0](LICENSE.md). Commercial use, changes and redistribution are not permitted.

다음은 이 라이선스의 대상이 아니다.

- `third_party/`의 서브모듈: riscv-tests와 CoreMark. 각자의 라이선스를 따른다. 이 저장소에는 링크만 있다.
- `tools/spike-*.patch`: Spike(riscv-isa-sim)의 수정본이므로 Spike의 BSD 3-Clause 라이선스를 따른다.

COREMARK는 EEMBC의 상표다. 이 저장소의 CoreMark 수치는 시뮬레이션에서 잰 반복당 클록 수이고, 공식 CoreMark 점수가 아니다.
