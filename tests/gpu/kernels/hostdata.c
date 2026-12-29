// The host changes the memory between two runs. The threads have to see the new
// values, not those that the caches still had.
#include "gpu.h"
#define N 512
volatile uint32_t host[N];
RESULTS(N);
static void old(unsigned id) { result[id] = host[id] == id + 1000; }
static void new(unsigned id) { result[id] = host[id] == id + 2000; }
LAUNCHES = {{old, N, HOST | CHECK}, {new, N, HOST | CHECK}, {0}};
