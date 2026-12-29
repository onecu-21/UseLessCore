// Host and reference model for the GPU.
//
// usage: Vtb_gpu <program.elf> [+faults] [+quiet] [+dump=symbol:bytes:file]
//
// The program has a table `launches` of {function, threads, flags}, which ends
// with function 0. Every entry runs on the GPU in turn. Flag 1: report its speed.
// Flag 2: every thread writes 1 to `result[thread]` if all is well. Flag 4: the
// host writes new values to the array `host` before the start.
//
// A model runs next to the hardware. It executes each instruction when the
// hardware completes it, for all threads of the warp, and compares: which threads
// run, their PC, faults, every register written, and in the end the whole memory.
// The model has the same order of memory accesses, so races are no problem.
#include <elf.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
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
uint32_t get32(uint32_t a) {
  uint32_t v;
  std::memcpy(&v, &mem.at(a - kBase), 4);
  return v;
}

void load_elf(const char* path) {
  std::ifstream in(path, std::ios::binary);
  const std::vector<char> f((std::istreambuf_iterator<char>(in)), {});
  Elf32_Ehdr eh;
  if (f.size() < sizeof eh) die(std::string("cannot read ") + path);
  std::memcpy(&eh, f.data(), sizeof eh);
  if (eh.e_ident[EI_CLASS] != ELFCLASS32 || eh.e_machine != EM_RISCV) die("not a 32-bit RISC-V ELF");
  for (int i = 0; i < eh.e_phnum; i++) {
    Elf32_Phdr ph;
    std::memcpy(&ph, &f.at(eh.e_phoff + i * eh.e_phentsize), sizeof ph);
    if (ph.p_type != PT_LOAD || ph.p_memsz == 0) continue;
    if (ph.p_paddr < kBase || ph.p_paddr - kBase + uint64_t(ph.p_memsz) > kSize) die("segment does not fit");
    if (ph.p_filesz) std::memcpy(&mem[ph.p_paddr - kBase], &f.at(ph.p_offset), ph.p_filesz);
  }
  for (int i = 0; i < eh.e_shnum; i++) {
    Elf32_Shdr sh, st;
    std::memcpy(&sh, &f.at(eh.e_shoff + i * eh.e_shentsize), sizeof sh);
    if (sh.sh_type != SHT_SYMTAB) continue;
    std::memcpy(&st, &f.at(eh.e_shoff + sh.sh_link * eh.e_shentsize), sizeof st);
    for (uint32_t s = 0; s < sh.sh_size; s += sizeof(Elf32_Sym)) {
      Elf32_Sym sym;
      std::memcpy(&sym, &f.at(sh.sh_offset + s), sizeof sym);
      symbols[&f.at(st.sh_offset + sym.st_name)] = sym.st_value;
    }
  }
}
uint32_t symbol(const std::string& n) {
  if (!symbols.count(n)) die("no symbol " + n);
  return symbols[n];
}

// ------------------------------------------------------------------- the model
enum { F_NONE, F_FETCH, F_ILLEGAL, F_TARGET, F_LOAD, F_STORE };
struct Thread {
  bool alive = false;
  uint32_t pc = 0, x[64] = {};    // the floating-point registers are 32 to 63
  bool wait = false, any = false;  // a register write that the hardware still has to do
  uint32_t rd = 0, val = 0;
};
struct Model {
  unsigned lanes, warps;
  std::vector<std::vector<Thread>> t;
  std::vector<uint32_t> gid;
  std::set<uint32_t> started;
  uint32_t entry = 0, arg = 0, count = 0;
  uint64_t finished = 0;
  uint32_t fault = 0, fault_pc = 0, fault_gid = 0;

  Model(unsigned w, unsigned l) : lanes(l), warps(w), t(w, std::vector<Thread>(l)), gid(w) {}

  void launch(uint32_t e, uint32_t a, uint32_t n) {
    entry = e, arg = a, count = n, finished = 0, fault = 0;
    started.clear();
  }

