// Host and reference model for the GPU.
//
// usage: Vtb_gpu <program.gbin> [+faults] [+quiet] [+dump=symbol:bytes:file]
//
// The program has a table `launches` of {address, threads, flags}, which ends
// with address 0. Every entry runs on the GPU in turn; its address in the table is the
// argument of the threads. Flag 1: report its speed. Flag 2: every thread writes 1 to
// `result[thread]` if all is well. Flag 4: the host writes new values to the array
// `host` before the start. Flag 8: it copies 64 bytes from `newcode` to `code`.
//
// A model runs next to the hardware. It executes each instruction when the hardware
// completes it, for all threads of the warp, and compares: which threads run, their
// PC, faults, every register written, and in the end the whole memory. It reads and
// writes the memory when the cache accepts the access, so races are no problem.
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fstream>
#include <iterator>
#include <map>
#include <set>
#include <string>
#include <vector>

#include "Vtb_gpu.h"
#include "Vtb_gpu___024root.h"
#include "verilated.h"
extern "C" {
#include "softfloat.h"
}

namespace {
constexpr uint32_t kBase = 0x80000000, kSize = 8u << 20;
std::vector<uint8_t> mem(kSize);
std::map<std::string, uint32_t> symbols;
uint64_t cycle = 0;

[[noreturn]] void die(const std::string& what) {
  std::fflush(stdout);
  std::fprintf(stderr, "FAIL at cycle %llu: %s\n", (unsigned long long)cycle, what.c_str());
  std::exit(1);
}
template <typename... A>
std::string fmt(const char* f, A... a) {
  char b[300];
  std::snprintf(b, sizeof b, f, a...);
  return b;
}
template <typename T>
T get(uint32_t a) {
  T v;
  std::memcpy(&v, &mem.at(a - kBase), sizeof v);
  return v;
}
uint32_t get32(uint32_t a) { return get<uint32_t>(a); }

void load(const char* path) {
  std::ifstream in(path, std::ios::binary);
  std::string magic, name;
  uint32_t base = 0, size = 0, count = 0, at;
  in >> magic >> std::hex >> base >> std::dec >> size >> count;
  if (!in || magic != "GBIN" || base != kBase || size > kSize) die(std::string("cannot load ") + path);
  while (count--) in >> std::hex >> at >> name, symbols[name] = at;
  in.get();
  if (!in.read((char*)mem.data(), size)) die("image too short");
}
uint32_t symbol(const std::string& n) {
  if (!symbols.count(n)) die("no symbol " + n);
  return symbols[n];
}

// ------------------------------------------------------------------- the model
enum { F_NONE, F_FETCH, F_ILLEGAL, F_TARGET, F_LOAD, F_STORE };
struct Thread {
  bool alive = false;
  uint32_t pc = 0, r[64] = {};
  bool p[4] = {true, false, false, false};
  // A register write that the hardware still has to do, and if its value is known yet
  bool wait = false, known = false, any = false;
  uint32_t rd = 0, val = 0;
};
struct Access {
  unsigned warp, mask = 0, size = 0;
  bool store = false;
  uint32_t addr[32], data[32];
};
struct Engine {
  std::vector<std::vector<Thread>> t;
  std::vector<uint32_t> gid;
  std::deque<Access> memory;
};
bool nan(uint32_t v) { return (v & 0x7fffffff) > 0x7f800000; }

struct Model {
  unsigned engines, warps, lanes;
  std::vector<Engine> e;
  std::set<uint32_t> started;
  uint32_t entry = 0, arg = 0, count = 0;
  uint64_t finished = 0;
  uint32_t fault = 0, fault_pc = 0, fault_gid = 0;

  Model(unsigned n, unsigned w, unsigned l) : engines(n), warps(w), lanes(l), e(n) {
    for (auto& x : e) x.t.assign(w, std::vector<Thread>(l)), x.gid.assign(w, 0);
  }
  void launch(uint32_t pc, uint32_t a, uint32_t n) {
    entry = pc, arg = a, count = n, finished = 0, fault = 0;
    started.clear();
  }

  static bool compare(unsigned c, bool lt, bool eq) {
    switch (c) {
      case 0: return eq;
      case 1: return !eq;
      case 2: return lt;
      case 3: return lt || eq;
      case 4: return !lt && !eq;
      default: return !lt;
    }
  }

