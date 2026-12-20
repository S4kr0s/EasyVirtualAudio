#include "daf_analysis.h"
#include <math.h>
#include <string.h>

void daf_tone_check_init(daf_tone_check *t, double hz, double rate, float amp) {
    *t = (daf_tone_check){.cos_w = cos(2.0 * M_PI * hz / rate), .threshold = 2e-3f * amp, .silence = 1e-4f * amp};
}

void daf_tone_check_feed(daf_tone_check *t, const float *x, uint32_t frames, uint32_t stride) {
    for (uint32_t i = 0; i < frames; i++) {
        const float v = x[(size_t)i * stride], av = fabsf(v);
        t->samples++;
        if ((double)av > t->peak) t->peak = (double)av;
        if (av < t->silence) { if (++t->silent_run == 3) t->dropouts++; } else t->silent_run = 0;
        if (t->primed >= 2) {
            const float r = fabsf(v + t->x2 - (float)(2.0 * t->cos_w) * t->x1);
            if (r > t->max_residual) t->max_residual = r;
            if (r > t->threshold) { if (!t->hold) t->glitches++; t->hold = 8; }
            else if (t->hold) t->hold--;
            t->sxy += ((double)v + (double)t->x2) * (double)t->x1;
            t->sxx += 2.0 * (double)t->x1 * (double)t->x1;
        } else t->primed++;
        t->x2 = t->x1; t->x1 = v;
    }
}

double daf_tone_check_take_frequency(daf_tone_check *t, double rate) {
    if (t->sxx <= 0.0) return 0.0;
    double c = t->sxy / t->sxx;
    c = c > 1.0 ? 1.0 : (c < -1.0 ? -1.0 : c);
    t->sxy = t->sxx = 0.0;
    return acos(c) * rate / (2.0 * M_PI);
}

void daf_discord_emu_init(daf_discord_emu *e, uint32_t ch) { memset(e, 0, sizeof(*e)); e->channels = ch ? ch : 1; }

void daf_discord_emu_write(daf_discord_emu *e, const float *in, uint32_t frames) {
    const uint64_t n = (uint64_t)frames * e->channels;
    for (uint64_t i = 0; i < n; i++) e->ring[(e->write_idx + i) & (DAF_DISCORD_EMU_RING - 1)] = in[i];
    e->write_idx += n;
}

uint32_t daf_discord_emu_read(daf_discord_emu *e, float *out, uint32_t frames) {
    const uint32_t ch = e->channels;
    uint32_t delivered = 0;
    while (delivered < frames) {
        uint64_t avail = e->write_idx - e->read_idx, want = (uint64_t)(frames - delivered) * ch;
        if (want > avail) want = avail;
        if (!want) break;
        const uint64_t pos = e->read_idx & (DAF_DISCORD_EMU_RING - 1);
        uint64_t r1 = DAF_DISCORD_EMU_RING - pos;
        if (r1 > want) r1 = want;
        const uint32_t pkts = (uint32_t)(r1 / ch);
        memcpy(out + (size_t)delivered * ch, &e->ring[pos], (size_t)pkts * ch * sizeof(float));
        e->read_idx += r1; delivered += pkts;
        const uint32_t off = (uint32_t)(e->read_idx % ch);
        if (off != e->offset) { e->offset = off; e->misalign_events++; }
    }
    return delivered;
}
