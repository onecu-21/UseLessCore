// A CPU core gives work to the GPU. The table `launches` of a GPU program says what runs,
// as in tests/gpu. Meanwhile the other harts read the results over and over, so that
// their caches have copies of what the GPU writes, and in the end all of them have to
// see the right values. They also write to words of their own and check those.
#include "soc.h"

#define GPU ((vu32 *)0x18000000)
#define PLIC 0x0c000000ul
#define PRIO(s) (*(vu32 *)(PLIC + 4 * (s)))
#define ENABLE(c) (*(vu32 *)(PLIC + 0x2000 + 0x80 * (c)))
#define CLAIM(c) (*(vu32 *)(PLIC + 0x200004 + 0x1000 * (c)))
enum { START, PC, ARG, COUNT, CYCLES, INSTRS, THREAD_INSTRS, FAULT_PC, FAULT_GID, SIZE, IRQ, ENABLE_CORES };
#define GPU_IRQ 9

struct launch { uint32_t code, threads, flags, arg; };
extern const struct launch gpu_launches[] __attribute__((weak));
extern vu32 gpu_result[] __attribute__((weak)), gpu_host[] __attribute__((weak));
extern vu64 gpu_code[] __attribute__((weak)), gpu_newcode[] __attribute__((weak));
extern vu64 gpu_output[] __attribute__((weak));
extern const uint64_t gpu_want[], gpu_want_size;
extern vu32 gpu_ran[] __attribute__((weak));
extern volatile uint8_t gpu_bytes[] __attribute__((weak));
extern char gpu_outside[] __attribute__((weak)), gpu_device[] __attribute__((weak));

static void check(const char *what, uint64_t got, uint64_t want) {
  if (got != want) fail(what, got, want);
}
static LINE vu64 stop, interrupts;
void irq(uint64_t cause, uint64_t pc) {
  if (cause != (1ull << 63 | 11)) fail("trap", cause, pc);
  check("source", CLAIM(0), GPU_IRQ);
  check("ended", GPU[IRQ], 3);
  GPU[IRQ] = 3;  // clear it, but leave it on
  check("cleared", GPU[IRQ], 1);
  interrupts++;
  CLAIM(0) = GPU_IRQ;
}

static void start(uint32_t code, uint32_t arg, uint32_t threads) {
  GPU[PC] = code, GPU[ARG] = arg, GPU[COUNT] = threads;
  FENCE(w, o);  // the GPU has to see what was written before
  GPU[START] = 0;
}
// Every second time with an interrupt
static uint32_t run(uint32_t code, uint32_t arg, uint32_t threads) {
  static int n;
  if (n++ & 1) {
    uint64_t before = interrupts;
    GPU[IRQ] = 3;
    __asm__ volatile("csrc mstatus, 8");
    start(code, arg, threads);
    while (interrupts == before) {
      __asm__ volatile("wfi");
      __asm__ volatile("csrs mstatus, 8; nop; csrc mstatus, 8");
    }
  } else {
    GPU[IRQ] = 2;
    start(code, arg, threads);
    while (GPU[START] & 1) {
    }
    check("ended without an interrupt", GPU[IRQ], 2);
    GPU[IRQ] = 0;
    check("only a 1 clears it", GPU[IRQ], 2);
    GPU[IRQ] = 2;
    check("cleared without an interrupt", GPU[IRQ], 0);
  }
  FENCE(i, r);
  return GPU[START];
}

// The other harts, until hart 0 says stop
static LINE uint64_t own[HARTS][64];
static uint64_t bother(int hart) {
  uint64_t sum = 0, n = 0;
#ifdef CORES_TEST
  uint32_t words = 2500, seed = 99 + hart;
#else
  uint32_t words = gpu_want_size / 8, seed = 99 + hart;
#endif
  while (!stop) {
    uint32_t r = rnd(&seed);
    if (words) sum += gpu_output[(r >> 8) % words];
    uint64_t *p = &own[hart][r & 63];
    if (*p != 0 && *p != ((uint64_t)hart << 32 | (r & 63))) fail("own word", *p, hart);
    *(volatile uint64_t *)p = (uint64_t)hart << 32 | (r & 63);
    if ((n++ & 63) == 0) AMO("amoadd.d", &interrupts, 0);
  }
  return sum;
}

