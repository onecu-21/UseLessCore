// Litmus tests: a few accesses on two to four harts, again and again with other
// harts, addresses, delays and cache contents. For each test there is one outcome
// that would show that accesses took effect in another order.
//
//   NEVER    RVWMO forbids it
//   PROMISE  RVWMO allows it, but in these cores loads are always in order, and
//            before later stores
//   MAY      allowed. How often it appears tells whether the test is sharp.
//
// Harts that have no part in a test write to other words of the same lines.
#include "soc.h"

#ifndef ROUNDS
#define ROUNDS 320
#endif

// a0, a1, a2: the variables x, y, z; a3: results; a4: a large number; a5: 1, but
// the core does not know. LATE makes the address of the next access come late.
typedef void body_t(vu64 *x, vu64 *y, vu64 *z, uint64_t *r, uint64_t big, uint64_t one);
#define BODY(name, code) \
  __attribute__((naked)) static void name(vu64 *x, vu64 *y, vu64 *z, uint64_t *r, uint64_t big, uint64_t one) { \
    __asm__(".option push\n.option norvc\nli t1, 1\nli t2, 2\nli t3, 0\nli t4, 0\n" code                       \
            "\nsd t3, 0(a3)\nsd t4, 8(a3)\nret\n.option pop"); \
  }
#define LATE(reg) "div t0, a4, a5\nand t0, t0, x0\nadd " reg ", " reg ", t0\n"
#define W(v, p) "sd t" #v ", 0(" p ")\n"
#define R(n, p) "ld t" #n ", 0(" p ")\n"
#define F(p, s) "fence " #p "," #s "\n"
#define X "a0"
#define Y "a1"
#define Z "a2"

