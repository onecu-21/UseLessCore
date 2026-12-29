#include "gpu.h"
#define W 160
#define H 96
static uint8_t in[H][W], out[H][W];
RESULTS(W * H);
static uint32_t pixel(unsigned y, unsigned x) { return mix(y * W + x) & 255; }
static void init(unsigned id) { in[id / W][id % W] = pixel(id / W, id % W); }
static void run(unsigned id) {
  const unsigned x = id % W, y = id / W;
  if (x == 0 || y == 0 || x == W - 1 || y == H - 1) { out[y][x] = in[y][x]; return; }
  const uint8_t *p = &in[y - 1][x - 1];
  uint32_t s = 0;
  for (int j = 0; j < 3; j++, p += W) s += p[0] + p[1] + p[2];
  out[y][x] = s / 9;
}
static void check(unsigned id) {
  const unsigned x = id % W, y = id / W;
  uint32_t s = 0;
  if (x == 0 || y == 0 || x == W - 1 || y == H - 1) s = pixel(y, x);
  else {
    for (int k = 0; k < 9; k++) s += pixel(y + k / 3 - 1, x + k % 3 - 1);
    s /= 9;
  }
  result[id] = s == out[y][x];
}
OUTPUT(out);
LAUNCHES = {{init, W * H, 0}, {run, W * H, TIMED}, {check, W * H, CHECK}, {0}};
