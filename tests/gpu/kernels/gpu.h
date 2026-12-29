// The kernels in C, next to those in the assembly language of the GPU: they give the
// expected results and the speed of the CPU cores. A function runs once for every
// thread; a table says which function runs with how many threads.
#include <stdint.h>
typedef void kernel_t(unsigned id);
struct launch { kernel_t *fn; unsigned threads, flags; };
#define TIMED 1u
#define CHECK 2u
#define LAUNCHES const struct launch launches[]
#define OUTPUT(x) const void *const output = x; const unsigned output_size = sizeof x
extern volatile uint32_t result[];
#define RESULTS(n) volatile uint32_t result[n]
static inline uint32_t mix(uint32_t x) { x ^= x >> 15; x *= 0x2c1b3c6du; x ^= x >> 12; x *= 0x297a2d39u; return x ^ x >> 15; }
