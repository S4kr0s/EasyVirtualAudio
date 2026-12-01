// Zero-timestamp math shared by every device of the plug-in.
// All devices derive their timeline from one anchor, so the feeder and the mics never drift.
#ifndef DAF_CLOCK_H
#define DAF_CLOCK_H

#include <stdint.h>

typedef struct {
    uint64_t anchor_host;
    double ticks_per_frame;
    uint32_t period;
} daf_clock;

static inline void daf_clock_init(daf_clock *c, uint64_t anchor_host, uint32_t timebase_numer,
                                  uint32_t timebase_denom, double sample_rate, uint32_t period)
{
    c->anchor_host = anchor_host;
    c->ticks_per_frame = (1e9 * (double)timebase_denom / (double)timebase_numer) / sample_rate;
    c->period = period;
}

// Most recent zero timestamp at or before `now`. Pure and lock-free.
static inline void daf_clock_zero_timestamp(const daf_clock *c, uint64_t now, double *sample_time,
                                            uint64_t *host_time)
{
    const double ticks_per_period = c->ticks_per_frame * (double)c->period;
    const uint64_t elapsed = now > c->anchor_host ? now - c->anchor_host : 0;
    const uint64_t n = (uint64_t)((double)elapsed / ticks_per_period);
    *sample_time = (double)n * (double)c->period;
    *host_time = c->anchor_host + (uint64_t)((double)n * ticks_per_period);
}

#endif
