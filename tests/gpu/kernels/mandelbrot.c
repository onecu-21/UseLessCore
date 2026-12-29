// Fixed point with 13 bits after the point. The number of steps differs from
// pixel to pixel, so the threads of a warp go separate ways.
#include "gpu.h"
#define W 320
#define H 240
#define LIMIT 64
uint8_t image[W * H];
RESULTS(1);
static void run(unsigned id) {
  const int32_t cr = (int32_t)(id % W) * (3 * 8192 / W) - 18000, ci = (int32_t)(id / W) * (20480 / H) - 10200;
  int32_t x = 0, y = 0, n = 0;
  while (n < LIMIT) {
    const int32_t xx = x * x >> 13, yy = y * y >> 13;
    if (xx + yy > 4 * 8192) break;
    y = (x * y >> 12) + ci;
    x = xx - yy + cr;
    n++;
  }
  image[id] = n;
}
OUTPUT(image);
LAUNCHES = {{run, W * H, TIMED}, {0}};
