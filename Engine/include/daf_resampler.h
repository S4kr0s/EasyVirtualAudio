#ifndef DAF_RESAMPLER_H
#define DAF_RESAMPLER_H
#include "daf_rt.h"
#include <stdint.h>

#define DAF_RESAMPLER_PHASES 256
#define DAF_RESAMPLER_MAX_TAPS 128

typedef struct { uint32_t taps, phases; float *table; uint8_t owned; } daf_resampler;

int daf_resampler_init(daf_resampler *r, double ratio);
void daf_resampler_free(daf_resampler *r);
DAF_RT void daf_resampler_kernel(const daf_resampler *r, double mu, float *kernel);
DAF_RT float daf_resampler_eval(const daf_resampler *r, double mu, const float *x);
DAF_RT float daf_dot(const float *a, const float *b, uint32_t n);
#endif
