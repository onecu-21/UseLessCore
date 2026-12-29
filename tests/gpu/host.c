// Runs a GPU program on a CPU core, one thread after the other, to compare the
// speed: tests/gpu/kernels/*.c with -DHOST.
#include <stdio.h>
#include "gpu.h"
extern LAUNCHES;
int main(void) {
  for (unsigned n = 0; launches[n].fn; n++) {
    const struct launch *l = &launches[n];
    unsigned long t0, t1, i0, i1;
    asm volatile("fence; csrr %0, mcycle; csrr %1, minstret" : "=r"(t0), "=r"(i0));
    for (unsigned i = 0; i < l->threads; i++) l->fn(i);
    asm volatile("fence; csrr %0, mcycle; csrr %1, minstret" : "=r"(t1), "=r"(i1));
    if (l->flags & TIMED) printf("launch %u: cycles %lu instrs %lu\n", n, t1 - t0, i1 - i0);
    if (l->flags & CHECK) for (unsigned i = 0; i < l->threads; i++) if (result[i] != 1) return 1;
  }
  return 0;
}
