// Work on more data than the caches hold. Three passes over KIB kibibytes: a sum that
// reads one word per cache line, an update of every fourth word, and a walk
// along a chain of pointers, where no access can start before the last ends.
#include <stdint.h>

void setStats(int enable);

#ifndef KIB
#define KIB 256
#endif
#define WORDS (KIB * 1024 / 8)
#define LINE 8
#define LINES (WORDS / LINE)

static uint64_t data[WORDS] __attribute__((aligned(64)));

int main(void) {
  uint64_t sum = 0, want = 0, at = 0;
  // Line i points to line 5 * i + 1; this visits all of them.
  for (uint64_t i = 0; i < LINES; i++) {
    data[i * LINE] = (5 * i + 1) % LINES;
    data[i * LINE + 4] = i;
    want += (5 * i + 1) % LINES;
  }
  setStats(1);
  for (int i = 0; i < WORDS; i += LINE) sum += data[i];
  for (int i = 4; i < WORDS; i += 4) data[i] += i & 4 ? 3 : 0;
  for (int i = 0; i < LINES; i++) at = data[at * LINE];
  setStats(0);
  uint64_t check = 0;
  for (uint64_t i = 0; i < LINES; i++) check += data[i * LINE + 4] - i;
  return sum != want || at != 0 || check != 3 * LINES;
}
