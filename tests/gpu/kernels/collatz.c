#include "gpu.h"
#define N 4096
static uint32_t steps[N];
RESULTS(N);
static void run(unsigned id) {
  uint32_t v = id + 1, n = 0;
  while (v != 1) {
    if (v & 1) v = 3 * v + 1;
    else v >>= 1;
    n++;
  }
  steps[id] = n;
}
static void check(unsigned id) {
  uint32_t v = id + 1, n = 0;
  while (v > 1) {
    const uint32_t odd = v & 1;
    v = odd ? v + (v >> 1) + 1 : v / 2;
    n += 1 + odd;
  }
  result[id] = n == steps[id];
}
OUTPUT(steps);
LAUNCHES = {{run, N, TIMED}, {check, N, CHECK}, {0}};
