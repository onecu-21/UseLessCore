// A program for the GPU: functions that run once for every thread, and a table
// that says which function runs with how many threads.
#include <stdint.h>
typedef void kernel_t(unsigned id);
struct launch { kernel_t *fn; unsigned threads, flags; };
#define TIMED 1u
#define CHECK 2u
#define HOST 4u  // before the run, the host writes thread + 1000 * (launch + 1) to host[thread]
#define LAUNCHES const struct launch launches[]
extern volatile uint32_t result[];
#define RESULTS(n) volatile uint32_t result[n]
static inline uint32_t mix(uint32_t x) { x ^= x >> 15; x *= 0x2c1b3c6du; x ^= x >> 12; x *= 0x297a2d39u; return x ^ x >> 15; }
