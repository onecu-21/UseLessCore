#include "gpu.h"
#define N 8192
static uint32_t a[N], b[N], c[N];
RESULTS(N);
static void init(unsigned i) { a[i] = mix(i); b[i] = i * 7; }
static void run(unsigned i) { c[i] = a[i] + b[i]; }
static void check(unsigned i) { result[i] = c[i] == mix(i) + i * 7; }
OUTPUT(c);
LAUNCHES = {{init, N, 0}, {run, N, TIMED}, {check, N, CHECK}, {0}};
