// Reads TestFloat cases from stdin ("a b c result flags", hexadecimal) and runs
// them on the floating-point units.
// usage: Vtb_fpu FUNCTION ROUNDING_MODE     for example: f64_mulAdd 0
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <string>
#include "Vtb_fpu.h"
#include "verilated.h"

struct Op { uint32_t instr; int args; char in, out; bool div; };  // widths: d, s, w, l

static bool decode(const std::string& f, Op& op) {
  size_t cut = f.find('_');
  std::string from = f.substr(0, cut), to = f.substr(cut + 1);
  static const std::map<std::string, int> ints = {{"i32", 0}, {"ui32", 1}, {"i64", 2}, {"ui64", 3}};
  auto width = [](const std::string& t) { return t == "f64" ? 'd' : t == "f32" ? 's' : t[t.size() - 1] == '2' ? 'w' : 'l'; };
  uint32_t d = from == "f64" ? 1u << 25 : 0;
  op.div = false;
  op.in = op.out = width(from);
  auto fp = [](uint32_t funct5, uint32_t rs2 = 0, uint32_t f3 = 0) { return funct5 << 27 | rs2 << 20 | f3 << 12 | 0x53; };
  if (to.substr(0, 3) == "to_") {
    std::string t = to.substr(3);
    op.args = 1;
    op.out = width(t);
    if (ints.count(from)) op.instr = fp(0x1a, ints.at(from)) | (t == "f64" ? 1u << 25 : 0);
    else if (ints.count(t)) op.instr = fp(0x18, ints.at(t)) | d;
    else op.instr = fp(0x08, from == "f64") | (t == "f64" ? 1u << 25 : 0);
    return true;
  }
  static const std::map<std::string, Op> ops = {
      {"add", {fp(0x00), 2, 0, 0, false}},   {"sub", {fp(0x01), 2, 0, 0, false}},
      {"mul", {fp(0x02), 2, 0, 0, false}},   {"div", {fp(0x03), 2, 0, 0, true}},
      {"sqrt", {fp(0x0b), 1, 0, 0, true}},   {"mulAdd", {0x43, 3, 0, 0, false}},
      {"le", {fp(0x14, 0, 0), 2, 0, 'w', false}}, {"lt", {fp(0x14, 0, 1), 2, 0, 'w', false}},
      {"eq", {fp(0x14, 0, 2), 2, 0, 'w', false}}};
  auto it = ops.find(to);
  if (it == ops.end()) return false;
  char in = op.in;
  op = it->second;
  op.instr |= d;
  op.in = in;
  if (!op.out) op.out = in;
  return true;
}

static uint64_t widen(uint64_t x, char w) {
  if (w == 's') return x | 0xffffffff00000000ull;
  if (w == 'w') return (uint64_t)(int64_t)(int32_t)x;
  return x;
}

struct Case { uint64_t x[3], want; unsigned flags; uint32_t instr; };

static bool next(Case& k, const Op& op) {
  static char line[256];
  if (!fgets(line, sizeof line, stdin)) return false;
  char* p = line;
  memset(k.x, 0, sizeof k.x);
  for (int i = 0; i < op.args; i++) k.x[i] = widen(strtoull(p, &p, 16), op.in);
  k.want = widen(strtoull(p, &p, 16), op.out);
  k.flags = strtoul(p, &p, 16);
  k.instr = op.instr;
  if (op.args == 3) {
    // Use FMSUB, FNMSUB and FNMADD too, on operands with the opposite sign.
    static unsigned n;
    uint32_t variant = n++ & 3;
    uint64_t sign = op.in == 'd' ? 1ull << 63 : 1ull << 31;
    k.instr |= variant << 2;
    if (variant & 1) k.x[2] ^= sign;
    if (variant & 2) k.x[0] ^= sign;
  }
  return true;
}

int main(int argc, char** argv) {
  Op op;
  if (argc != 3 || !decode(argv[1], op)) return fprintf(stderr, "unknown function\n"), 2;
  int rm = atoi(argv[2]);
  Vtb_fpu t;
  uint64_t n = 0, bad = 0;
  auto tick = [&] { t.clk = 0; t.eval(); t.clk = 1; t.eval(); };
  auto check = [&](const Case& k, uint64_t got, unsigned flags) {
    n++;
    if (got == k.want && flags == k.flags) return;
    if (bad++ < 5)
      printf("%s rm %d: %016lx %016lx %016lx gives %016lx %02x, expected %016lx %02x\n", argv[1], rm,
             k.x[0], k.x[1], k.x[2], got, flags, k.want, k.flags);
  };
  t.rst_n = 0; t.div_start = 0; t.start = 0; tick(); t.rst_n = 1;
  t.instr = op.instr; t.rm = rm;
  Case k, pipe[5];
  if (op.div && !t.serial) {
    while (next(k, op)) {
      t.a = k.x[0]; t.b = k.x[1]; t.div_start = 1;
      tick();
      t.div_start = 0; t.a = ~k.x[0]; t.b = ~k.x[1];
      for (int i = 0; !t.div_done; i++) { tick(); if (i > 200) return puts("division hangs"), 1; }
      check(k, t.div_result, t.div_flags);
      tick();
    }
  } else if (t.serial) {
    while (next(k, op)) {
      t.a = k.x[0]; t.b = k.x[1]; t.c = k.x[2]; t.instr = k.instr; t.start = 1;
      tick();
      t.start = 0; t.a = ~k.x[0]; t.b = ~k.x[1]; t.c = ~k.x[2]; t.instr = ~k.instr;
      for (int i = 0; !t.done; i++) { tick(); if (i > 100) return puts("the unit hangs"), 1; }
      check(k, t.result, t.flags);
    }
  } else {
    bool more = true, full[5] = {};
    for (int i = 0; more || full[0] || full[1] || full[2] || full[3] || full[4]; i = (i + 1) % 5) {
      // The inputs of five cycles ago arrive now.
      if (full[i]) check(pipe[i], t.result, t.flags);
      more = more && next(pipe[i], op);
      full[i] = more;
      if (more) { t.a = pipe[i].x[0]; t.b = pipe[i].x[1]; t.c = pipe[i].x[2]; t.instr = pipe[i].instr; }
      tick();
    }
  }
  printf("%s rm %d: %lu cases, %lu wrong\n", argv[1], rm, n, bad);
  return bad || !n;
}
