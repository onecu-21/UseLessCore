// Locks, queues and other ways in which harts work together, on P-cores and E-cores at
// the same time. Every part checks its result.
#include "soc.h"

#ifndef ROUNDS
#define ROUNDS 200
#endif
#define CLINT 0x02000000ul

// ---------------------------------------------------------------------- locks
static inline void lock_amo(vu32 *l) {
  while (AMO("amoswap.w.aq", l, 1))
    while (*l) {
    }
}
static inline void unlock_amo(vu32 *l) { __asm__ volatile("amoswap.w.rl x0, x0, %0" : "+A"(*l)::"memory"); }
static inline void lock_lrsc(vu32 *l) {
  uint32_t t;
  __asm__ volatile("1: lr.w.aq %0, %1\n bnez %0, 1b\n sc.w %0, %2, %1\n bnez %0, 1b" : "=&r"(t), "+A"(*l) : "r"(1) : "memory");
}
static inline void unlock_fence(vu32 *l) {
  FENCE(rw, w);
  *l = 0;
}
// Everyone draws a number and waits until it is called.
struct ticket {
  LINE vu32 next;
  LINE vu32 now;
};
static inline void lock_ticket(struct ticket *l) {
  uint32_t mine = AMO("amoadd.w", &l->next, 1);
  while (l->now != mine) {
  }
  FENCE(r, rw);
}
static inline void unlock_ticket(struct ticket *l) {
  FENCE(rw, w);
  l->now = l->now + 1;
}
// A queue of those that wait, each on its own line (MCS)
struct node {
  LINE struct node *volatile next;
  vu64 wait;
};
static struct node nodes[HARTS];
static LINE struct node *volatile mcs;
static inline void lock_mcs(struct node *me) {
  me->next = 0;
  me->wait = 1;
  struct node *before = (struct node *)AMO("amoswap.d.aqrl", &mcs, me);
  if (before) {
    FENCE(rw, w);
    before->next = me;
    while (me->wait) {
    }
    FENCE(r, rw);
  }
}
static inline uint64_t cas(vu64 *p, uint64_t old, uint64_t new_) {
  uint64_t seen, t;
  __asm__ volatile("1: lr.d.aqrl %0, %2\n bne %0, %3, 2f\n sc.d.rl %1, %4, %2\n bnez %1, 1b\n2:"
                   : "=&r"(seen), "=&r"(t), "+A"(*p) : "r"(old), "r"(new_) : "memory");
  return seen;
}
static inline void unlock_mcs(struct node *me) {
  if (!me->next) {
    if (cas((vu64 *)&mcs, (uint64_t)me, 0) == (uint64_t)me) return;
    while (!me->next) {
    }
  }
  FENCE(rw, w);
  me->next->wait = 0;
}

static LINE vu32 lock_a, lock_b;
static struct ticket lock_t;
// What the locks protect: words in several lines that are always equal
static LINE uint64_t shared[4][32];
static LINE vu64 inside;

static void locks(int hart, uint32_t *seed) {
  for (int kind = 0; kind < 4; kind++) {
    barrier();
    for (int i = 0; i < ROUNDS; i++) {
      if (kind == 0) lock_amo(&lock_a);
      if (kind == 1) lock_lrsc(&lock_b);
      if (kind == 2) lock_ticket(&lock_t);
      if (kind == 3) lock_mcs(&nodes[hart]);
      if (inside) fail("two in a lock", kind, inside);
      inside = hart + 1;
      uint64_t *s = shared[kind], v = s[0];
      for (int k = 0; k < 32; k += 5)
        if (s[k] != v) fail("lock: old value", kind, k);
      for (int k = 0; k < 32; k += 5) s[k] = v + 1;
      inside = 0;
      if (kind == 0) unlock_amo(&lock_a);
      if (kind == 1) unlock_fence(&lock_b);
      if (kind == 2) unlock_ticket(&lock_t);
      if (kind == 3) unlock_mcs(&nodes[hart]);
      for (int d = rnd(seed) & 63; d; d--) __asm__ volatile("");
    }
    barrier();
    if (shared[kind][0] != ROUNDS * HARTS) fail("lock: lost updates", kind, shared[kind][0]);
  }
}

