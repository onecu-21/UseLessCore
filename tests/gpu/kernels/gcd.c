#include "gpu.h"
#define N 2048
static uint32_t r[N];
RESULTS(N);
static void run(unsigned id) {
  uint32_t a = mix(id) >> 8, b = mix(id + N) >> 8;
  while (b) { const uint32_t t = a % b; a = b; b = t; }
  r[id] = a;
}
static void check(unsigned id) {  // without division
  uint32_t a = mix(id) >> 8, b = mix(id + N) >> 8, s = 0;
  if (a == 0 || b == 0) { result[id] = r[id] == (a | b); return; }
  while (!((a | b) & 1)) { a >>= 1; b >>= 1; s++; }
  while (!(a & 1)) a >>= 1;
  while (b) {
    while (!(b & 1)) b >>= 1;
    if (a > b) { const uint32_t t = a; a = b; b = t; }
    b -= a;
  }
  result[id] = r[id] == a << s;
}
OUTPUT(r);
LAUNCHES = {{run, N, TIMED}, {check, N, CHECK}, {0}};
