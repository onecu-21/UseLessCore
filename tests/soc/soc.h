// Helpers for the programs that run on several harts.
#pragma once
#include <stdint.h>

typedef volatile uint64_t vu64;
typedef volatile uint32_t vu32;
#define LINE __attribute__((aligned(64)))

extern vu64 tohost;

static inline uint64_t cycle(void) {
  uint64_t c;
  __asm__ volatile("csrr %0, mcycle" : "=r"(c));
  return c;
}
#define FENCE(p, s) __asm__ volatile("fence " #p "," #s ::: "memory")
#define AMO(op, ptr, val)                                                               \
  ({                                                                                    \
    uint64_t old_;                                                                      \
    __asm__ volatile(op " %0, %2, %1" : "=r"(old_), "+A"(*(ptr)) : "r"(val) : "memory"); \
    old_;                                                                               \
  })

static inline uint32_t rnd(uint32_t *s) {
  *s ^= *s << 13;
  *s ^= *s >> 17;
  *s ^= *s << 5;
  return *s;
}

// All harts wait for each other.
static LINE vu64 barrier_count;
static inline void barrier(void) {
  uint64_t at = AMO("amoadd.d.aqrl", &barrier_count, 1) / HARTS;
  while (barrier_count / HARTS == at) {
  }
  FENCE(rw, rw);
}

static void finish(uint64_t code) {
  FENCE(rw, rw);
  tohost = code;
  for (;;) {
  }
}
static void put(char c) { tohost = 0x0101ull << 48 | (uint8_t)c; }
static void print(const char *s) {
  while (*s) put(*s++);
}
static void number(uint64_t x) {
  char b[20];
  int n = 0;
  do b[n++] = '0' + x % 10;
  while (x /= 10);
  while (n) put(b[--n]);
}
// Any hart may fail. The text of two at the same time may be mixed up.
static void fail(const char *what, uint64_t a, uint64_t b) {
  print("FAIL ");
  print(what);
  put(' ');
  number(a);
  put(' ');
  number(b);
  put('\n');
  finish(3);
}