  // One instruction of one thread. Returns the fault.
  int step(unsigned n, unsigned w, unsigned l, Access& access) {
    Engine& en = e[n];
    Thread& s = en.t[w][l];
    const uint32_t pc = s.pc;
    if (pc - kBase >= kSize) return F_FETCH;
    const uint64_t i = get<uint64_t>(pc);
    const uint32_t hi = i >> 32, op = i & 63, sub = i >> 27 & 7, rd = i >> 9 & 63;
    const bool imm = i >> 30 & 1, memory = op == 40 || op == 41, offset = memory || op == 42;
    if (i >> 31 & 1 || op == 0 || op > 45) return F_ILLEGAL;
    if (!offset && !imm && hi >> 11) return F_ILLEGAL;
    if (imm && (offset || (op >= 30 && op <= 33) || op == 35)) return F_ILLEGAL;
    uint32_t a = s.r[i >> 15 & 63], b = s.r[i >> 21 & 63], c = s.r[hi & 63];
    if (imm) c = b, b = hi;
    else if (!offset) {
      if (hi >> 9 & 1) a &= 0x7fffffff;
      if (hi >> 10 & 1) b &= 0x7fffffff;
      a ^= (hi >> 6 & 1) << 31, b ^= (hi >> 7 & 1) << 31, c ^= (hi >> 8 & 1) << 31;
    }
    const int32_t sa = a, sb = b;
    const float32_t A{a}, B{b};
    softfloat_roundingMode = softfloat_round_near_even;
    bool write = true, any = false, on = s.p[i >> 6 & 3] != (i >> 8 & 1);
    uint32_t v = 0;
    switch (op) {
      case 1: v = imm ? b : a; break;
      case 2: v = s.p[sub & 3] != (sub >> 2) ? a : b; break;
      case 3: v = a + b; break;
      case 4: v = a - b; break;
      case 5: v = a * b; break;
      case 6: v = int64_t(sa) * sb >> 32; break;
      case 7: v = uint64_t(a) * b >> 32; break;
      case 8: v = a * b + c; break;
      case 9: v = a & b; break;
      case 10: v = a | b; break;
      case 11: v = a ^ b; break;
      case 12: v = a << (b & 31); break;
      case 13: v = a >> (b & 31); break;
      case 14: v = sa >> (b & 31); break;
      case 15: v = sa < sb ? a : b; break;
      case 16: v = sa < sb ? b : a; break;
      case 17: v = a < b ? a : b; break;
      case 18: v = a < b ? b : a; break;
      case 19: case 20: case 21: case 22: case 23: case 24: {
        const bool pred = op == 19 || op == 20 || op == 23;
        if (sub > 5 || (pred && (rd == 0 || rd > 3))) return F_ILLEGAL;
        if (op >= 23) v = nan(a) || nan(b) ? sub == 1 : compare(sub, f32_lt(A, B), f32_eq(A, B));
        else v = compare(sub, op & 1 ? sa < sb : a < b, a == b);
        if (pred) {
          if (on) s.p[rd] = v;
          write = false;
        }
        break;
      }
      case 25: v = f32_add(A, B).v; break;
      case 26: v = f32_mul(A, B).v; break;
      case 27: v = f32_mulAdd(A, B, {c}).v; break;
      case 28: case 29: {
        const bool less = f32_lt_quiet(A, B) || (f32_eq(A, B) && a >> 31);
        v = nan(a) && nan(b) ? 0x7fc00000 : nan(a) ? b : nan(b) ? a : less == (op == 28) ? a : b;
        break;
      }
      case 30: case 31:
        if (sub > 3) return F_ILLEGAL;
        v = op == 30 ? f32_to_i32(A, sub, false) : f32_to_ui32(A, sub, false);
        break;
      case 32: v = i32_to_f32(sa).v; break;
      case 33: v = ui32_to_f32(a).v; break;
      case 34: v = f32_div(A, B).v; break;
      case 35: v = f32_sqrt(A).v; break;
      case 36: v = b == 0 ? ~0u : a == 0x80000000 && sb == -1 ? a : uint32_t(sa / sb); break;
      case 37: v = b == 0 ? ~0u : a / b; break;
      case 38: v = b == 0 ? a : a == 0x80000000 && sb == -1 ? 0 : uint32_t(sa % sb); break;
      case 39: v = b == 0 ? a : a % b; break;
      case 40: case 41: {
        if (sub == 3 || sub > (op == 40 ? 5 : 2)) return F_ILLEGAL;
        const uint32_t ad = a + hi, size = 1u << (sub & 3);
        if (on && (ad % size || ad - kBase >= kSize)) return op == 40 ? F_LOAD : F_STORE;
        if (on) {
          access.mask |= 1u << l, access.store = op == 41, access.size = sub;
          access.addr[l] = ad, access.data[l] = b;
        }
        write = op == 40;
        break;
      }
      case 42:
        if (on && hi & 7) return F_TARGET;
        s.pc = on ? pc + hi : pc + 8;
        return F_NONE;
      case 43:
        s.pc = pc + 8;
        if (on) s.alive = false, finished++;
        return F_NONE;
      case 44:
        switch (sub) {
          case 0: v = en.gid[w] + l; break;
          case 1: v = arg; break;
          case 2: v = count; break;
          case 3: v = (n * warps + w) * lanes + l; break;
          case 4: any = true; break;
          default: return F_ILLEGAL;
        }
        break;
      default: write = false;
    }
    s.pc = pc + 8;
    if (write && on) s.r[rd] = v, s.wait = true, s.known = op != 40, s.any = any, s.rd = rd, s.val = v;
    return F_NONE;
  }