  // One instruction of one thread. Returns the fault.
  int step(unsigned w, unsigned l) {
    Thread& s = t[w][l];
    const uint32_t pc = s.pc;
    if (pc - kBase >= kSize) return F_FETCH;
    const uint32_t i = get32(pc);
    const uint32_t f3 = i >> 12 & 7, f7 = i >> 25, rd = i >> 7 & 31;
    const uint32_t a = s.x[i >> 15 & 31], b = s.x[i >> 20 & 31];
    const int32_t sa = a, sb = b, imm = int32_t(i) >> 20;
    uint32_t next = pc + 4, v = 0;
    bool wr = true, any = false;
    unsigned dest = rd;
    const uint32_t fa = s.x[32 + (i >> 15 & 31)], fb = s.x[32 + (i >> 20 & 31)], fc = s.x[32 + (i >> 27)];
    const float32_t A{fa}, B{fb};
    const uint32_t rm = f3 == 7 ? 0 : f3, neg = 1u << 31;
    softfloat_roundingMode = rm;
    auto nan = [](uint32_t v) { return (v & 0x7fffffff) > 0x7f800000; };
    switch (i & 127) {
      case 0x37: v = i & ~0xfffu; break;
      case 0x17: v = pc + (i & ~0xfffu); break;
      case 0x6f:
        v = pc + 4;
        next = pc + ((int32_t(i) >> 31 << 20) | (i & 0xff000) | (i >> 9 & 0x800) | (i >> 20 & 0x7fe));
        break;
      case 0x67:
        if (f3) return F_ILLEGAL;
        v = pc + 4;
        next = (a + imm) & ~1u;
        break;
      case 0x63: {
        bool c;
        switch (f3) {
          case 0: c = a == b; break;
          case 1: c = a != b; break;
          case 4: c = sa < sb; break;
          case 5: c = sa >= sb; break;
          case 6: c = a < b; break;
          case 7: c = a >= b; break;
          default: return F_ILLEGAL;
        }
        if (c) next = pc + ((int32_t(i) >> 31 << 12) | (i << 4 & 0x800) | (i >> 20 & 0x7e0) | (i >> 7 & 0x1e));
        wr = false;
        break;
      }
      case 0x03: {
        const uint32_t ad = a + imm, n = 1u << (f3 & 3);
        if (f3 == 3 || f3 > 5) return F_ILLEGAL;
        if (ad % n || ad - kBase >= kSize) return F_LOAD;
        std::memcpy(&v, &mem[ad - kBase], n);
        if (f3 == 0) v = int32_t(int8_t(v));
        if (f3 == 1) v = int32_t(int16_t(v));
        break;
      }
      case 0x23: {
        const uint32_t ad = a + ((int32_t(i) >> 25 << 5) | rd), n = 1u << f3;
        if (f3 > 2) return F_ILLEGAL;
        if (ad % n || ad - kBase >= kSize) return F_STORE;
        std::memcpy(&mem[ad - kBase], &b, n);
        wr = false;
        break;
      }
      case 0x13:
      case 0x33: {
        const bool reg = i & 0x20;
        const uint32_t o = reg ? b : uint32_t(imm);
        if (reg && f7 == 1) {
          switch (f3) {
            case 0: v = a * b; break;
            case 1: v = int64_t(sa) * sb >> 32; break;
            case 2: v = int64_t(sa) * int64_t(uint64_t(b)) >> 32; break;
            case 3: v = uint64_t(a) * b >> 32; break;
            case 4: v = b == 0 ? ~0u : (a == 0x80000000 && sb == -1) ? a : uint32_t(sa / sb); break;
            case 5: v = b == 0 ? ~0u : a / b; break;
            case 6: v = b == 0 ? a : (a == 0x80000000 && sb == -1) ? 0 : uint32_t(sa % sb); break;
            default: v = b == 0 ? a : a % b;
          }
          break;
        }
        const bool alt = f7 == 0x20;
        if ((reg || f3 == 1 || f3 == 5) && f7 != 0 && !(alt && (f3 == 5 || (f3 == 0 && reg)))) return F_ILLEGAL;
        switch (f3) {
          case 0: v = reg && alt ? a - o : a + o; break;
          case 1: v = a << (o & 31); break;
          case 2: v = sa < int32_t(o); break;
          case 3: v = a < o; break;
          case 4: v = a ^ o; break;
          case 5: v = alt ? uint32_t(sa >> (o & 31)) : a >> (o & 31); break;
          case 6: v = a | o; break;
          default: v = a & o;
        }
        break;
      }
      case 0x07: {
        const uint32_t ad = a + imm;
        if (f3 != 2) return F_ILLEGAL;
        if (ad % 4 || ad - kBase >= kSize) return F_LOAD;
        v = get32(ad);
        dest = 32 + rd;
        break;
      }
      case 0x27: {
        const uint32_t ad = a + ((int32_t(i) >> 25 << 5) | rd);
        if (f3 != 2) return F_ILLEGAL;
        if (ad % 4 || ad - kBase >= kSize) return F_STORE;
        std::memcpy(&mem[ad - kBase], &fb, 4);
        wr = false;
        break;
      }
      case 0x43: case 0x47: case 0x4b: case 0x4f:
        if (rm > 4 || (f7 & 3)) return F_ILLEGAL;
        v = f32_mulAdd({fa ^ (i & 8 ? neg : 0)}, B, {fc ^ (i & 4 ? neg : 0)}).v;
        dest = 32 + rd;
        break;
      case 0x53: {
        const uint32_t r2 = i >> 20 & 31;
        dest = 32 + rd;
        switch (f7) {
          case 0x00: if (rm > 4) return F_ILLEGAL; v = f32_add(A, B).v; break;
          case 0x04: if (rm > 4) return F_ILLEGAL; v = f32_sub(A, B).v; break;
          case 0x08: if (rm > 4) return F_ILLEGAL; v = f32_mul(A, B).v; break;
          case 0x0c: if (rm > 4) return F_ILLEGAL; v = f32_div(A, B).v; break;
          case 0x2c: if (rm > 4 || r2) return F_ILLEGAL; v = f32_sqrt(A).v; break;
          case 0x10:
            if (f3 > 2) return F_ILLEGAL;
            v = (fa & ~neg) | ((f3 == 0 ? fb : f3 == 1 ? ~fb : fa ^ fb) & neg);
            break;
          case 0x14: {
            if (f3 > 1) return F_ILLEGAL;
            const bool less = f32_lt_quiet(A, B) || (f32_eq(A, B) && (fa & neg));
            v = nan(fa) && nan(fb) ? 0x7fc00000 : nan(fa) ? fb : nan(fb) ? fa : less == (f3 == 0) ? fa : fb;
            break;
          }
          case 0x68:
            if (rm > 4 || r2 > 1) return F_ILLEGAL;
            v = (r2 ? ui32_to_f32(a) : i32_to_f32(sa)).v;
            break;
          case 0x78: if (f3 || r2) return F_ILLEGAL; v = a; break;
          case 0x60:
            if (rm > 4 || r2 > 1) return F_ILLEGAL;
            v = r2 ? f32_to_ui32(A, rm, false) : f32_to_i32(A, rm, false);
            dest = rd;
            break;
          case 0x50:
            if (f3 > 2) return F_ILLEGAL;
            v = f3 == 2 ? f32_eq(A, B) : f3 == 1 ? f32_lt(A, B) : f32_le(A, B);
            dest = rd;
            break;
          case 0x70: {
            if (f3 > 1 || r2) return F_ILLEGAL;
            const uint32_t e = fa >> 23 & 255, m = fa & 0x7fffff;
            const bool n = fa & neg;
            v = f3 == 0 ? fa : e == 255 && m ? 1u << (m >> 22 ? 9 : 8)
                             : 1u << (e == 255 ? (n ? 0 : 7) : e ? (n ? 1 : 6) : m ? (n ? 2 : 5) : (n ? 3 : 4));
            dest = rd;
            break;
          }
          default: return F_ILLEGAL;
        }
        break;
      }
      case 0x0f:
        if (f3) return F_ILLEGAL;
        wr = false;
        break;
      case 0x73:
        if (i == 0x73) {
          s.alive = false;
          finished++;
          wr = false;
          break;
        }
        if (f3 != 2 || (i >> 15 & 31)) return F_ILLEGAL;
        switch (i >> 20) {
          case 0xcc0: v = gid[w] + l; break;
          case 0xcc1: v = arg; break;
          case 0xcc2: v = count; break;
          case 0xf14: v = w * lanes + l; break;
          case 0xc00: any = true; break;
          default: return F_ILLEGAL;
        }
        break;
      default: return F_ILLEGAL;
    }
    if (next & 2) return F_TARGET;
    s.pc = next;
    if (wr && dest) {
      s.x[dest] = v;
      s.wait = true, s.any = any, s.rd = dest, s.val = v;
    }
    return F_NONE;
  }