// ------------------------------------------------------------------ counters
static LINE vu64 sum_d, sum_lrsc;
static LINE vu32 sum_w[2];
static LINE vu64 bits_or, bits_and = -1, bits_xor, low = 1 << 30, high, ulow = -1, uhigh;
static LINE vu32 lrsc_w[2];
static void counters(int hart, uint32_t *seed) {
  barrier();
  uint64_t last = 0;
  for (int i = 0; i < ROUNDS; i++) {
    uint64_t old = AMO("amoadd.d", &sum_d, 1);
    if (i && old <= last) fail("amoadd went back", old, last);
    last = old;
    AMO("amoadd.w", &sum_w[i & 1], 3);
    uint64_t t, v;
    __asm__ volatile("1: lr.d %0, %2\n addi %0, %0, 1\n sc.d %1, %0, %2\n bnez %1, 1b" : "=&r"(v), "=&r"(t), "+A"(sum_lrsc)::"memory");
    __asm__ volatile("1: lr.w %0, %2\n addi %0, %0, 1\n sc.w %1, %0, %2\n bnez %1, 1b"
                     : "=&r"(v), "=&r"(t), "+A"(lrsc_w[hart & 1])::"memory");
    uint64_t x = 1000 + hart * ROUNDS + i;
    AMO("amomax.d", &high, x);
    AMO("amomin.d", &low, -x);
    AMO("amomaxu.d", &uhigh, x);
    AMO("amominu.d", &ulow, x);
    if (rnd(seed) & 1) AMO("amoxor.d", &bits_xor, x), AMO("amoxor.d", &bits_xor, x);
  }
  for (int i = hart; i < 64; i += HARTS) {
    AMO("amoor.d", &bits_or, 1ull << i);
    AMO("amoand.d", &bits_and, ~(1ull << i));
  }
  barrier();
  const uint64_t n = ROUNDS * HARTS;
  if (sum_d != n) fail("amoadd.d", sum_d, n);
  if (sum_w[0] + sum_w[1] != 3 * n) fail("amoadd.w", sum_w[0], sum_w[1]);
  if (sum_lrsc != n) fail("lr.d/sc.d", sum_lrsc, n);
  if (lrsc_w[0] != (HARTS + 1) / 2 * ROUNDS || lrsc_w[1] != HARTS / 2 * ROUNDS) fail("lr.w/sc.w", lrsc_w[0], lrsc_w[1]);
  if (high != 999 + n || uhigh != 999 + n) fail("amomax", high, uhigh);
  if (low != -(999 + n) || ulow != 1000) fail("amomin", low, ulow);
  if (bits_or != -1ull || bits_and || bits_xor) fail("amoor, amoand, amoxor", bits_or, bits_and);
  barrier();
}

// -------------------------------------------------------------------- queues
// One writer and one reader, with fences: every hart sends to the next one.
#define SIZE 8
static struct {
  LINE vu64 head;
  LINE vu64 tail;
  LINE uint64_t data[SIZE][3];
} ring[HARTS];
static void rings(int hart) {
  int to = (hart + 1) % HARTS;
  uint64_t sent = 0, got = 0;
  barrier();
  while (sent < ROUNDS || got < ROUNDS) {
    if (sent < ROUNDS && ring[to].tail - ring[to].head < SIZE) {
      FENCE(r, w);
      for (int k = 0; k < 3; k++) ring[to].data[sent % SIZE][k] = sent * 10 + k + hart * 100000;
      FENCE(w, w);
      ring[to].tail = ++sent;
    }
    if (got < ROUNDS && ring[hart].tail != got) {
      FENCE(r, r);
      int from = (hart + HARTS - 1) % HARTS;
      for (int k = 0; k < 3; k++)
        if (ring[hart].data[got % SIZE][k] != got * 10 + k + from * 100000) fail("ring", got, ring[hart].data[got % SIZE][k]);
      FENCE(r, w);
      ring[hart].head = ++got;
    }
  }
  barrier();
}

