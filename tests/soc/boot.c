// The devices: boot ROM, serial port, PLIC, and interrupts to every hart. The testbench
// prints what the serial port sends (+uart) and answers it (+echo).
#include "soc.h"

#ifndef ROUNDS
#define ROUNDS 100
#endif
#define UART ((volatile uint8_t *)0x10000000)
#define PLIC 0x0c000000ul
#define PRIO(s) (*(vu32 *)(PLIC + 4 * (s)))
#define PENDING (*(vu32 *)(PLIC + 0x1000))
#define ENABLE(c) (*(vu32 *)(PLIC + 0x2000 + 0x80 * (c)))
#define THRESHOLD(c) (*(vu32 *)(PLIC + 0x200000 + 0x1000 * (c)))
#define CLAIM(c) (*(vu32 *)(PLIC + 0x200004 + 0x1000 * (c)))
#define LINES (*(vu64 *)0x10000)  // the testbench takes the interrupt lines from here
#define FREE(s) ((s) != 9 && (s) != 10)  // those of the GPU and of the serial port are not ours
enum { RBR, IER, IIR, LCR, MCR, LSR, MSR, SCR };

static void check(const char *what, uint64_t got, uint64_t want) {
  if (got != want) fail(what, got, want);
}
static int whoami(void) {
  int h;
  __asm__ volatile("csrr %0, mhartid" : "=r"(h));
  return h;
}
#define CSR(op, csr, v) __asm__ volatile(op " " #csr ", %0" ::"r"((uint64_t)(v)))

// ------------------------------------------------------- interrupt lines, handler
static LINE vu32 lines_lock;
static vu64 lines;
static void line(int s, int on) {
  // Without interrupts: the handler wants the same lock.
  uint64_t mie;
  __asm__ volatile("csrrc %0, mstatus, 8" : "=r"(mie));
  while (AMO("amoswap.w.aq", &lines_lock, 1)) {
  }
  lines = on ? lines | 1ull << s : lines & ~(1ull << s);
  LINES = lines;
  // Reading a device makes sure that the line has changed.
  (void)PENDING;
  FENCE(rw, rw);
  lines_lock = 0;
  CSR("csrs", mstatus, mie & 8);
}
static LINE vu64 served[HARTS][2];  // by M and by S mode context
static LINE vu64 count[32];
static LINE vu64 empty_claims;
static volatile char got[64];
static vu64 echo_bad;
static vu64 got_n, thre_n, level_at, timeout_at;
static void uart_irq(void) {
  for (;;) {
    int i = UART[IIR] & 15;
    if (i & 1) return;
    if (i == 4 || i == 12) {
      if (i == 4) level_at = got_n;
      else timeout_at = got_n;
      for (int e; (e = UART[LSR]) & 1;) {
        echo_bad |= e & 0x9e;
        got[got_n++ & 63] = UART[RBR];
      }
    } else if (i == 2) thre_n++;
    else if (i == 6) (void)UART[LSR];
    else fail("IIR", i, 0);
  }
}
void irq(uint64_t cause, uint64_t pc) {
  int h = whoami(), s_mode = cause == (1ull << 63 | 9);
  if (cause == (1ull << 63 | 3)) {  // the end of crowd()
    ((vu32 *)0x02000000)[h] = 0;
    return;
  }
  if (!s_mode && cause != (1ull << 63 | 11)) fail("trap", cause, pc);
  int c = 2 * h + s_mode, s = CLAIM(c);
  if (s == 0) {  // another hart was faster
    AMO("amoadd.d", &empty_claims, 1);
    return;
  }
  if (s == 10) uart_irq();
  else {
    line(s, 0);
    AMO("amoadd.d", &count[s], 1);
  }
  served[h][s_mode]++;
  CLAIM(c) = s;
  FENCE(rw, rw);
}