BODY(w_x, W(1, X))
BODY(w_y, W(1, Y))
BODY(w2_x, W(2, X))
BODY(mp_w, W(1, X) W(1, Y))
BODY(mp_w_f, W(1, X) F(w, w) W(1, Y))
BODY(mp_w_tso, W(1, X) "fence.tso\n" W(1, Y))
BODY(mp_w_rl, W(1, X) "amoswap.d.rl x0, t1, (a1)\n")
BODY(mp_w_scrl, W(1, X) "1: lr.d t0, (a1)\nsc.d.rl t0, t1, (a1)\nbnez t0, 1b\n")
BODY(mp_r, LATE(Y) R(3, Y) R(4, X))
BODY(mp_r_f, LATE(Y) R(3, Y) F(r, r) R(4, X))
BODY(mp_r_tso, LATE(Y) R(3, Y) "fence.tso\n" R(4, X))
BODY(mp_r_aq, "lr.d.aq t3, (a1)\n" R(4, X))
BODY(mp_r_amoaq, "amoor.d.aq t3, x0, (a1)\n" R(4, X))
BODY(mp_r_addr, R(3, Y) "and t0, t3, x0\nadd a0, a0, t0\n" R(4, X))
BODY(mp_r_ctrl, R(3, Y) "beqz t3, 1f\nfence.i\n1:" R(4, X))
BODY(sb_x, W(1, X) R(3, Y))
BODY(sb_y, W(1, Y) R(3, X))
BODY(sb_x_f, W(1, X) F(rw, rw) R(3, Y))
BODY(sb_y_f, W(1, Y) F(rw, rw) R(3, X))
BODY(sb_x_wr, W(1, X) F(w, r) R(3, Y))
BODY(sb_y_wr, W(1, Y) F(w, r) R(3, X))
BODY(sb_x_tso, W(1, X) "fence.tso\n" R(3, Y))
BODY(sb_y_tso, W(1, Y) "fence.tso\n" R(3, X))
BODY(sb_x_amo, "amoswap.d.aqrl x0, t1, (a0)\n" R(3, Y))
BODY(sb_y_amo, "amoswap.d.aqrl x0, t1, (a1)\n" R(3, X))
BODY(sb_x_two, W(1, Z) W(1, X) F(w, r) R(3, Y))
BODY(lb_x, LATE(X) R(3, X) W(1, Y))
BODY(lb_y, LATE(Y) R(3, Y) W(1, X))
BODY(lb_x_f, LATE(X) R(3, X) F(r, w) W(1, Y))
BODY(lb_y_f, LATE(Y) R(3, Y) F(r, w) W(1, X))
BODY(corr, "mv a1, a0\n" LATE(X) R(3, X) R(4, Y))
BODY(cowr, W(1, X) R(3, X))
BODY(own_r, W(1, X) LATE(Y) R(3, Y) F(r, r) R(4, X))
BODY(own_f, W(1, X) W(1, Z) F(rw, rw) R(3, Y) R(4, X))
BODY(own_w, W(2, X) F(w, w) W(1, Y))
BODY(r_y, W(2, Y) F(rw, rw) R(3, X))
BODY(s_x, W(2, X) F(w, w) W(1, Y))
BODY(s_y, LATE(Y) R(3, Y) F(r, w) W(1, X))
BODY(s_y_data, R(3, Y) "and t0, t3, x0\nadd t1, t1, t0\n" W(1, X))
BODY(ww_x, W(1, X) W(2, Y))
BODY(ww_y, W(1, Y) W(2, X))
BODY(ww_x_f, W(1, X) F(w, w) W(2, Y))
BODY(ww_y_f, W(1, Y) F(w, w) W(2, X))
BODY(wrc_1, R(3, X) F(r, w) W(1, Y))
BODY(isa2_1, R(3, Y) F(r, w) W(1, Z))
BODY(isa2_2, LATE(Z) R(3, Z) F(r, r) R(4, X))
BODY(iriw_x, LATE(X) R(3, X) F(r, r) R(4, Y))
BODY(iriw_x_po, LATE(X) R(3, X) R(4, Y))
BODY(iriw_y_po, LATE(Y) R(3, Y) R(4, X))
BODY(lrsc, "lr.d t3, (a0)\nsc.d t4, t1, (a0)\n")
BODY(lrsc_w, "lr.d t3, (a0)\nsd t2, 16(a0)\nld t0, 8(a0)\nsc.d t4, t1, (a0)\n")
BODY(lrsc_f, "ld t0, 8(a0)\nlr.d t3, (a0)\nfence rw, rw\nsc.d t4, t1, (a0)\n")

// r[thread][n], and the values of x, y, z at the end
typedef uint64_t res_t[4][8];
#define OUT(name, cond) \
  static int name(res_t r, uint64_t x, uint64_t y) { return (void)x, (void)y, (cond); }
OUT(is_mp, r[1][0] == 1 && r[1][1] == 0)
OUT(is_sb, r[0][0] == 0 && r[1][0] == 0)
OUT(is_lb, r[0][0] == 1 && r[1][0] == 1)
OUT(is_cowr, r[0][0] == 0)
OUT(is_own, r[0][0] == 1 && r[0][1] == 1 && x == 2)
OUT(is_r, r[1][0] == 0 && y == 2)
OUT(is_s, r[1][0] == 1 && x == 2)
OUT(is_ww, x == 1 && y == 1)
OUT(is_wrc, r[1][0] == 1 && r[2][0] == 1 && r[2][1] == 0)
OUT(is_iriw, r[2][0] == 1 && r[2][1] == 0 && r[3][0] == 1 && r[3][1] == 0)
OUT(is_rwc, r[1][0] == 1 && r[1][1] == 0 && r[2][0] == 0)
OUT(is_lrsc, r[0][1] == 0 && r[0][0] == 0 && x == 1)

