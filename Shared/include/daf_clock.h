#ifndef DAF_CLOCK_H
#define DAF_CLOCK_H
#include <stdint.h>

typedef struct { uint64_t anchor_host; double ticks_per_frame; uint32_t period; } daf_clock;

static inline void daf_clock_init(daf_clock *c, uint64_t anchor_host, uint32_t numer,
                                  uint32_t denom, double sample_rate, uint32_t period) {
    c->anchor_host = anchor_host;
    c->ticks_per_frame = (1e9 * (double)denom / (double)numer) / sample_rate;
    c->period = period;
}

static inline void daf_clock_zero_timestamp(const daf_clock *c, uint64_t now,
                                            double *sample_time, uint64_t *host_time) {
    const double tpp = c->ticks_per_frame * (double)c->period;
    const uint64_t n = (uint64_t)((double)(now > c->anchor_host ? now - c->anchor_host : 0) / tpp);
    *sample_time = (double)n * (double)c->period;
    *host_time = c->anchor_host + (uint64_t)((double)n * tpp);
}
#endif
