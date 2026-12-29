#include "gpu.h"
#define N 512
#define M 32
static uint32_t data[N][M];
RESULTS(N);
static void init(unsigned id) { for (unsigned i = 0; i < M; i++) data[id][i] = mix(id * M + i); }
static void run(unsigned id) {
  uint32_t *d = data[id];
  for (int i = 1; i < M; i++) {
    const uint32_t v = d[i];
    int j = i;
    for (; j > 0 && d[j - 1] > v; j--) d[j] = d[j - 1];
    d[j] = v;
  }
}
static void check(unsigned id) {
  uint32_t sum = 0, ok = 1;
  for (unsigned i = 0; i < M; i++) sum += mix(id * M + i) - data[id][i];
  for (unsigned i = 1; i < M; i++) ok &= data[id][i - 1] <= data[id][i];
  result[id] = ok && sum == 0;
}
OUTPUT(data);
LAUNCHES = {{init, N, 0}, {run, N, TIMED}, {check, N, CHECK}, {0}};
