# rv64

SystemVerilog로 처음부터 만드는 64비트 RISC-V 코어 두 개: 고성능 P-core와 저전력 E-core.

- 설계 계획: [docs/spec_plan.md](docs/spec_plan.md)
- 구현 현황: [docs/status.md](docs/status.md) (`docs/status.json`에서 생성)

## 받기

```sh
git submodule update --init --recursive
```

`third_party/riscv-tests`는 공식 저장소 <https://github.com/riscv-software-src/riscv-tests>의 고정된 커밋이다.

## 현황 페이지

```sh
python3 tools/status/build_site.py   # docs/status.md와 build/site/index.html 생성
tools/status/serve.sh                # http://127.0.0.1:8064, 터널이 설정돼 있으면 함께 실행
```

웹 서버는 `build/site`만 공개한다. 저장소 파일은 공개되지 않는다.
