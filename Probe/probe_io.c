#include "daf_probe_io.h"
#include "daf_engine.h"
#include "daf_rt.h"
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define MAX_TONE_CHANNELS 64

struct daf_recorder {
    AudioObjectID device; AudioDeviceIOProcID proc;
    uint32_t channels, capacity; float *ring;
    _Atomic uint64_t written, read, overflows, cycles, frames, discontinuities, rs_valid, first_ht, last_ht;
    _Atomic double rs_min, rs_max, rs_last, first_st, last_st;
    _Atomic uint32_t block_min, block_max;
    double expected_st; int have_expected;
};

static DAF_RT OSStatus recorder_proc(AudioObjectID d, const AudioTimeStamp *now, const AudioBufferList *in,
                                     const AudioTimeStamp *in_t, AudioBufferList *out, const AudioTimeStamp *out_t, void *ctx) {
    (void)d,(void)now,(void)out,(void)out_t; daf_recorder *r = ctx;
    if (!in || !in->mNumberBuffers || !in->mBuffers[0].mData || !in->mBuffers[0].mNumberChannels) return noErr;
    const AudioBuffer *b = &in->mBuffers[0];
    const uint32_t ch = b->mNumberChannels, n = b->mDataByteSize / (ch * (uint32_t)sizeof(float));
    const float *src = b->mData;

    const uint64_t cycles = DAF_AADD(&r->cycles, 1); DAF_AADD(&r->frames, n);
    if (in_t) {
        if (!cycles) { DAF_ASTORE(&r->first_st, in_t->mSampleTime); DAF_ASTORE(&r->first_ht, in_t->mHostTime); }
        DAF_ASTORE(&r->last_st, in_t->mSampleTime); DAF_ASTORE(&r->last_ht, in_t->mHostTime);
        if (r->have_expected) { const double df = in_t->mSampleTime - r->expected_st; if (df > 0.5 || df < -0.5) DAF_AADD(&r->discontinuities, 1); }
        r->expected_st = in_t->mSampleTime + n; r->have_expected = 1;
        if (in_t->mFlags & kAudioTimeStampRateScalarValid) {
            const double rs = in_t->mRateScalar;
            DAF_AADD(&r->rs_valid, 1); DAF_ASTORE(&r->rs_last, rs);
            if (rs < DAF_ALOAD(&r->rs_min)) DAF_ASTORE(&r->rs_min, rs);
            if (rs > DAF_ALOAD(&r->rs_max)) DAF_ASTORE(&r->rs_max, rs);
        }
    }
    if (n < DAF_ALOAD(&r->block_min)) DAF_ASTORE(&r->block_min, n);
    if (n > DAF_ALOAD(&r->block_max)) DAF_ASTORE(&r->block_max, n);

    const uint64_t w = DAF_ALOAD(&r->written), rd = atomic_load_explicit(&r->read, memory_order_acquire);
    const uint32_t space = r->capacity - (uint32_t)(w - rd), take = n < space ? n : space, rc = r->channels;
    if (take < n) DAF_AADD(&r->overflows, n - take);
    for (uint32_t f = 0; f < take; f++) {
        float *dst = r->ring + (size_t)((w + f) & (r->capacity - 1)) * rc;
        for (uint32_t c = 0; c < rc; c++) dst[c] = c < ch ? src[(size_t)f * ch + c] : 0.0f;
    }
    atomic_store_explicit(&r->written, w + take, memory_order_release);
    return noErr;
}

daf_recorder *daf_recorder_start(AudioObjectID dev, uint32_t cap_frames, OSStatus *err) {
    uint32_t ch = 0, cap = 1, tgt = cap_frames ? cap_frames : 1024;
    daf_hal_channels(dev, kAudioObjectPropertyScopeInput, NULL, &ch);
    if (!ch) { if (err) *err = kAudioHardwareBadDeviceError; return NULL; }
    while (cap < tgt && cap < (1u << 26)) cap <<= 1;
    daf_recorder *r = calloc(1, sizeof(daf_recorder));
    if (!r || !(r->ring = calloc((size_t)cap * ch, sizeof(float)))) { free(r); if (err) *err = kAudioHardwareUnspecifiedError; return NULL; }
    r->device = dev; r->channels = ch; r->capacity = cap;
    atomic_init(&r->rs_min, 1e9); atomic_init(&r->block_min, UINT32_MAX);
    OSStatus st = daf_hal_start_proc(dev, recorder_proc, r, kAudioObjectPropertyScopeOutput, &r->proc);
    if (st != noErr) { free(r->ring); free(r); if (err) *err = st; return NULL; }
    if (err) *err = noErr;
    return r;
}