enum { NEVER, PROMISE, MAY };
typedef int out_t(res_t, uint64_t, uint64_t);
static const struct {
  const char *name;
  int kind, threads;
  out_t *out;
  body_t *body[4];
} tests[] = {
    {"MP", MAY, 2, is_mp, {mp_w, mp_r}},
    {"MP+w.w+po", PROMISE, 2, is_mp, {mp_w_f, mp_r}},
    {"MP+w.w+r.r", NEVER, 2, is_mp, {mp_w_f, mp_r_f}},
    {"MP+w.w+addr", NEVER, 2, is_mp, {mp_w_f, mp_r_addr}},
    {"MP+w.w+ctrl.i", PROMISE, 2, is_mp, {mp_w_f, mp_r_ctrl}},
    {"MP+tso+tso", NEVER, 2, is_mp, {mp_w_tso, mp_r_tso}},
    {"MP+amo.rl+lr.aq", NEVER, 2, is_mp, {mp_w_rl, mp_r_aq}},
    {"MP+sc.rl+amo.aq", NEVER, 2, is_mp, {mp_w_scrl, mp_r_amoaq}},
    {"SB", MAY, 2, is_sb, {sb_x, sb_y}},
    {"SB+tso+tso", MAY, 2, is_sb, {sb_x_tso, sb_y_tso}},
    {"SB+rw.rw+rw.rw", NEVER, 2, is_sb, {sb_x_f, sb_y_f}},
    {"SB+w.r+w.r", NEVER, 2, is_sb, {sb_x_wr, sb_y_wr}},
    {"SB+amo.aqrl+amo.aqrl", NEVER, 2, is_sb, {sb_x_amo, sb_y_amo}},
    {"SB+2w+w.r", NEVER, 2, is_sb, {sb_x_two, sb_y_wr}},
    {"LB", PROMISE, 2, is_lb, {lb_x, lb_y}},
    {"LB+r.w+r.w", NEVER, 2, is_lb, {lb_x_f, lb_y_f}},
    {"CoRR", NEVER, 2, is_mp, {w_x, corr}},
    {"CoWR", NEVER, 2, is_cowr, {cowr, w2_x}},
    {"MP+own store+r.r", NEVER, 2, is_own, {own_r, own_w}},
    {"MP+own store+rw.rw", NEVER, 2, is_own, {own_f, own_w}},
    {"R+w.w+rw.rw", NEVER, 2, is_r, {mp_w_f, r_y}},
    {"S+w.w+r.w", NEVER, 2, is_s, {s_x, s_y}},
    {"S+w.w+data", NEVER, 2, is_s, {s_x, s_y_data}},
    {"2+2W", MAY, 2, is_ww, {ww_x, ww_y}},
    {"2+2W+w.w+w.w", NEVER, 2, is_ww, {ww_x_f, ww_y_f}},
    {"LR/SC+w", NEVER, 2, is_lrsc, {lrsc, w2_x}},
    {"LR/SC+own store+w", NEVER, 2, is_lrsc, {lrsc_w, w2_x}},
    {"LR/SC+fence+w", NEVER, 2, is_lrsc, {lrsc_f, w2_x}},
#if HARTS >= 3
    {"WRC+r.w+r.r", NEVER, 3, is_wrc, {w_x, wrc_1, mp_r_f}},
    {"ISA2+w.w+r.w+r.r", NEVER, 3, is_wrc, {mp_w_f, isa2_1, isa2_2}},
    {"RWC+r.r+w.r", NEVER, 3, is_rwc, {w_x, iriw_x, sb_y_wr}},
#endif
#if HARTS >= 4
    {"IRIW+po+po", PROMISE, 4, is_iriw, {w_x, w_y, iriw_x_po, iriw_y_po}},
    {"IRIW+r.r+r.r", NEVER, 4, is_iriw, {w_x, w_y, iriw_x, mp_r_f}},
#endif
};
#define TESTS (sizeof tests / sizeof tests[0])

// The variables of BATCH runs are set up together. Then every run starts at its own
// time, for all harts see the same clock.
#define BATCH 32
#define SLOT 320
static LINE vu64 mem[HARTS][BATCH][3][8];
static LINE res_t res[HARTS][BATCH];
static LINE uint64_t count[HARTS][TESTS];  // by group
static LINE vu64 start;
static vu64 one = 1;

