#ifndef DAF_RT_H
#define DAF_RT_H
#if defined(__clang__) && __has_attribute(nonblocking)
#define DAF_RT __attribute__((nonblocking))
#else
#define DAF_RT
#endif
#define DAF_LIKELY(x) __builtin_expect(!!(x), 1)
#define DAF_UNLIKELY(x) __builtin_expect(!!(x), 0)
#define DAF_ALOAD(p) atomic_load_explicit((p), memory_order_relaxed)
#define DAF_ASTORE(p, v) atomic_store_explicit((p), (v), memory_order_relaxed)
#define DAF_AADD(p, v) atomic_fetch_add_explicit((p), (v), memory_order_relaxed)
#ifndef __cplusplus
static inline DAF_RT float daf_osc_step(double *re, double *im, double cr, double ci) {
    const float v = (float)*im;
    const double nre = *re * cr - *im * ci;
    *im = *re * ci + *im * cr; *re = nre;
    return v;
}
static inline DAF_RT void daf_osc_norm(double *re, double *im) {
    const double g = 1.5 - 0.5 * (*re * *re + *im * *im);
    *re *= g; *im *= g;
}
#endif
#endif