  void commit(unsigned n, unsigned w, uint32_t base, uint32_t pc, uint32_t mask, uint32_t bad) {
    Engine& en = e[n];
    auto& th = en.t[w];
    bool any = false;
    for (auto& s : th) any |= s.alive;
    if (!any) {  // a new warp
      if (base % lanes || base >= count || !started.insert(base).second)
        die(fmt("engine %u warp %u starts at thread %u", n, w, base));
      en.gid[w] = base;
      for (unsigned l = 0; l < lanes; l++) {
        th[l].alive = base + l < count;
        th[l].pc = entry;
        for (int k = 1; k < 4; k++) th[l].p[k] = false;
      }
    }
    const std::string who = fmt("engine %u warp %u", n, w);
    if (en.gid[w] != base) die(who + fmt(" has thread %u, not %u", base, en.gid[w]));
    uint32_t low = ~0u, m = 0, f = 0;
    for (auto& s : th) if (s.alive && s.pc < low) low = s.pc;
    for (unsigned l = 0; l < lanes; l++) {
      if (th[l].wait) die(who + fmt(" lane %u: r%u was not written before pc %08x", l, th[l].rd, pc));
      if (th[l].alive && th[l].pc == low) m |= 1u << l;
    }
    if (pc != low || mask != m) die(who + fmt(": pc %08x mask %04x, not pc %08x mask %04x", pc, mask, low, m));
    Access access;
    access.warp = w;
    for (unsigned l = 0; l < lanes; l++) {
      if (!(m >> l & 1)) continue;
      const int c = step(n, w, l, access);
      if (!c) continue;
      f |= 1u << l;
      if (!fault) fault = c, fault_pc = pc, fault_gid = base + l;
      th[l].alive = false;
      finished++;
    }
    if (f != bad) die(who + fmt(" pc %08x (%016llx): faults %04x, not %04x", pc, pc - kBase < kSize ? (unsigned long long)get<uint64_t>(pc) : 0, bad, f));
    if (access.mask) en.memory.push_back(access);
  }

  // The cache accepts an access of these lanes.
  void access(unsigned n, uint32_t mask) {
    if (e[n].memory.empty() || mask & ~e[n].memory.front().mask) die(fmt("engine %u: unexpected memory access", n));
    Access& a = e[n].memory.front();
    for (unsigned l = 0; l < lanes; l++) {
      if (!(mask >> l & 1)) continue;
      uint8_t* p = &mem[a.addr[l] - kBase];
      if (a.store) {
        std::memcpy(p, &a.data[l], 1u << a.size);
        continue;
      }
      Thread& s = e[n].t[a.warp][l];
      uint32_t v = 0;
      std::memcpy(&v, p, 1u << (a.size & 3));
      if (a.size == 0) v = int32_t(int8_t(v));
      if (a.size == 1) v = int32_t(int16_t(v));
      s.r[s.rd] = s.val = v, s.known = true;
    }
    a.mask &= ~mask;
    if (!a.mask) e[n].memory.pop_front();
  }

  void write(unsigned n, unsigned w, unsigned l, uint32_t rd, uint32_t v) {
    Thread& s = e[n].t[w][l];
    if (!s.wait || !s.known || s.rd != rd || (!s.any && s.val != v))
      die(fmt("engine %u warp %u lane %u: r%u = %08x, not r%u = %08x (%d %d), next pc %08x", n, w, l, rd, v, s.rd, s.val,
              s.wait, s.known, s.pc));
    if (s.any) s.r[rd] = v;
    s.wait = false;
  }
};
}  // namespace

