#ifndef DAF_ANALYSIS_H
#define DAF_ANALYSIS_H
#include <stdint.h>

typedef struct {
    double cos_w, sxy, sxx, peak;
    float threshold, silence, max_residual, x1, x2;
    uint64_t samples, glitches, dropouts;
    int primed;
    uint32_t hold, silent_run;
} daf_tone_check;

void daf_tone_check_init(daf_tone_check *t, double hz, double rate, float amplitude);
void daf_tone_check_feed(daf_tone_check *t, const float *x, uint32_t frames, uint32_t stride);
double daf_tone_check_take_frequency(daf_tone_check *t, double rate);

#define DAF_DISCORD_EMU_RING 65536u
typedef struct {
    uint32_t channels, offset;
    uint64_t write_idx, read_idx, misalign_events;
    float ring[DAF_DISCORD_EMU_RING];
} daf_discord_emu;

void daf_discord_emu_init(daf_discord_emu *e, uint32_t channels);
void daf_discord_emu_write(daf_discord_emu *e, const float *interleaved, uint32_t frames);
uint32_t daf_discord_emu_read(daf_discord_emu *e, float *out, uint32_t frames);
#endif
