#include "daf_resampler.h"
#include <math.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif

#define RESAMPLER_CACHE_CAP 8
typedef struct { uint32_t taps; uint64_t fc_bits; float *table; } cached_table;
static pthread_mutex_t g_cache_lock = PTHREAD_MUTEX_INITIALIZER;
static cached_table g_cache[RESAMPLER_CACHE_CAP];
static uint32_t g_cache_count = 0;

static double bessel_i0(double x) {
    double sum = 1.0, term = 1.0, q = x * x / 4.0;
    for (int k = 1; k < 64 && term >= sum * 1e-17; k++) { term *= q / ((double)k * (double)k); sum += term; }
    return sum;
}

static float *build_table(uint32_t taps, double fc) {
    float *table = calloc((size_t)(DAF_RESAMPLER_PHASES + 1) * taps, sizeof(float));
    if (!table) return NULL;
    const double beta = 8.6, half = (double)taps / 2.0, i0b = bessel_i0(beta);
    for (uint32_t p = 0; p <= DAF_RESAMPLER_PHASES; p++) {
        const double mu = (double)p / (double)DAF_RESAMPLER_PHASES;
        double sum = 0.0, c[DAF_RESAMPLER_MAX_TAPS];
        for (uint32_t j = 0; j < taps; j++) {
            const double t = (double)j - (half - 1.0) - mu, x = 2.0 * fc * t, wp = t / half;
            const double sinc = fabs(x) < 1e-12 ? 1.0 : sin(M_PI * x) / (M_PI * x);
            const double w = fabs(wp) >= 1.0 ? 0.0 : bessel_i0(beta * sqrt(1.0 - wp * wp)) / i0b;
            sum += (c[j] = 2.0 * fc * sinc * w);
        }
        for (uint32_t j = 0; j < taps; j++) table[(size_t)p * taps + j] = (float)(c[j] / sum);
    }
    return table;
}

static float *cache_find(uint32_t taps, uint64_t fc_bits) {
    for (uint32_t i = 0; i < g_cache_count; i++) if (g_cache[i].taps == taps && g_cache[i].fc_bits == fc_bits) return g_cache[i].table;
    return NULL;
}

int daf_resampler_init(daf_resampler *r, double ratio) {
    if (!r || !isfinite(ratio) || ratio <= 0.0) return -1;
    const double down = ratio > 1.0 ? ratio : 1.0, raw = 32.0 * ceil(down), fc = 0.45 / down;
    uint32_t taps = raw > (double)DAF_RESAMPLER_MAX_TAPS ? DAF_RESAMPLER_MAX_TAPS : (uint32_t)raw;
    if (taps < 32u) taps = 32u;
    uint64_t fc_bits = 0; memcpy(&fc_bits, &fc, 8);
    *r = (daf_resampler){taps, DAF_RESAMPLER_PHASES, NULL, 0};

    pthread_mutex_lock(&g_cache_lock); float *hit = cache_find(taps, fc_bits); pthread_mutex_unlock(&g_cache_lock);
    if (hit) { r->table = hit; return 0; }
    float *table = build_table(taps, fc);
    if (!table) return -1;
    pthread_mutex_lock(&g_cache_lock);
    if ((hit = cache_find(taps, fc_bits))) { r->table = hit; free(table); }
    else if (g_cache_count < RESAMPLER_CACHE_CAP) { g_cache[g_cache_count++] = (cached_table){taps, fc_bits, table}; r->table = table; }
    else { r->table = table; r->owned = 1; }
    pthread_mutex_unlock(&g_cache_lock);
    return 0;
}

void daf_resampler_free(daf_resampler *r) { if (!r) return; if (r->owned) free(r->table); r->table = NULL; r->owned = 0; }

static inline DAF_RT uint32_t phase_index(const daf_resampler *r, double mu, float *alpha) {
    if (DAF_UNLIKELY(!(mu >= 0.0))) { *alpha = 0.0f; return 0; }
    if (DAF_UNLIKELY(mu >= 1.0)) { *alpha = 1.0f; return r->phases - 1; }
    const double pos = mu * (double)r->phases; uint32_t p0 = (uint32_t)pos;
    if (DAF_UNLIKELY(p0 >= r->phases)) p0 = r->phases - 1;
    *alpha = (float)(pos - (double)p0); return p0;
}