// Many writers and readers: a slot has a number that says whose turn it is.
static struct {
  vu64 turn, value;
} slot[SIZE];
static LINE vu64 enq, deq;
static LINE vu64 taken[HARTS * ROUNDS / 8 + 1];
static void many(int hart) {
  if (hart == 0) for (int i = 0; i < SIZE; i++) slot[i].turn = i;
  barrier();
  for (int i = 0; i < ROUNDS; i++) {
    uint64_t at = enq, turn;
    for (;;) {
      turn = slot[at % SIZE].turn;
      FENCE(r, rw);
      if (turn == at) {
        uint64_t seen = cas(&enq, at, at + 1);
        if (seen == at) break;
        at = seen;
      } else if ((int64_t)(turn - at) < 0) {  // full: take one out, for others may only wait
        break;
      } else at = enq;
    }
    if (turn == at) {
      slot[at % SIZE].value = hart * ROUNDS + i;
      FENCE(rw, w);
      slot[at % SIZE].turn = at + 1;
    } else i--;
    at = deq;
    for (;;) {
      turn = slot[at % SIZE].turn;
      FENCE(r, rw);
      if (turn == at + 1) {
        uint64_t seen = cas(&deq, at, at + 1);
        if (seen == at) break;
        at = seen;
      } else if ((int64_t)(turn - at - 1) < 0) break;  // empty
      else at = deq;
    }
    if (turn == at + 1) {
      uint64_t v = slot[at % SIZE].value;
      FENCE(rw, w);
      slot[at % SIZE].turn = at + SIZE;
      if (v >= HARTS * ROUNDS) fail("queue: bad value", v, at);
      uint64_t old = AMO("amoor.d", &taken[v / 64], 1ull << v % 64);
      if (old >> v % 64 & 1) fail("queue: twice", v, at);
    }
  }
  barrier();
  // The rest
  if (hart == 0) {
    while (deq != enq) {
      uint64_t v = slot[deq % SIZE].value;
      if (taken[v / 64] >> v % 64 & 1) fail("queue: twice", v, deq);
      taken[v / 64] |= 1ull << v % 64;
      deq = deq + 1;
    }
    for (uint64_t v = 0; v < HARTS * ROUNDS; v++) if (!(taken[v / 64] >> v % 64 & 1)) fail("queue: lost", v, enq);
  }
  barrier();
}

// ------------------------------------------------------------- false sharing
// Every hart has its own bytes of the same words, also halves and unaligned words.
static LINE volatile uint8_t bytes[HARTS * 8 + 64];
static void sharing(int hart, uint32_t *seed) {
  uint8_t mine[8] = {0};
  barrier();
  for (int i = 0; i < ROUNDS * 2; i++) {
    uint32_t r = rnd(seed);
    int k = r & 7;
    if (r & 8 && k < 7) {
      int at = k * HARTS + hart;
      bytes[at] = mine[k] = r >> 8;
      bytes[at + HARTS] = mine[k + 1] = r >> 16;
    } else bytes[k * HARTS + hart] = mine[k] = r >> 8;
    k = r >> 24 & 7;
    if (bytes[k * HARTS + hart] != mine[k]) fail("own byte", k, i);
  }
  barrier();
  for (int k = 0; k < 8; k++) if (bytes[k * HARTS + hart] != mine[k]) fail("own byte at the end", k, mine[k]);
  barrier();
}

// One hart reads a line and has AMOs on it, while all others write to it without a
// break. It has to get through. (LR/SC need not: a store by others may always win.)
static LINE vu64 busy[8];
static LINE vu64 reader_done;
static void progress(int hart) {
  for (int reader = 0; reader < HARTS; reader++) {
    barrier();
    if (hart == reader) {
      uint64_t sum = 0;
      for (int i = 0; i < 30; i++) sum += busy[i & 7] + busy[(i + 3) & 7];
      for (int i = 0; i < 5; i++) AMO("amoadd.d", &busy[7], 1);
      busy[6] = sum;
      reader_done = reader + 1;
    } else {
      for (int i = hart; reader_done != (uint64_t)reader + 1; i++) {
        busy[i % 6] = i;
        busy[(i + 1) % 6] = i;
        busy[(i + 2) % 6] = i;
        busy[(i + 3) % 6] = i;
      }
    }
    barrier();
  }
  if (busy[7] != 5 * HARTS) fail("progress", busy[7], 0);
}

