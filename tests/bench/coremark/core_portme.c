#include "coremark.h"

void setStats(int enable);
uint64_t bench_cycles(void);

volatile ee_s32 seed1_volatile = 0;
volatile ee_s32 seed2_volatile = 0;
volatile ee_s32 seed3_volatile = 0x66;
volatile ee_s32 seed4_volatile = ITERATIONS;
volatile ee_s32 seed5_volatile = 0;
ee_u32 default_num_contexts = 1;

static uint64_t started, stopped;
void start_time(void) {
  setStats(1);
  started = bench_cycles();
}
void stop_time(void) {
  stopped = bench_cycles();
  setStats(0);
}
CORE_TICKS get_time(void) { return stopped - started; }
// A run in simulation is far too short for a valid score, so CoreMark itself
// complains about the time. Only the cycles per iteration are of interest.
secs_ret time_in_secs(CORE_TICKS ticks) { return (secs_ret)(ticks / 1000000); }

void portable_init(core_portable* p, int* argc, char* argv[]) {
  (void)argc, (void)argv;
  p->portable_id = 1;
}
void portable_fini(core_portable* p) { p->portable_id = 0; }
