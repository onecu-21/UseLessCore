// Gravity between 256 bodies in single precision
#include "gpu.h"
#define N 256
static float pos[N][4], acc[N][4];
RESULTS(1);
static void init(unsigned i) { pos[i / 4][i % 4] = (float)((int32_t)mix(i) >> 8) * 0x1p-23f; }
static void run(unsigned i) {
  const float x = pos[i][0], y = pos[i][1], z = pos[i][2];
  float ax = 0, ay = 0, az = 0;
  for (unsigned j = 0; j < N; j++) {
    const float dx = pos[j][0] - x, dy = pos[j][1] - y, dz = pos[j][2] - z;
    const float d = __builtin_fmaf(dz, dz, __builtin_fmaf(dy, dy, __builtin_fmaf(dx, dx, 0.001f)));
    const float f = 1.0f / (d * __builtin_sqrtf(d));
    ax = __builtin_fmaf(dx, f, ax);
    ay = __builtin_fmaf(dy, f, ay);
    az = __builtin_fmaf(dz, f, az);
  }
  acc[i][0] = ax, acc[i][1] = ay, acc[i][2] = az;
}
OUTPUT(acc);
LAUNCHES = {{init, 4 * N, 0}, {run, N, TIMED}, {0}};
