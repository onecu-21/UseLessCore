// Reads TestFloat cases from stdin ("a b c result flags") and runs them on the
// floating-point units of the GPU. The flags are ignored: the GPU has none.
// usage: Vtb_gfpu FUNCTION ROUNDING_MODE
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <string>
#include "Vtb_gfpu.h"
#include "verilated.h"

int main(int argc, char** argv) {
  if (argc != 3) return 2;
  const std::string f = argv[1];
  const unsigned rm = atoi(argv[2]);
  // fop_t from the top: add mul neg_p neg_c sgnj minmax mv cvt unsigned raw rm f3
  unsigned op = rm << 3 | rm, f2x = 0;
  int args = 2;
  bool div = false, sqrt = false, integer = false;
  auto flag = [&](int i) { op |= 1u << (15 - i); };
  if (f == "f32_add") flag(0);
  else if (f == "f32_sub") flag(0), flag(3);
  else if (f == "f32_mul") flag(1);
  else if (f == "f32_mulAdd") args = 3;
  else if (f == "f32_div") div = true;
  else if (f == "f32_sqrt") div = sqrt = true, args = 1;
  else if (f == "i32_to_f32") flag(7), args = 1;
  else if (f == "ui32_to_f32") flag(7), flag(8), args = 1;
  else if (f == "f32_to_i32") integer = true, args = 1;
  else if (f == "f32_to_ui32") integer = true, flag(8), args = 1;
  else if (f == "f32_eq") integer = true, f2x = 1, op = 2;
  else if (f == "f32_lt") integer = true, f2x = 1, op = 1;
  else if (f == "f32_le") integer = true, f2x = 1, op = 0;
  else return fprintf(stderr, "unknown function\n"), 2;

  struct Case { uint32_t x[3], want; };
  std::deque<Case> wait;
  Vtb_gfpu t;
  uint64_t n = 0, bad = 0;
  auto check = [&](const Case& k, uint32_t got) {
    n++;
    if (got != k.want && bad++ < 5)
      printf("%s rm %u: %08x %08x %08x gives %08x, expected %08x\n", argv[1], rm, k.x[0], k.x[1], k.x[2], got, k.want);
  };
  t.rst_n = 0, t.clk = 0, t.eval(), t.rst_n = 1, t.op = op, t.f2x_op = f2x, t.div_sqrt = sqrt, t.eval();
  char line[256];
  bool more = true;
  for (int idle = 0; more || !wait.empty();) {
    t.start = t.div_start = 0;
    if (more && (!div || wait.empty())) {
      more = fgets(line, sizeof line, stdin);
      if (more) {
        Case k = {};
        char* p = line;
        for (int i = 0; i < args; i++) k.x[i] = strtoul(p, &p, 16);
        k.want = strtoul(p, &p, 16);
        t.a = k.x[0], t.b = k.x[1], t.c = k.x[2];
        if (integer) {
          t.eval();
          check(k, t.int_result);
          continue;
        }
        (div ? t.div_start : t.start) = 1;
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
