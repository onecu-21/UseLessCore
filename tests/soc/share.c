// How much do harts slow each other down when they work at the same time, each on
// its own data? First every hart works alone, then the harts of one kind together,
// then all. Prints the cycles of every hart.
#include "soc.h"

#ifndef PHARTS
#define PHARTS 2  // harts 0 to PHARTS-1 are P-cores
#endif
#define WORDS (KIB * 128)
#ifndef KIB
#define KIB 128  // for each hart: more than the L1, and for all harts more than the L2
#endif

static LINE uint64_t data[HARTS][WORDS];

// Like tests/bench/bigdata: a word of every line, an update, and a chain of pointers
static uint64_t memory(uint64_t *d) {
  uint64_t sum = 0, at = 0;
  for (int i = 0; i < WORDS; i += 8) sum += d[i];
  for (int i = 4; i < WORDS; i += 4) d[i] += i;
  for (int i = 0; i < WORDS / 8; i++) at = d[at * 8];
  return sum + at;
}
// Stores to lines that are not in the L1
static uint64_t stores(uint64_t *d) {
  for (int k = 0; k < 2; k++)
    for (int i = 1; i < WORDS; i++) if (i & 7) d[i] = i + k;
  return d[1];
}
// In the L1 only
static uint64_t inside(uint64_t *d) {
  uint64_t x = 1;
  for (int k = 0; k < 40; k++)
    for (int i = 1; i < 256; i++) if (i & 7) x = (x ^ d[i]) * 5 + (x >> 7), d[i] = x;
  return x;
}

int main(int hart) {
  static uint64_t (*const work[])(uint64_t *) = {inside, memory, stores};
  static const char *const name[] = {"inside L1", "memory", "stores"};
  static LINE vu64 took[HARTS][8];
  uint64_t *d = data[hart], keep = 0;
  for (uint64_t i = 0; i < WORDS / 8; i++) d[i * 8] = (5 * i + 1) % (WORDS / 8);
  for (int w = 0; w < 3; w++) {
    for (int run = 0; run < HARTS + 3; run++) {
      // One alone, the P-cores, the E-cores, all
      int on = run < HARTS ? run == hart : run == HARTS ? hart < PHARTS : run == HARTS + 1 ? hart >= PHARTS : 1;
      barrier();
      if (on) {
        keep += work[w](d);  // to fill the caches in the same way every time
        FENCE(rw, rw);
      }
      barrier();
      uint64_t t = cycle();
      if (on) {
        keep += work[w](d);
        FENCE(rw, rw);
        took[hart][run < HARTS ? 0 : run - HARTS + 1] = cycle() - t;
      }
      barrier();
    }
    if (hart == 0) {
      print(name[w]), print(": alone, with its kind, with all\n");
      for (int h = 0; h < HARTS; h++) {
        print(h < PHARTS ? "  P " : "  E ");
        number(took[h][0]), put(' ');
        number(took[h][h < PHARTS ? 1 : 2]), put(' ');
        number(took[h][3]), put('\n');
      }
    }
  }
  barrier();
  if (hart == 0) finish(1);
  return keep;
}
void irq(uint64_t cause, uint64_t pc) { fail("trap", cause, pc); }
