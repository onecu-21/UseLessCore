// What a benchmark needs from its surroundings: output, counters and a few C
// library functions. It replaces syscalls.c of riscv-tests, which talks to the
// host through shared memory; here every character is one store to `tohost`.
//
// With -DCOSIM there is no output, and the counters are not read because their
// values differ between a core and Spike.
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>

volatile uint64_t tohost __attribute__((section(".tohost"), aligned(64)));
volatile uint64_t fromhost __attribute__((section(".tohost"), aligned(64)));

int main(int argc, char** argv);
void setStats(int enable);

#undef putchar
int putchar(int c) {
#ifndef COSIM
  tohost = 0x0101000000000000 | (uint8_t)c;  // console device, write
#endif
  return c;
}

void __attribute__((noreturn)) exit(int code) {
  tohost = (uint64_t)(uint32_t)code << 1 | 1;
  for (;;) {}
}

uintptr_t handle_trap(uintptr_t cause, uintptr_t epc, uintptr_t* regs) {
  (void)epc, (void)regs;
  exit(1000 + (int)cause);
}

static void number(uint64_t n, unsigned base, int width, char pad) {
  char digits[20];
  int i = 0;
  do digits[i++] = "0123456789abcdef"[n % base];
  while (n /= base);
  while (width-- > i) putchar(pad);
  while (i > 0) putchar(digits[--i]);
}

// %d %u %x %c %s, with l, a width and zero padding
int printf(const char* f, ...) {
  va_list ap;
  va_start(ap, f);
  for (; *f; f++) {
    if (*f != '%') {
      putchar(*f);
      continue;
    }
    char pad = ' ';
    int width = 0, wide = 0;
    if (*++f == '0') pad = '0';
    for (; *f >= '0' && *f <= '9'; f++) width = 10 * width + *f - '0';
    for (; *f == 'l'; f++) wide = 1;
    if (*f == 'c') {
      putchar(va_arg(ap, int));
    } else if (*f == 's') {
      for (const char* s = va_arg(ap, const char*); *s; s++) putchar(*s);
    } else if (*f == 'd') {
      int64_t n = wide ? va_arg(ap, long) : va_arg(ap, int);
      if (n < 0) putchar('-');
      number(n < 0 ? -(uint64_t)n : (uint64_t)n, 10, width, pad);
    } else if (*f == 'u' || *f == 'x') {
      number(wide ? va_arg(ap, unsigned long) : va_arg(ap, unsigned), *f == 'x' ? 16 : 10, width, pad);
    } else {
      putchar(*f);
    }
  }
  va_end(ap);
  return 0;
}

// The part between setStats(1) and setStats(0) is what counts.
void setStats(int enable) {
#ifndef COSIM
  static uint64_t cycles, instrs;
  uint64_t c, i;
  asm volatile("fence; csrr %0, mcycle; csrr %1, minstret" : "=r"(c), "=r"(i));
  if (enable) {
    cycles = c;
    instrs = i;
  } else {
    printf("stats: cycles %lu instructions %lu\n", c - cycles, i - instrs);
  }
#else
  (void)enable;
#endif
}

// The matrix program starts here and has its own output, which bench.py knows.
void __attribute__((weak)) thread_entry(int hart, int harts) { (void)hart, (void)harts; }
int __attribute__((weak)) main(int argc, char** argv) { return (void)argc, (void)argv, 1; }

uint64_t bench_cycles(void) {
  uint64_t c = 0;
#ifndef COSIM
  asm volatile("csrr %0, mcycle" : "=r"(c));
#endif
  return c;
}

#ifdef COSIM
long time(long* t) {
  static long now;
  (void)t;
  return now += 10;
}
#endif

// The same algorithms as in riscv-tests, so that results are comparable:
// words where everything is aligned, else bytes.
void* memcpy(void* restrict dest, const void* restrict src, size_t n) {
  if ((((uintptr_t)dest | (uintptr_t)src | n) & 7) == 0) {
    uint64_t* d = dest;
    const uint64_t* s = src;
    for (; n; n -= 8) *d++ = *s++;
  } else {
    char* d = dest;
    const char* s = src;
    for (; n; n--) *d++ = *s++;
  }
  return dest;
}

void* memset(void* dest, int byte, size_t n) {
  if ((((uintptr_t)dest | n) & 7) == 0) {
    uint64_t word = (uint8_t)byte * 0x0101010101010101;
    for (uint64_t* d = dest; n; n -= 8) *d++ = word;
  } else {
    for (char* d = dest; n; n--) *d++ = (char)byte;
  }
  return dest;
}

size_t strlen(const char* s) {
  const char* p = s;
  while (*p) p++;
  return p - s;
}

int strcmp(const char* a, const char* b) {
  while (*a && *a == *b) a++, b++;
  return (unsigned char)*a - (unsigned char)*b;
}

char* strcpy(char* restrict dest, const char* restrict src) {
  char* d = dest;
  while ((*d++ = *src++)) {}
  return dest;
}

void _init(int hart, int harts) {  // called by crt.S
  thread_entry(hart, harts);
  exit(main(0, 0));
}