// ------------------------------------------------------------------ serial port
static void send(char c) {
  while (!(UART[LSR] & 0x20)) {
  }
  UART[RBR] = c;
}
static void idle(void) {
  while (!(UART[LSR] & 0x40)) {
  }
}
static uint8_t take(void) {
  while (!(UART[LSR] & 1)) {
  }
  return UART[RBR];
}
static void uart(void) {
  check("LCR after the boot ROM", UART[LCR], 3);
  check("IIR shows FIFOs", UART[IIR], 0xc1);
  idle();
  for (int i = 0; i < 256; i += 51) UART[SCR] = i, check("SCR", UART[SCR], i);
  const char *s = "serial port works\n";
  while (*s) send(*s++);
  idle();
  // The testbench may have answered; forget that.
  for (int i = 0; i < 200; i++) (void)UART[SCR];
  UART[IIR] = 0x03;
  // The other registers of the same 8 bytes do not take anything from the receiver.
  UART[MCR] = 0x10;  // loopback: nothing of the rest is sent
  UART[RBR] = 0x5a;
  idle();
  for (int i = 0; i < 3; i++) (void)UART[LSR], (void)UART[SCR], (void)UART[IER];
  check("byte is still there", UART[LSR], 0x61);
  check("loopback", take(), 0x5a);
  check("then empty", UART[LSR], 0x60);
  for (int m = 0; m < 16; m++)
    UART[MCR] = 0x10 | m, check("MSR in loopback", UART[MSR] >> 4, (m & 1) << 1 | (m & 2) >> 1 | (m & 12));
  UART[MCR] = 0x10;
  // Every format: 5 to 8 bits, 1 or 2 stop bits, no parity, odd, even, always 1, always 0
  for (int lcr = 0; lcr < 64; lcr++) {
    if (!(lcr & 8) && lcr > 7) continue;
    UART[LCR] = lcr;
    int mask = 0xff >> (3 - (lcr & 3));
    for (int i = 0; i < 5; i++) UART[RBR] = 0x35 + 77 * i;
    for (int i = 0; i < 5; i++) {
      while (!(UART[LSR] & 1)) {
      }
      check("format: errors", UART[LSR] & 0x9e, 0);
      check("format: byte", UART[RBR], (0x35 + 77 * i) & mask);
    }
  }
  UART[LCR] = 3;
  // The FIFO keeps 16, and says so if more come.
  for (int i = 0; i < 17; i++) send(i);
  for (int i = 0; i < 400; i++) (void)UART[SCR];  // not idle(): reading LSR ends the message
  check("overrun", UART[LSR], 0x63);
  check("overrun is told once", UART[LSR], 0x61);
  for (int i = 0; i < 16; i++) check("FIFO", UART[RBR], i);
  check("FIFO empty", UART[LSR], 0x60);
  // A break: zero, with a framing error, once
  UART[LCR] = 0x43;
  for (int i = 0; i < 300; i++) (void)UART[SCR];
  UART[LCR] = 3;
  for (int i = 0; i < 100; i++) (void)UART[SCR];
  check("break", UART[LSR] & 0x9f, 0x99);
  check("break: byte", UART[RBR], 0);
  check("only one", UART[LSR] & 1, 0);
  // A slower clock takes longer.
  uint64_t t[2];
  for (int k = 0; k < 2; k++) {
    UART[LCR] = 0x83, UART[0] = k ? 5 : 1, UART[1] = 0, UART[LCR] = 3;
    uint64_t c = cycle();
    UART[RBR] = 1;
    idle();
    t[k] = cycle() - c;
    (void)take();
  }
  // 160 and 800 cycles, half a stop bit less or more, and perhaps misses in the caches
  if (t[0] < 150 || t[0] > 500 || t[1] < 750 || t[1] > 1150) fail("divisor", t[0], t[1]);
  UART[LCR] = 0x83, UART[0] = 1, UART[LCR] = 3;

  // Interrupts, still in loopback: 8 bytes at once, the rest after a while, THRE
  PRIO(10) = 1;
  ENABLE(0) = 1 << 10;
  UART[IIR] = 0x81;
  UART[IER] = 1;
  got_n = 0;
  level_at = timeout_at = 99;
  for (int i = 0; i < 8; i++) UART[RBR] = 100 + i;
  while (got_n < 8) {
  }
  check("the level", level_at, 0);
  check("no timeout", timeout_at, 99);
  level_at = 99;
  for (int i = 8; i < 11; i++) UART[RBR] = 100 + i;
  idle();
  for (int i = 0; i < 20; i++) (void)UART[SCR];
  check("too few", got_n, 8);
  while (got_n < 11) {
  }
  check("not the level", level_at, 99);
  check("timeout", timeout_at, 8);
  for (int i = 0; i < 11; i++) check("interrupts: byte", got[i], 100 + i);
  uint64_t before = thre_n;
  UART[IER] = 2;
  while (thre_n == before) {
  }
  UART[RBR] = 1;
  while (thre_n == before + 1) {
  }
  idle();
  UART[IER] = 0;
  (void)UART[IER];
  check("not again", thre_n, before + 2);
  UART[IER] = 2;  // the FIFO is empty: says so once more
  while (thre_n == before + 2) {
  }
  UART[IER] = 0;
  idle();
  while (UART[LSR] & 1) (void)UART[RBR];
#ifdef ECHO
  // To the world and back
  UART[MCR] = 0;
  got_n = 0;
  UART[IER] = 1;
  UART[IIR] = 0x01;
  for (uint64_t i = 0; i < 20; i++) {
    UART[RBR] = 'A' + i;
    CSR("csrc", mstatus, 8);  // or the interrupt could come right before the wfi
    while (got_n != i + 1) {
      __asm__ volatile("wfi");
      CSR("csrs", mstatus, 8);
      __asm__ volatile("nop");
      CSR("csrc", mstatus, 8);
    }
    CSR("csrs", mstatus, 8);
    check("echo", got[i], 'B' + i);
    // The testbench checks the parity, and sends it.
    idle();
    UART[LCR] = 3 | (i % 5 ? 8 : 0) | (i % 5 / 2) << 4;
  }
  UART[IER] = 0;
  check("echo: no errors", echo_bad, 0);
  UART[LCR] = 3;
#endif
  UART[MCR] = 0;
  ENABLE(0) = 0;
}