static inline uint64_t now(void) {
  uint64_t t;
  __asm__ volatile("rdtime %0" : "=r"(t));
  return t;
}

// Lines of a run: neighbours, or in the same bank, or with other variables in between
static vu64 *place(int group, int run, int var, uint32_t c) {
  int word = c & 3, line = c & 4 ? var * BATCH + run : run * 3 + var;
  if (c & 8) line = (line * 8 + line / (3 * BATCH / 8)) % (3 * BATCH);
  return &mem[group][0][0][0] + 8 * line + word;
}

int main(int hart) {
  uint64_t warm = 0, late = 0;
  for (unsigned t = 0; t < TESTS; t++) {
    int n = tests[t].threads;
    uint32_t common = 0x12345 + 77 * t, own = 0x777 + 991 * hart + t;
    for (int i = 0; i < 8; i++) rnd(&common), rnd(&own);
    for (int round = 0; round < ROUNDS; round += BATCH) {
      // The same on all harts: who plays which part, and where
      int order[HARTS], me = 0;
      for (int i = 0; i < HARTS; i++) order[i] = i;
      for (int i = HARTS - 1; i > 0; i--) {
        int k = rnd(&common) % (i + 1), v = order[i];
        order[i] = order[k];
        order[k] = v;
      }
      while (order[me] != hart) me++;
      int group = me / n, part = me % n, plays = group < HARTS / n;
      uint32_t c = rnd(&common);
      if (!plays) group = c % (HARTS / n);
      if (plays)  // The one that sets a variable to 0 may keep its line.
        for (int i = 0; i < BATCH; i++)
          for (int v = 0; v < 3; v++)
            if ((i + v) % n == part) *place(group, i, v, c) = 0;
      uint64_t uno = one;
      barrier();
      if (hart == 0) start = now() + 300;
      barrier();
      uint64_t at = start;
      for (int i = 0; i < BATCH; i++, at += SLOT) {
        uint32_t o = rnd(&own);
        vu64 *var[3];
        for (int v = 0; v < 3; v++) var[v] = place(group, i, v, c);
        for (int v = 0; v < 3; v++) if (o >> v & 1) warm += *var[v];
        FENCE(rw, rw);
        late += now() > at + 160;
        uint64_t go = at + 160 + (o >> 8 & ((4 << (o >> 14 & 3)) - 1));  // up to 3, 7, 15 or 31 cycles apart
        while (now() < go) {
        }
        if (plays) {
          tests[t].body[part](var[0], var[1], var[2], res[group][i][part], 0x7fffffffffffffff, uno);
        } else {
          for (int k = 0; k < 4; k++) {
            int v = rnd(&own) % 3;
            if (o >> 16 & 1) var[v][3] = k;  // false sharing
            else AMO("amoadd.d", &var[v][3], 1);
          }
        }
      }
      barrier();
      if (plays && part == 0)
        for (int i = 0; i < BATCH; i++)
          count[group][t] += tests[t].out(res[group][i], *place(group, i, 0, c), *place(group, i, 1, c));
      barrier();
    }
  }
  barrier();
  if (hart == 0) {
    int bad = 0;
    for (unsigned t = 0; t < TESTS; t++) {
      uint64_t sum = 0;
      for (int g = 0; g < HARTS; g++) sum += count[g][t];
      if (tests[t].kind != MAY && sum) bad = 1, print("FORBIDDEN ");
      print(tests[t].name);
      print(tests[t].kind == MAY ? " (may): " : ": ");
      number(sum);
      put('/');
      number((ROUNDS + BATCH - 1) / BATCH * BATCH * (HARTS / tests[t].threads));
      put('\n');
    }
    print("late starts of hart 0: "), number(late), put('\n');
    finish(bad ? 3 : 1);
  }
  return warm;
}

void irq(uint64_t cause, uint64_t pc) { fail("trap", cause, pc); }