  void commit(unsigned w, uint32_t base, uint32_t pc, uint32_t mask, uint32_t bad) {
    auto& th = t[w];
    bool any = false;
    for (auto& s : th) any |= s.alive;
    if (!any) {  // a new warp
      if (base % lanes || base >= count || !started.insert(base).second) die(fmt("warp %u starts at thread %u", w, base));
      gid[w] = base;
      for (unsigned l = 0; l < lanes; l++) {
        th[l].alive = base + l < count;
        th[l].pc = entry;
      }
    }
    if (gid[w] != base) die(fmt("warp %u has thread %u, not %u", w, base, gid[w]));
    uint32_t low = ~0u, m = 0, f = 0;
    for (auto& s : th) if (s.alive && s.pc < low) low = s.pc;
    for (unsigned l = 0; l < lanes; l++) {
      if (th[l].wait) die(fmt("warp %u lane %u: x%u was not written before pc %08x", w, l, th[l].rd, pc));
      if (th[l].alive && th[l].pc == low) m |= 1u << l;
    }
    if (pc != low || mask != m) die(fmt("warp %u: pc %08x mask %04x, not pc %08x mask %04x", w, pc, mask, low, m));
    for (unsigned l = 0; l < lanes; l++) {
      if (!(m >> l & 1)) continue;
      const int c = step(w, l);
      if (!c) continue;
      f |= 1u << l;
      if (!fault) fault = c, fault_pc = pc, fault_gid = base + l;
      th[l].alive = false;
      finished++;
    }
    if (f != bad) die(fmt("pc %08x (%08x): faults %04x, not %04x", pc, pc - kBase < kSize ? get32(pc) : 0, bad, f));
  }

