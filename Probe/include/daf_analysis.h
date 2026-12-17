// Offline/diagnostic signal analysis (not realtime):
//  - daf_tone_check: detects discontinuities and dropouts in a recorded sine and estimates
//    its frequency (to measure clock drift in ppm).
//  - daf_discord_emu: reproduction of the legacy WebRTC macOS capture ring used by Discord,
//    to show which devices trigger its channel-misalignment bug.
#ifndef DAF_ANALYSIS_H
#define DAF_ANALYSIS_H

#include <stdint.h>

typedef struct {
    double cos_w;        // 2cos(w)/2 of the expected tone
    float threshold;     // absolute residual that counts as a discontinuity
    float silence;       // |x| below this counts as silent
    uint64_t samples;
    uint64_t glitches;   // discontinuity events
    uint64_t dropouts;   // runs of >= 3 silent samples
    float max_residual;
    float x1, x2;        // previous two samples
    int primed;
    uint32_t hold;       // samples left in the current glitch event
    uint32_t silent_run;
    double sxy, sxx;     // least-squares accumulators for cos(w)
    double peak;
} daf_tone_check;

void daf_tone_check_init(daf_tone_check *t, double hz, double rate, float amplitude);
void daf_tone_check_feed(daf_tone_check *t, const float *x, uint32_t frames, uint32_t stride);
// Frequency measured since the previous call (resets the estimator); 0 when unknown.
double daf_tone_check_take_frequency(daf_tone_check *t, double rate);

#define DAF_DISCORD_EMU_RING 65536u

typedef struct {
    uint32_t channels;
    uint64_t write_idx; // absolute samples
    uint64_t read_idx;
    uint64_t misalign_events;
    uint32_t offset;    // read_idx % channels (0 = aligned)
    float ring[DAF_DISCORD_EMU_RING];
} daf_discord_emu;

void daf_discord_emu_init(daf_discord_emu *e, uint32_t channels);
void daf_discord_emu_write(daf_discord_emu *e, const float *interleaved, uint32_t frames);
// Reads like the legacy AudioConverter input proc; returns frames delivered into `out`.
uint32_t daf_discord_emu_read(daf_discord_emu *e, float *out, uint32_t frames);

#endif