// ------------------------------------------------------------------------- PLIC
static void plic(void) {
  // Without interrupts to the hart: the order of claims
  static const uint8_t prio[32] = {0, 3, 7, 1, 3, 0, 7, 2, 5, 3, 0, 1, 6, 6, 4};
  uint32_t all = 0;
  for (int s = 1; s < 15; s++) if (FREE(s)) PRIO(s) = prio[s], all |= 1u << s;
  for (int s = 1; s < 15; s++) if (FREE(s)) check("priority", PRIO(s), prio[s]);
  check("priority of source 0", PRIO(0), 0);
  ENABLE(0) = all;
  check("enable", ENABLE(0), all);
  for (int s = 1; s < 15; s++) if (FREE(s)) line(s, 1);
  check("pending", PENDING, all);
  THRESHOLD(0) = 2;
  check("threshold, which is no claim", THRESHOLD(0), 2);
  check("still pending", PENDING, all);
  int last_p = 8, last_s = 0;
  for (int n = 0; n < 11; n++) {  // source 5 has priority 0; the threshold does not matter here
    int s = CLAIM(0);
    if (s == 0 || prio[s] == 0 || prio[s] > last_p || (prio[s] == last_p && s < last_s)) fail("order", s, last_s);
    last_p = prio[s], last_s = s;
    check("claimed is not pending", PENDING >> s & 1, 0);
  }
  check("nothing left", CLAIM(0), 0);
  check("priority 0 stays", PENDING, 1 << 5);
  // The level is still there: pending again after the end, but not before.
  CLAIM(0) = 2;
  check("again", PENDING, 1 << 5 | 1 << 2);
  line(2, 0);
  check("a pending one stays", CLAIM(0), 2);
  ENABLE(0) = all & ~(1u << 6);
  CLAIM(0) = 6;  // not enabled: does not count
  line(6, 0);
  line(6, 1);
  check("not completed", PENDING >> 6 & 1, 0);
  ENABLE(0) = all;
  for (int s = 1; s < 15; s++) if (FREE(s)) line(s, 0), CLAIM(0) = s;
  PRIO(5) = 1;
  check("the last", CLAIM(0), 5);
  CLAIM(0) = 5;
  // The end of something that was not claimed does not count.
  line(4, 1);
  line(4, 0);
  CLAIM(0) = 4;
  check("claim after a wrong end", CLAIM(0), 4);
  line(4, 1);
  check("claimed, the level does not count", PENDING, 0);
  line(4, 0);
  CLAIM(0) = 4;
  check("all quiet", PENDING, 0);
  ENABLE(0) = 0;
  THRESHOLD(0) = 0;
}