#ifdef CORES_TEST
// Everything that a GPU of several cores does and one of one core does not
static void cores(void) {
  uint32_t size = GPU[SIZE], cores = size >> 24, per = (size & 255) * (size >> 8 & 255) * (size >> 16 & 255);
  const struct launch *l = gpu_launches;
  static uint32_t threads[256];
  static const uint32_t counts[] = {5000, 0, 1, 7, 8, 9, 63, 64, 65, 511, 513};
  static uint8_t times[5000];
  for (unsigned k = 0; k < sizeof counts / 4; k++) {
    check("fault", run(l->code, k + 1, counts[k]), 0);
    for (uint32_t i = 0; i < counts[k]; i++) times[i]++;
    // After a short run it is enough to look at the threads that ran and at some behind them.
    uint32_t end = counts[k] < 600 ? counts[k] + 80 : 5000;
    for (uint32_t i = 0; i < end; i++) check("runs of a thread", gpu_ran[i], times[i]);
    for (uint32_t i = 0; i < counts[k]; i++) check("byte", gpu_bytes[i], k + 1);
    if (k == 0) {
      for (uint32_t i = 0; i < 5000; i++) {
        uint32_t h = ((vu32 *)gpu_output)[i];
        if (h >= cores * per) fail("hardware thread", i, h);
        threads[h / per]++;
      }
      for (uint32_t c = 0; c < cores; c++) {
        print("core "), number(c), print(" threads "), number(threads[c]), put('\n');
        if (threads[c] < 5000 / cores / 2) fail("too few threads on a core", c, threads[c]);
      }
    }
  }
  // Only some of the cores
  check("all cores", GPU[ENABLE_CORES], (1u << cores) - 1);
  GPU[ENABLE_CORES] = 0;
  check("not without cores", GPU[ENABLE_CORES], (1u << cores) - 1);
  GPU[ENABLE_CORES] = 2;
  check("fault", run(l->code, 5, 600), 0);
  for (uint32_t i = 0; i < 600; i++) times[i]++, check("on core 1", ((vu32 *)gpu_output)[i] / per, 1);
  GPU[ENABLE_CORES] = (1u << cores) - 1;
  // Registers do not change while it runs, and a second start does nothing.
  start(l->code, 77, 5000);
  check("busy", GPU[START], 1);
  GPU[COUNT] = 3, GPU[ARG] = 1, GPU[PC] = 0, GPU[START] = 0;
  while (GPU[START] & 1) {
  }
  check("COUNT", GPU[COUNT], 5000);
  check("ARG", GPU[ARG], 77);
  for (uint32_t i = 0; i < 5000; i++) check("runs once more", gpu_ran[i], times[i] + 1);
  // Faults
  check("fault of a store", run((uintptr_t)gpu_outside, 0, 3000), 5 << 1);
  check("thread of the fault", GPU[FAULT_GID], 777);
  check("instructions of all cores", GPU[THREAD_INSTRS], 3 * 3000 + 2);
  check("fault of a load", run((uintptr_t)gpu_device, 0, 1), 4 << 1);
  check("PC of the fault", GPU[FAULT_PC], (uintptr_t)gpu_device + 8);
  check("no fault", run(l->code, 1, 1), 0);
}
#endif

int main(int hart) {
  if (hart == 0) {
    PRIO(GPU_IRQ) = 1;
    ENABLE(0) = 1 << GPU_IRQ;
    __asm__ volatile("csrs mie, %0" ::"r"(1ull << 11));
  }
  barrier();
  if (hart == 0) {
#ifdef CORES_TEST
    cores();
#else
#ifdef SCALE
    // The same with 1, 2, 4 and all cores
    uint32_t all = GPU[ENABLE_CORES];
    for (uint32_t m = 1; m <= all; m = m * (m + 2)) {
      GPU[ENABLE_CORES] = m;
      print("cores "), number(m), put('\n');
#else
    {
#endif
    for (int n = 0; gpu_launches[n].code; n++) {
      const struct launch *l = &gpu_launches[n];
      for (uint32_t i = 0; (l->flags & 4) && i < l->threads; i++) gpu_host[i] = i + 1000 * (n + 1);
      if (l->flags & 8) for (int i = 0; i < 8; i++) gpu_code[i] = gpu_newcode[i];
      uint64_t t = cycle();
      check("fault", run(l->code, l->arg, l->threads), 0);
      t = cycle() - t;
      if (l->flags & 1)
        print("launch "), number(n), print(" cycles "), number(GPU[CYCLES]), print(" seen by the CPU "), number(t),
            print(" instrs "), number(GPU[THREAD_INSTRS]), put('\n');
      if (l->flags & 2) for (uint32_t i = 0; i < l->threads; i++) check("result", gpu_result[i], 1);
    }
    }
#endif
    FENCE(rw, rw);
    stop = 1;
  } else bother(hart);
  barrier();
  // Now everybody has to see what the GPU wrote.
  for (uint64_t i = 0; i < gpu_want_size / 8; i++)
    if (gpu_output[i] != gpu_want[i]) fail("output", i, gpu_output[i]);
  barrier();
  if (hart == 0) finish(1);
  for (;;) __asm__ volatile("wfi");
}