void daf_recorder_stop(daf_recorder *r) { if (!r) return; daf_hal_stop_proc(r->device, &r->proc); free(r->ring); free(r); }
uint32_t daf_recorder_channels(const daf_recorder *r) { return r ? r->channels : 0; }

uint32_t daf_recorder_read(daf_recorder *r, float *out, uint32_t max_frames) {
    if (!r || !out || !max_frames) return 0;
    const uint64_t w = atomic_load_explicit(&r->written, memory_order_acquire), rd = DAF_ALOAD(&r->read);
    uint32_t avail = (uint32_t)(w - rd); if (avail > max_frames) avail = max_frames;
    for (uint32_t f = 0; f < avail; f++)
        memcpy(out + (size_t)f * r->channels, r->ring + (size_t)((rd + f) & (r->capacity - 1)) * r->channels, r->channels * sizeof(float));
    atomic_store_explicit(&r->read, rd + avail, memory_order_release);
    return avail;
}

void daf_recorder_get_timing(daf_recorder *r, daf_recorder_timing *t) {
    if (!r || !t) return;
    *t = (daf_recorder_timing){
        DAF_ALOAD(&r->cycles), DAF_ALOAD(&r->frames), DAF_ALOAD(&r->overflows), DAF_ALOAD(&r->discontinuities),
        DAF_ALOAD(&r->rs_valid), DAF_ALOAD(&r->first_ht), DAF_ALOAD(&r->last_ht),
        DAF_ALOAD(&r->rs_min), DAF_ALOAD(&r->rs_max), DAF_ALOAD(&r->rs_last),
        DAF_ALOAD(&r->first_st), DAF_ALOAD(&r->last_st), DAF_ALOAD(&r->block_min), DAF_ALOAD(&r->block_max),
    };
}

struct daf_tone_writer {
    AudioObjectID device; AudioDeviceIOProcID proc; uint32_t n; float amp;
    double cr[MAX_TONE_CHANNELS], ci[MAX_TONE_CHANNELS], re[MAX_TONE_CHANNELS], im[MAX_TONE_CHANNELS];
    int on[MAX_TONE_CHANNELS];
};

static DAF_RT OSStatus tone_proc(AudioObjectID d, const AudioTimeStamp *now, const AudioBufferList *in,
                                 const AudioTimeStamp *in_t, AudioBufferList *out, const AudioTimeStamp *out_t, void *ctx) {
    (void)d,(void)now,(void)in,(void)in_t,(void)out_t; daf_tone_writer *w = ctx;
    if (!out || !out->mNumberBuffers || !out->mBuffers[0].mData || !out->mBuffers[0].mNumberChannels) return noErr;
    AudioBuffer *b = &out->mBuffers[0];
    const uint32_t ch = b->mNumberChannels, frames = b->mDataByteSize / (ch * (uint32_t)sizeof(float));
    float *dst = memset(b->mData, 0, b->mDataByteSize);
    for (uint32_t c = 0; c < ch && c < w->n; c++) {
        if (!w->on[c]) continue;
        double re = w->re[c], im = w->im[c], cr = w->cr[c], ci = w->ci[c];
        for (uint32_t f = 0; f < frames; f++) dst[(size_t)f * ch + c] = w->amp * daf_osc_step(&re, &im, cr, ci);
        daf_osc_norm(&re, &im); w->re[c] = re; w->im[c] = im;
    }
    return noErr;
}

daf_tone_writer *daf_tone_writer_start(AudioObjectID dev, const double *hz, uint32_t n, float amp, OSStatus *err) {
    Float64 rate = 0;
    OSStatus st = daf_hal_prop(dev, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, sizeof(rate), &rate);
    if (st != noErr || rate <= 0) { if (err) *err = st ? st : kAudioHardwareBadDeviceError; return NULL; }
    daf_tone_writer *w = calloc(1, sizeof(daf_tone_writer));
    if (!w) { if (err) *err = kAudioHardwareUnspecifiedError; return NULL; }
    w->device = dev; w->n = hz ? (n > MAX_TONE_CHANNELS ? MAX_TONE_CHANNELS : n) : 0; w->amp = amp;
    for (uint32_t c = 0; c < w->n; c++) {
        w->on[c] = hz[c] > 0; const double om = 2.0 * M_PI * hz[c] / rate;
        w->cr[c] = cos(om); w->ci[c] = sin(om); w->re[c] = 1.0;
    }
    if ((st = daf_hal_start_proc(dev, tone_proc, w, 0, &w->proc)) != noErr) { free(w); if (err) *err = st; return NULL; }
    if (err) *err = noErr;
    return w;
}

void daf_tone_writer_stop(daf_tone_writer *w) { if (!w) return; daf_hal_stop_proc(w->device, &w->proc); free(w); }
