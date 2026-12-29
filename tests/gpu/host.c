// Runs a kernel without a GPU, one thread after the other: on a CPU core of this
// project, to compare the speed, or with -DNATIVE on the PC, where it writes the
// array that the GPU has to calculate too.
#include <stdio.h>
#include "gpu.h"
extern LAUNCHES;
extern const void *const output;
extern const unsigned output_size;
int main(void) {
  for (unsigned n = 0; launches[n].fn; n++) {
    const struct launch *l = &launches[n];
#ifndef NATIVE
    unsigned long t0, t1, i0, i1;
    asm volatile("fence; csrr %0, mcycle; csrr %1, minstret" : "=r"(t0), "=r"(i0));
#endif
    for (unsigned i = 0; i < l->threads; i++) l->fn(i);
#ifndef NATIVE
    asm volatile("fence; csrr %0, mcycle; csrr %1, minstret" : "=r"(t1), "=r"(i1));
    if (l->flags & TIMED) printf("launch %u: cycles %lu instrs %lu\n", n, t1 - t0, i1 - i0);
#endif
    if (l->flags & CHECK) for (unsigned i = 0; i < l->threads; i++) if (result[i] != 1) return 1;
  }
#ifdef NATIVE
  return fwrite(output, 1, output_size, stdout) != output_size;
#endif
  return 0;
}