int main(int argc, char** argv) {
  VerilatedContext ctx;
  ctx.commandArgs(argc, argv);
  const char* program = nullptr;
  bool faults = false, silent = false;
  std::vector<std::string> dumps;
  for (int i = 1; i < argc; i++) {
    const std::string a = argv[i];
    if (a == "+faults") faults = true;
    else if (a == "+quiet") silent = true;
    else if (a.rfind("+dump=", 0) == 0) dumps.push_back(a.substr(6));
    else if (a[0] != '+') program = argv[i];
  }
  if (!program) die("no program");
  load(program);

  Vtb_gpu top(&ctx);
  auto& hw = top.rootp->tb_gpu__DOT__u_mem__DOT__mem;
  static_assert(sizeof hw == kSize);
  std::memcpy(&hw, mem.data(), kSize);
  auto tick = [&] {
    top.clk = 1, top.eval(), ctx.timeInc(1);
    top.clk = 0, top.eval(), ctx.timeInc(1);
    cycle++;
    if (ctx.gotFinish()) die("assertion");
  };
  top.clk = 0, top.rst_n = 0, top.h_we = 0, top.eval();
  for (int i = 0; i < 5; i++) tick();
  top.rst_n = 1, top.eval();
  auto put = [&](int a, uint32_t v) { top.h_we = 1, top.h_addr = a, top.h_wdata = v, top.eval(), tick(), top.h_we = 0, top.eval(); };
  auto look = [&](int a) { top.h_addr = a, top.eval(); return uint32_t(top.h_rdata); };
  const uint32_t size = look(9);
  Model model(size & 255, size >> 8 & 255, size >> 16 & 255);

  for (uint32_t l = symbol("launches"), n = 0; get32(l); l += 12, n++) {
    const uint32_t count = get32(l + 4), flags = get32(l + 8);
    for (uint32_t i = 0; (flags & 4) && i < count; i++) {
      const uint32_t v = i + 1000 * (n + 1), a = symbol("host") + 4 * i - kBase;
      std::memcpy(&mem.at(a), &v, 4);
      std::memcpy((uint8_t*)&hw + a, &v, 4);
    }
    if (flags & 8) {
      const uint32_t to = symbol("code") - kBase, from = symbol("newcode") - kBase;
      std::memcpy(&mem.at(to), &mem.at(from), 64);
      std::memcpy((uint8_t*)&hw + to, &mem.at(from), 64);
    }
    put(1, get32(l)), put(2, l), put(3, count);
    model.launch(get32(l), l, count);
    put(0, 0);
    if (!top.busy) die("not started");
    uint64_t instrs = 0, active = 0, quiet = 0;
    while (top.busy) {
      quiet++;
      for (unsigned e = 0; e < model.engines; e++) {
        if (top.t_valid >> e & 1) {
          model.commit(e, top.t_warp[e], top.t_gid[e], top.t_pc[e], top.t_mask[e], top.t_fault[e]);
          instrs++, active += __builtin_popcount(top.t_mask[e]), quiet = 0;
        }
        if (top.t_mem[e]) model.access(e, top.t_mem[e]);
        for (unsigned k = 0; k < model.lanes; k++)
          if (top.t_wr[e] >> k & 1) model.write(e, top.t_wr_warp[e], k, top.t_wr_rd[e], top.t_wr_data[e * model.lanes + k]);
      }
      if (quiet > 20000) die("hangs");
      tick();
    }
    if (model.finished != count) die(fmt("%llu of %u threads finished", (unsigned long long)model.finished, count));
    for (auto& e : model.e) {
      if (!e.memory.empty()) die("a memory access is missing");
      for (auto& w : e.t) for (auto& s : w) if (s.wait) die("a register was not written");
    }
    if (std::memcmp(&hw, mem.data(), kSize)) {
      for (uint32_t a = 0; a < kSize; a++)
        if (((uint8_t*)&hw)[a] != mem[a]) die(fmt("memory %08x: %02x, not %02x", a + kBase, ((uint8_t*)&hw)[a], mem[a]));
    }
    if (look(0) >> 1 != model.fault || (model.fault && (look(7) != model.fault_pc || look(8) != model.fault_gid)))
      die(fmt("fault %u at %08x thread %u, not %u at %08x thread %u", look(0) >> 1, look(7), look(8), model.fault,
              model.fault_pc, model.fault_gid));
    if (look(5) != uint32_t(instrs) || look(6) != uint32_t(active)) die("wrong counters");
    if (model.fault && !faults) die(fmt("fault %u at %08x thread %u", model.fault, model.fault_pc, model.fault_gid));
    if (flags & 2)
      for (uint32_t i = 0; i < count; i++)
        if (get32(symbol("result") + 4 * i) != 1) die(fmt("launch %u: result[%u] = %u", n, i, get32(symbol("result") + 4 * i)));
    if ((flags & 1) && !silent)
      std::printf("launch %u: threads %u cycles %u warp-instrs %u instrs %u ipc %.3f lanes %.3f\n", n, count, look(4), look(5),
                  look(6), double(look(6)) / look(4), double(look(6)) / look(5) / model.lanes);
  }
  top.final();
  for (auto& d : dumps) {
    const size_t p = d.find(':'), q = d.find(':', p + 1);
    std::ofstream(d.substr(q + 1), std::ios::binary)
        .write((char*)&mem[symbol(d.substr(0, p)) - kBase], std::stoul(d.substr(p + 1, q - p - 1)));
  }
  std::printf("PASS after %llu cycles\n", (unsigned long long)cycle);
  return 0;
}
