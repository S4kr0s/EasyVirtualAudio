#include "daf_analysis.h"

#include <math.h>
#include <string.h>

void daf_tone_check_init(daf_tone_check *t, double hz, double rate, float amplitude)
{
    memset(t, 0, sizeof(*t));
    t->cos_w = cos(2.0 * M_PI * hz / rate);
    t->threshold = 2e-3f * amplitude;
    t->silence = 1e-4f * amplitude;
}

void daf_tone_check_feed(daf_tone_check *t, const float *x, uint32_t frames, uint32_t stride)
{
    for (uint32_t i = 0; i < frames; i++) {
        const float v = x[(size_t)i * stride];
        t->samples++;
        const double a = fabs((double)v);
        if (a > t->peak) {
            t->peak = a;
        }

        if (fabsf(v) < t->silence) {
            if (++t->silent_run == 3) {
                t->dropouts++;
            }
        } else {
            t->silent_run = 0;
        }

        if (t->primed >= 2) {
            // For a pure sine: x[n] + x[n-2] = 2cos(w) x[n-1].
            const float r = fabsf(v + t->x2 - (float)(2.0 * t->cos_w) * t->x1);
            if (r > t->max_residual) {
                t->max_residual = r;
            }
            if (r > t->threshold) {
                if (t->hold == 0) {
                    t->glitches++;
                }
                t->hold = 8;
            } else if (t->hold) {
                t->hold--;
            }
            t->sxy += ((double)v + (double)t->x2) * (double)t->x1;
            t->sxx += 2.0 * (double)t->x1 * (double)t->x1;
        } else {
            t->primed++;
        }
        t->x2 = t->x1;
        t->x1 = v;
    }
}

double daf_tone_check_take_frequency(daf_tone_check *t, double rate)
{
    if (t->sxx <= 0.0) {
        return 0.0;
    }
    double c = t->sxy / t->sxx;
    c = c > 1.0 ? 1.0 : (c < -1.0 ? -1.0 : c);
    t->sxy = 0.0;
    t->sxx = 0.0;
    return acos(c) * rate / (2.0 * M_PI);
}

void daf_discord_emu_init(daf_discord_emu *e, uint32_t channels)
{
    memset(e, 0, sizeof(*e));
    e->channels = channels ? channels : 1;
}

void daf_discord_emu_write(daf_discord_emu *e, const float *interleaved, uint32_t frames)
{
    // PaUtil_WriteRingBuffer: copies both regions, never misaligns on its own.
    const uint64_t n = (uint64_t)frames * e->channels;
    for (uint64_t i = 0; i < n; i++) {
        e->ring[(e->write_idx + i) & (DAF_DISCORD_EMU_RING - 1)] = interleaved[i];
    }
    e->write_idx += n;
}

uint32_t daf_discord_emu_read(daf_discord_emu *e, float *out, uint32_t frames)
{
    const uint32_t ch = e->channels;
    uint32_t delivered = 0;
    while (delivered < frames) {
        const uint64_t avail = e->write_idx - e->read_idx;
        uint64_t want = (uint64_t)(frames - delivered) * ch;
        if (want > avail) {
            want = avail;
        }
        if (want == 0) {
            break;
        }
        // PaUtil_GetRingBufferReadRegions + AdvanceRingBufferReadIndex(first region only).
        const uint64_t pos = e->read_idx & (DAF_DISCORD_EMU_RING - 1);
        uint64_t region1 = DAF_DISCORD_EMU_RING - pos;
        if (region1 > want) {
            region1 = want;
        }
        const uint32_t packets = (uint32_t)(region1 / ch); // truncating, as in the original
        memcpy(out + (size_t)delivered * ch, &e->ring[pos], (size_t)packets * ch * sizeof(float));
        e->read_idx += region1;
        delivered += packets;

        const uint32_t offset = (uint32_t)(e->read_idx % ch);
        if (offset != e->offset) {
            e->offset = offset;
            e->misalign_events++;
        }
        if (packets == 0 && region1 < ch) {
            continue; // partial frame consumed at the wrap; keep reading from the ring start
        }
    }
    return delivered;
}
