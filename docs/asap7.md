# ASAP7을 써 본 결과

지금까지의 지연과 셀 면적은 모두 Nangate45(45 nm, 1.1 V)로 쟀다. ASAP7(7 nm을 가정한 연구용 PDK, 0.7 V, 25℃, TT, RVT)로 바꾸면 어떤지 E-core로 재 봤다. RAM과 배선은 둘 다 빠져 있다. 라이브러리는 OpenROAD-flow-scripts의 같은 커밋에서 가져왔고, 파일 다섯 개를 `tools/merge_lib.py`로 합쳤다.

| 라이브러리 | ABC 스크립트 | 가장 긴 경로 | 셀 면적 |
|---|---|---|---|
| Nangate45 | 지금의 `timing.abc` | 2,207 ps | 162,409 µm² |
| Nangate45 | `&nf` | 2,478 ps | 146,546 µm² |
| Nangate45 | `dch; map` | 1,814 ps | 152,429 µm² |
| ASAP7, 모든 크기 | 지금의 `timing.abc` | 1,833 ps | 15,881 µm² |
| ASAP7, 모든 크기 | `&nf` | 1,575 ps | 15,519 µm² |
| ASAP7, 모든 크기 | `dch; map` | 1,570 ps | 15,940 µm² |
| ASAP7, x1보다 작은 셀 제외 | `&nf` | 1,511 ps | 19,078 µm² |
| ASAP7, x1보다 작은 셀 제외 | `dch; map` | 1,328 ps | 19,764 µm² |

- `dch; map`은 `strash; dch; map -B 0.5; topo; buffer -c -N 12; upsize; dnsize; upsize; dnsize`다.
- 같은 스크립트로 견주면 ASAP7이 27% 빠르고 면적은 약 1/8이다.
- 스크립트의 차이가 라이브러리의 차이만큼 크다. Nangate45에서도 스크립트만 바꿔 18% 짧아진다. 그래서 지금까지 적은 절대값은 회로의 한계가 아니라 이 스크립트가 찾은 값이다.
- 비동기 리셋이 되는 플립플롭은 가장 작은 크기 하나(`ASYNC_DFFHx1`)뿐이다. E-core에서는 11,301개 중 2,377개가 이것을 쓴다.
- 7 nm에서는 배선의 지연이 큰데, 이 방법으로는 보이지 않는다. 절대값을 믿으려면 배치와 배선까지 해야 한다.