  void write(unsigned w, unsigned l, uint32_t rd, uint32_t v) {
    Thread& s = t[w][l];
    if (!s.wait || s.rd != rd || (!s.any && s.val != v))
      die(fmt("warp %u lane %u: x%u = %08x, not x%u = %08x (%d), next pc %08x", w, l, rd, v, s.rd, s.val, s.wait, s.pc));
    if (s.any) s.x[rd] = v;
    s.wait = false;
  }
};
}  // namespace

int main(int argc, char** argv) {
  VerilatedContext ctx;
  ctx.commandArgs(argc, argv);
  const char* elf = nullptr;
  bool faults = false, quiet = false;
  std::vector<std::string> dumps;
  for (int i = 1; i < argc; i++) {
    const std::string a = argv[i];
    if (a == "+faults") faults = true;
    else if (a == "+quiet") quiet = true;
    else if (a.rfind("+dump=", 0) == 0) dumps.push_back(a.substr(6));
    else if (a[0] != '+') elf = argv[i];
  }
  if (!elf) die("no program");
  load_elf(elf);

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
  Model model(top.warps, top.lanes);
  auto put = [&](int a, uint32_t v) { top.h_we = 1, top.h_addr = a, top.h_wdata = v, top.eval(), tick(), top.h_we = 0, top.eval(); };
  auto get = [&](int a) { top.h_addr = a, top.eval(); return uint32_t(top.h_rdata); };

  const uint32_t entry = symbol("_start");
  for (uint32_t l = symbol("launches"), n = 0; get32(l); l += 12, n++) {
    const uint32_t count = get32(l + 4), flags = get32(l + 8);
    for (uint32_t i = 0; (flags & 4) && i < count; i++) {
      const uint32_t v = i + 1000 * (n + 1), a = symbol("host") + 4 * i - kBase;
      std::memcpy(&mem.at(a), &v, 4);
      std::memcpy((uint8_t*)&hw + a, &v, 4);
    }
    put(1, entry), put(2, l), put(3, count);
    model.launch(entry, l, count);
    put(0, 0);
    if (!top.busy) die("not started");
    uint64_t instrs = 0, active = 0, quiet_for = 0;
    while (top.busy) {
      quiet_for++;
      if (top.trace_valid) {
        model.commit(top.trace_warp, top.trace_gid, top.trace_pc, top.trace_mask, top.trace_fault);
        instrs++, active += __builtin_popcount(top.trace_mask), quiet_for = 0;
      }
      for (unsigned k = 0; k < model.lanes; k++)
        if (top.trace_wr >> k & 1) model.write(top.trace_wr_warp, k, top.trace_wr_rd, top.trace_wr_data[k]);
      for (unsigned k = 0; k < model.lanes; k++)
        if (top.trace_fwr >> k & 1) model.write(top.trace_fwr_warp, k, 32 + top.trace_fwr_rd, top.trace_fwr_data[k]);
      if (quiet_for > 20000) die("hangs");
      tick();
    }
    if (model.finished != count) die(fmt("%llu of %u threads finished", (unsigned long long)model.finished, count));
    for (auto& w : model.t) for (auto& s : w) if (s.wait) die("a register was not written");
    if (std::memcmp(&hw, mem.data(), kSize)) {
      for (uint32_t a = 0; a < kSize; a++)
        if (((uint8_t*)&hw)[a] != mem[a]) die(fmt("memory %08x: %02x, not %02x", a + kBase, ((uint8_t*)&hw)[a], mem[a]));
    }
    if (get(0) >> 1 != model.fault || (model.fault && (get(7) != model.fault_pc || get(8) != model.fault_gid)))
      die(fmt("fault %u at %08x thread %u, not %u at %08x thread %u", get(0) >> 1, get(7), get(8), model.fault, model.fault_pc, model.fault_gid));
    if (get(5) != uint32_t(instrs) || get(6) != uint32_t(active)) die("wrong counters");
    if (model.fault && !faults) die(fmt("fault %u at %08x thread %u", model.fault, model.fault_pc, model.fault_gid));
    if (flags & 2)
      for (uint32_t i = 0; i < count; i++)
        if (get32(symbol("result") + 4 * i) != 1) die(fmt("launch %u: result[%u] = %u", n, i, get32(symbol("result") + 4 * i)));
    if ((flags & 1) && !quiet)
      std::printf("launch %u: threads %u cycles %u warp-instrs %u instrs %u ipc %.3f lanes %.3f\n", n, count, get(4), get(5),
                  get(6), double(get(6)) / get(4), double(get(6)) / get(5) / model.lanes);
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
