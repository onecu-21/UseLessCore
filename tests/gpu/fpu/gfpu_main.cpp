// Reads TestFloat cases from stdin ("a b c result flags") and runs them on the
// arithmetic units of the GPU. The flags are ignored: the GPU has none.
// usage: Vtb_gfpu FUNCTION ROUNDING_MODE
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <map>
#include <string>
#include "Vtb_gfpu.h"
#include "verilated.h"

int main(int argc, char** argv) {
  if (argc != 3) return 2;
  const std::string f = argv[1];
  const unsigned rm = atoi(argv[2]);
  struct Op { unsigned op, sub, args; };
  const std::map<std::string, Op> ops = {
      {"f32_add", {25, 0, 2}}, {"f32_sub", {25, 0, 2}}, {"f32_mul", {26, 0, 2}}, {"f32_mulAdd", {27, 0, 3}},
      {"f32_div", {34, 0, 2}}, {"f32_sqrt", {35, 0, 1}}, {"i32_to_f32", {32, 0, 1}}, {"ui32_to_f32", {33, 0, 1}},
      {"f32_to_i32", {30, rm, 1}}, {"f32_to_ui32", {31, rm, 1}}, {"f32_eq", {24, 0, 2}}, {"f32_lt", {24, 2, 2}}, {"f32_le", {24, 3, 2}}};
  if (!ops.count(f) || (rm && f.rfind("f32_to_", 0))) return fprintf(stderr, "cannot test this\n"), 2;
  const Op op = ops.at(f);
  const bool div = op.op == 34 || op.op == 35;

  struct Case { uint32_t x[3], want; };
  std::deque<Case> wait;
  Vtb_gfpu t;
  uint64_t n = 0, bad = 0;
  auto check = [&](const Case& k, uint32_t got) {
    n++;
    if (got != k.want && bad++ < 5)
      printf("%s rm %u: %08x %08x %08x gives %08x, expected %08x\n", argv[1], rm, k.x[0], k.x[1], k.x[2], got, k.want);
  };
  t.rst_n = 0, t.clk = 0, t.eval(), t.rst_n = 1, t.instr = op.op | op.sub << 27, t.eval();
  if (t.illegal) return puts("illegal"), 1;
  char line[256];
  bool more = true;
  for (int idle = 0; more || !wait.empty();) {
    t.start = 0;
    if (more && (!div || wait.empty())) {
      more = fgets(line, sizeof line, stdin);
      if (more) {
        Case k = {};
        char* p = line;
        for (unsigned i = 0; i < op.args; i++) k.x[i] = strtoul(p, &p, 16);
        k.want = strtoul(p, &p, 16);
        t.a = k.x[0], t.b = f == "f32_sub" ? k.x[1] ^ 0x80000000 : k.x[1], t.c = k.x[2];
        t.start = 1;
        wait.push_back(k);
      }
    }
    t.clk = 1, t.eval(), t.clk = 0, t.eval();
    if (t.done) check(wait.front(), t.result), wait.pop_front(), idle = 0;
    else if (++idle > 200 && !wait.empty()) return puts("hangs"), 1;
  }
  printf("%s rm %u: %lu cases, %lu wrong\n", argv[1], rm, n, bad);
  return bad || !n;
}
