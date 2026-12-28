// Verilator main shared by all testbenches.
//
// usage: Vtb_top <program.elf> [+max-cycles=N] [other plusargs]
//
// Loads the ELF into tb_top.u_mem and runs until the program writes a nonzero
// value to its `tohost` symbol; values that print a character do not count.
// Exit status: 0 pass, 1 test failed, 2 timeout, 3 bad program or usage.
#include <elf.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iterator>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

#include "Vtb_top.h"
#include "Vtb_top___024root.h"
#include "verilated.h"

namespace {

constexpr uint64_t kMemBase = 0x80000000;

template <typename T>
T read_at(const std::vector<char>& f, uint64_t off) {
  if (off > f.size() || f.size() - off < sizeof(T)) throw std::runtime_error("truncated ELF");
  T v;
  std::memcpy(&v, f.data() + off, sizeof v);
  return v;
}

// Copies loadable segments into memory and returns the address of `tohost`.
template <typename Mem>
uint64_t load_elf(const char* path, Mem& mem, uint64_t words) {
  std::ifstream in(path, std::ios::binary);
  if (!in) throw std::runtime_error(std::string("cannot open ") + path);
  const std::vector<char> f((std::istreambuf_iterator<char>(in)), {});
  const auto eh = read_at<Elf64_Ehdr>(f, 0);
  if (std::memcmp(eh.e_ident, ELFMAG, SELFMAG) != 0 || eh.e_ident[EI_CLASS] != ELFCLASS64 ||
      eh.e_machine != EM_RISCV)
    throw std::runtime_error("not a 64-bit RISC-V ELF");

  for (unsigned i = 0; i < eh.e_phnum; i++) {
    const auto ph = read_at<Elf64_Phdr>(f, eh.e_phoff + uint64_t(i) * eh.e_phentsize);
    if (ph.p_type != PT_LOAD) continue;
    const uint64_t off = ph.p_paddr - kMemBase;
    if (ph.p_filesz > ph.p_memsz || off > words * 8 || words * 8 - off < ph.p_memsz)
      throw std::runtime_error("segment does not fit in memory");
    for (uint64_t b = 0; b < ph.p_filesz; b++) {
      const uint64_t a = off + b;
      const unsigned sh = 8 * (a & 7);
      const uint64_t byte = static_cast<uint8_t>(read_at<char>(f, ph.p_offset + b));
      mem[a >> 3] = (mem[a >> 3] & ~(uint64_t(0xff) << sh)) | (byte << sh);
    }
  }
  for (unsigned i = 0; i < eh.e_shnum; i++) {
    const auto sh = read_at<Elf64_Shdr>(f, eh.e_shoff + uint64_t(i) * eh.e_shentsize);
    if (sh.sh_type != SHT_SYMTAB || sh.sh_entsize == 0) continue;
    const auto str = read_at<Elf64_Shdr>(f, eh.e_shoff + uint64_t(sh.sh_link) * eh.e_shentsize);
    for (uint64_t s = 0; s < sh.sh_size / sh.sh_entsize; s++) {
      const auto sym = read_at<Elf64_Sym>(f, sh.sh_offset + s * sh.sh_entsize);
      std::string name;
      for (uint64_t p = str.sh_offset + sym.st_name; p < f.size() && f[p]; p++) name += f[p];
      if (name == "tohost") return sym.st_value;
    }
  }
  throw std::runtime_error("no tohost symbol");
}

}  // namespace

// The memory is part of the platform around a core, or directly in the testbench.
template <class R>
auto memory(R* r, int) -> decltype((r->tb_top__DOT__u_platform__DOT__u_mem__DOT__mem)) {
  return r->tb_top__DOT__u_platform__DOT__u_mem__DOT__mem;
}
template <class R>
auto memory(R* r, long) -> decltype((r->tb_top__DOT__u_mem__DOT__mem)) {
  return r->tb_top__DOT__u_mem__DOT__mem;
}

int main(int argc, char** argv) {
  auto ctx = std::make_unique<VerilatedContext>();
  ctx->commandArgs(argc, argv);
  const char* elf = nullptr;
  uint64_t max_cycles = 1000000;
  for (int i = 1; i < argc; i++) {
    if (std::strncmp(argv[i], "+max-cycles=", 12) == 0) max_cycles = std::strtoull(argv[i] + 12, nullptr, 0);
    else if (argv[i][0] != '+') elf = argv[i];
  }
  if (!elf) {
    std::fprintf(stderr, "usage: %s program.elf [+max-cycles=N]\n", argv[0]);
    return 3;
  }

  auto top = std::make_unique<Vtb_top>(ctx.get());
  top->clk = 0;
  top->rst_n = 0;
  top->eval();
  try {
    auto& mem = memory(top->rootp, 0);
    constexpr uint64_t words = sizeof(mem) / sizeof(uint64_t);
    for (uint64_t i = 0; i < words; i++) mem[i] = 0;
    top->tohost_addr = load_elf(elf, mem, words);
  } catch (const std::exception& e) {
    std::fprintf(stderr, "%s: %s\n", elf, e.what());
    return 3;
  }

  for (uint64_t cycle = 0; cycle < max_cycles && !ctx->gotFinish(); cycle++) {
    top->rst_n = cycle >= 5;
    top->clk = 0;
    top->eval();
    ctx->timeInc(1);
    const bool done = top->tohost_valid && top->tohost_data != 0;
    const uint64_t value = top->tohost_data;
    top->clk = 1;
    top->eval();
    ctx->timeInc(1);
    if (!done) continue;
    if (value >> 48 == 0x0101) {  // console output, in the format of Spike's host interface
      std::putchar(static_cast<int>(value & 0xff));
      continue;
    }
    top->final();
    if (value == 1) {
      std::printf("PASS after %llu cycles\n", static_cast<unsigned long long>(cycle));
      return 0;
    }
    std::fprintf(stderr, "FAIL tohost=0x%llx (test %llu)\n", static_cast<unsigned long long>(value),
                 static_cast<unsigned long long>(value >> 1));
    return 1;
  }
  top->final();
  std::fprintf(stderr, "TIMEOUT: no tohost write\n");
  return 2;
}