DAF_RT void daf_resampler_kernel(const daf_resampler *r, double mu, float *kernel) {
    if (DAF_UNLIKELY(!r || !r->table || !kernel || !r->taps || !r->phases)) return;
    float a = 0.0f; const uint32_t p0 = phase_index(r, mu, &a), taps = r->taps;
    const float *h0 = r->table + (size_t)p0 * taps, *h1 = h0 + taps;
    if (a == 0.0f) { memcpy(kernel, h0, (size_t)taps * sizeof(float)); return; }
    uint32_t j = 0;
#if defined(__aarch64__)
    const float32x4_t va = vdupq_n_f32(a);
    for (; j + 4 <= taps; j += 4) { const float32x4_t v0 = vld1q_f32(h0 + j); vst1q_f32(kernel + j, vmlaq_f32(v0, va, vsubq_f32(vld1q_f32(h1 + j), v0))); }
#endif
    for (; j < taps; j++) kernel[j] = h0[j] + a * (h1[j] - h0[j]);
}

DAF_RT float daf_resampler_eval(const daf_resampler *r, double mu, const float *x) {
    if (DAF_UNLIKELY(!r || !r->table || !x || !r->taps || !r->phases)) return 0.0f;
    float a = 0.0f; const uint32_t p0 = phase_index(r, mu, &a), taps = r->taps;
    const float *h0 = r->table + (size_t)p0 * taps, *h1 = h0 + taps;
    if (a == 0.0f) return daf_dot(h0, x, taps);
#if defined(__aarch64__)
    float32x4_t s0a = vdupq_n_f32(0), s0b = vdupq_n_f32(0), s1a = vdupq_n_f32(0), s1b = vdupq_n_f32(0);
    uint32_t j = 0;
    for (; j + 8 <= taps; j += 8) {
        const float32x4_t x0 = vld1q_f32(x + j), x1 = vld1q_f32(x + j + 4);
        s0a = vmlaq_f32(s0a, vld1q_f32(h0 + j), x0); s0b = vmlaq_f32(s0b, vld1q_f32(h0 + j + 4), x1);
        s1a = vmlaq_f32(s1a, vld1q_f32(h1 + j), x0); s1b = vmlaq_f32(s1b, vld1q_f32(h1 + j + 4), x1);
    }
    float d0 = vaddvq_f32(vaddq_f32(s0a, s0b)), d1 = vaddvq_f32(vaddq_f32(s1a, s1b));
    for (; j < taps; j++) { d0 += h0[j] * x[j]; d1 += h1[j] * x[j]; }
    return d0 + a * (d1 - d0);
#else
    const float d0 = daf_dot(h0, x, taps);
    return d0 + a * (daf_dot(h1, x, taps) - d0);
#endif
}

DAF_RT float daf_dot(const float *a, const float *b, uint32_t n) {
    if (DAF_UNLIKELY(!a || !b || !n)) return 0.0f;
#if defined(__aarch64__)
    float32x4_t s0 = vdupq_n_f32(0), s1 = vdupq_n_f32(0), s2 = vdupq_n_f32(0), s3 = vdupq_n_f32(0);
    uint32_t j = 0;
    for (; j + 16 <= n; j += 16) {
        s0 = vmlaq_f32(s0, vld1q_f32(a + j), vld1q_f32(b + j)); s1 = vmlaq_f32(s1, vld1q_f32(a + j + 4), vld1q_f32(b + j + 4));
        s2 = vmlaq_f32(s2, vld1q_f32(a + j + 8), vld1q_f32(b + j + 8)); s3 = vmlaq_f32(s3, vld1q_f32(a + j + 12), vld1q_f32(b + j + 12));
    }
    for (; j + 4 <= n; j += 4) s0 = vmlaq_f32(s0, vld1q_f32(a + j), vld1q_f32(b + j));
    float sum = vaddvq_f32(vaddq_f32(vaddq_f32(s0, s1), vaddq_f32(s2, s3)));
    for (; j < n; j++) sum += a[j] * b[j];
    return sum;
#else
    float s0 = 0, s1 = 0, s2 = 0, s3 = 0; uint32_t j = 0;
    for (; j + 4 <= n; j += 4) { s0 += a[j]*b[j]; s1 += a[j+1]*b[j+1]; s2 += a[j+2]*b[j+2]; s3 += a[j+3]*b[j+3]; }
    for (; j < n; j++) s0 += a[j] * b[j];
    return (s0 + s1) + (s2 + s3);
#endif
}
