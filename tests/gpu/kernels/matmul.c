#include "gpu.h"
#define N 48
static int32_t a[N][N], b[N][N], c[N][N];
RESULTS(N * N);
static void init(unsigned i) { a[i / N][i % N] = mix(i) & 1023; b[i / N][i % N] = (mix(i + 5000) & 1023) - 512; }
static void run(unsigned i) {
  const int32_t *p = a[i / N], *q = &b[0][i % N];
  int32_t s = 0;
  for (int k = 0; k < N; k++) s += p[k] * q[k * N];
  c[i / N][i % N] = s;
}
static void check(unsigned i) {
  int32_t s = 0;
  for (int k = N - 1; k >= 0; k--) s += (int32_t)(mix(i / N * N + k) & 1023) * ((int32_t)(mix(k * N + i % N + 5000) & 1023) - 512);
  result[i] = s == c[i / N][i % N];
}
OUTPUT(c);
LAUNCHES = {{init, N * N, 0}, {run, N * N, TIMED}, {check, N * N, CHECK}, {0}};