// --------------------------------------------------- interrupts and new code
static vu64 calls[HARTS];
void irq(uint64_t cause, uint64_t pc) {
  int hart;
  __asm__ volatile("csrr %0, mhartid" : "=r"(hart));
  if (cause != (1ull << 63 | 3)) fail("trap", cause, pc);
  ((vu32 *)CLINT)[hart] = 0;
  while (((vu32 *)CLINT)[hart]) {
  }
  calls[hart]++;
}
// Registers of a device between accesses to memory, without fences
static LINE vu64 spare[HARTS][32];
static void devices(int hart, uint32_t *seed) {
  vu64 *timer = (vu64 *)(CLINT + 0x4000) + hart;
  for (int i = 0; i < 20; i++) {
    uint64_t v = (uint64_t)rnd(seed) << 32 | ~0xffffull;
    for (int k = 0; k < 32; k += 8) spare[hart][k] = v + k;
    *timer = v;
    uint64_t a = spare[(hart + 1) % HARTS][i & 31], got = *timer;
    spare[hart][1] = got + (a & 0);
    if (got != v || spare[hart][1] != v || spare[hart][24] != v + 24) fail("device", got, v);
  }
  *timer = -1;
}
// Each hart wakes the next one, with a message in memory.
static LINE vu64 mail[HARTS];
static void interrupts(int hart) {
  __asm__ volatile("csrw mie, %0" ::"r"(8));
  barrier();
  for (int round = 1; round <= 5; round++) {
    if (hart) {
      __asm__ volatile("csrci mstatus, 8");
      while (calls[hart] < round) __asm__ volatile("wfi\n csrsi mstatus, 8\n nop\n csrci mstatus, 8");
      if (mail[hart] != 1000 * round + hart) fail("mail", mail[hart], round);
    }
    int to = (hart + 1) % HARTS;
    mail[to] = 1000 * round + to;
    FENCE(w, o);
    if (to) ((vu32 *)CLINT)[to] = 1;
    barrier();
  }
  __asm__ volatile("csrw mie, x0");
}
// Hart 0 changes a function; the others run it after FENCE.I.
static LINE vu32 code[2] = {0x00000513, 0x00008067};  // li a0, 0; ret
static LINE vu64 version;
static void new_code(int hart) {
  barrier();
  for (uint64_t v = 1; v <= 10; v++) {
    if (hart == v % HARTS) {
      code[0] = 0x00000513 | v << 20;
      FENCE(w, w);
      version = v;
    } else {
      while (version != v) {
      }
      FENCE(r, r);
    }
    __asm__ volatile("fence.i");
    uint64_t got = ((uint64_t(*)(void))code)();
    if (got != v) fail("old code", got, v);
    barrier();
  }
}

int main(int hart) {
  uint32_t seed = 12345 + 999 * hart;
  static vu64 seen;
  uint64_t id;
  __asm__ volatile("csrr %0, mhartid" : "=r"(id));
  AMO("amoadd.d", &seen, 1ull << 8 * id);
  barrier();
  if (seen != 0x0101010101010101ull >> (64 - 8 * HARTS)) fail("mhartid", seen, 0);
  uint64_t t[9] = {cycle()};
  counters(hart, &seed), t[1] = cycle();
  locks(hart, &seed), t[2] = cycle();
  rings(hart), t[3] = cycle();
  many(hart), t[4] = cycle();
  sharing(hart, &seed), t[5] = cycle();
  progress(hart), t[6] = cycle();
  devices(hart, &seed), interrupts(hart), t[7] = cycle();
  new_code(hart), t[8] = cycle();
  if (hart == 0) {
    static const char *const name[] = {"counters", "locks", "rings", "queue", "sharing", "progress", "interrupts", "new code"};
    for (int i = 0; i < 8; i++) {
      print(name[i]);
      put(' ');
      number(t[i + 1] - t[i]);
      print(" cycles\n");
    }
    finish(1);
  }
  return 0;
}
