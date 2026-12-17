// Polyphase Kaiser-windowed sinc interpolation with linear interpolation between phases.
// The table is designed (and cached) outside the realtime path; kernel/dot/eval are realtime-safe.
#ifndef DAF_RESAMPLER_H
#define DAF_RESAMPLER_H

#include "daf_rt.h"

#include <stdint.h>

#define DAF_RESAMPLER_PHASES 256
#define DAF_RESAMPLER_MAX_TAPS 128

typedef struct {
    uint32_t taps;   // even, 32..128
    uint32_t phases; // DAF_RESAMPLER_PHASES
    float *table;    // (phases + 1) * taps
    uint8_t owned;   // 0 when backed by the immutable process-wide cache
} daf_resampler;

// ratio = input rate / output rate (nominal). Returns 0 on success.
int daf_resampler_init(daf_resampler *r, double ratio);
void daf_resampler_free(daf_resampler *r);

// Kernel for fractional position mu in [0, 1). Output sample at input position (i + mu) is
//   sum_j kernel[j] * x[i - taps/2 + 1 + j]
DAF_RT void daf_resampler_kernel(const daf_resampler *r, double mu, float *kernel);

// Fused single-channel evaluation: avoids materializing `kernel` when only 1 input is active.
DAF_RT float daf_resampler_eval(const daf_resampler *r, double mu, const float *x);

DAF_RT float daf_dot(const float *a, const float *b, uint32_t n);

#endif