// All harts take interrupts at the same time; each one has to be served exactly once.
static LINE vu64 stop;
static void crowd(int hart) {
  if (hart == 0)
    for (int s = 11; s < 32; s++) PRIO(s) = 1 + s % 7;
  // Even harts listen as M mode, odd ones as S mode. Most interrupts go to all, and the
  // fastest hart gets them; 11 to 13 are for the even ones only, 14 to 16 for the odd ones.
  ENABLE(2 * hart) = hart & 1 ? 0 : 0xfffff800u & ~(7u << 14);
  ENABLE(2 * hart + 1) = hart & 1 ? 0xfffff800u & ~(7u << 11) : 0;
  THRESHOLD(2 * hart) = 0;
  THRESHOLD(2 * hart + 1) = 0;
  barrier();
  if (hart == 0) {
    static uint64_t raised[32];
    uint32_t seed = 4711;
    for (int s = 11; s < 32; s++) raised[s] = count[s];
    for (int i = 0; i < ROUNDS; i++) {
      int s = 11 + rnd(&seed) % 21;
      while (count[s] != raised[s] || PENDING >> s & 1) {
      }
      raised[s]++;
      line(s, 1);
    }
    for (int s = 11; s < 32; s++) while (count[s] != raised[s]) {
      }
    for (int i = 0; i < 300; i++) (void)PENDING;
    for (int s = 11; s < 32; s++) check("served once", count[s], raised[s]);
    check("nothing is pending", PENDING, 0);
    stop = 1;
    FENCE(rw, rw);
    // Those that sleep wake up once more.
    for (int h = 1; h < HARTS; h++) ((vu32 *)0x02000000)[h] = 1;
  } else {
    CSR("csrc", mstatus, 8);
    while (!stop) {
      __asm__ volatile("wfi");
      if (stop) break;
      CSR("csrs", mstatus, 8);
      __asm__ volatile("nop");
      CSR("csrc", mstatus, 8);
    }
    ((vu32 *)0x02000000)[hart] = 0;
  }
  barrier();
}

int main(int hart) {
  if (hart == 0) {
    static const char hello[] = "S1-5 Hen";
    uint64_t want = 0;
    for (int i = 7; i >= 0; i--) want = want << 8 | hello[i];
    int found = 0;
    for (int i = 0; i < 61; i++) found += ((vu64 *)0x10000)[i] == want;
    check("text in the boot ROM", found, 1);
    check("byte of the ROM", *(volatile uint8_t *)0x10000, 0x73);
    plic();
  }
  barrier();
  CSR("csrw", mie, 1 << 11 | 1 << 9 | (hart ? 1 << 3 : 0));
  if (hart == 0) {
    CSR("csrs", mstatus, 8);
#ifndef NO_ROM
    uart();
#endif
  }
  barrier();
  crowd(hart);
  uint64_t sum[2] = {0, 0};
  if (hart == 0) {
    for (int h = 0; h < HARTS; h++) {
      print("hart "), number(h), print(" served "), number(served[h][0]), put(' '), number(served[h][1]), put('\n');
      sum[0] += served[h][0], sum[1] += served[h][1];
    }
    print("too late "), number(empty_claims), put('\n');
    if (sum[0] == 0 || sum[1] == 0) fail("no interrupts for one mode", sum[0], sum[1]);
    finish(1);
  }
  for (;;) __asm__ volatile("wfi");
}
