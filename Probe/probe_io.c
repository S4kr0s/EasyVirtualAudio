#include "daf_probe_io.h"

#include "daf_engine.h"
#include "daf_rt.h"

#include <math.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#define MAX_TONE_CHANNELS 64
#define ALOAD(p) atomic_load_explicit((p), memory_order_relaxed)
#define ASTORE(p, v) atomic_store_explicit((p), (v), memory_order_relaxed)
#define AADD(p, v) atomic_fetch_add_explicit((p), (v), memory_order_relaxed)

struct daf_recorder {
    AudioObjectID device;
    AudioDeviceIOProcID proc;
    uint32_t channels, capacity;
    float *ring;
    _Atomic uint64_t written, read, overflows;
    _Atomic uint64_t cycles, frames, discontinuities, rs_valid;
    _Atomic double rs_min, rs_max, rs_last, first_st, last_st;
    _Atomic uint32_t block_min, block_max;
    _Atomic uint64_t first_ht, last_ht;
    double expected_st;
    int have_expected;
};

static DAF_RT OSStatus recorder_proc(AudioObjectID d, const AudioTimeStamp *now, const AudioBufferList *in,
                                     const AudioTimeStamp *in_t, AudioBufferList *out, const AudioTimeStamp *out_t,
                                     void *ctx)
{
    (void)d, (void)now, (void)out, (void)out_t;
    daf_recorder *r = ctx;
    if (!in || in->mNumberBuffers == 0 || !in->mBuffers[0].mData) return noErr;
    const AudioBuffer *b = &in->mBuffers[0];
    const uint32_t ch = b->mNumberChannels;
    if (ch == 0) return noErr;
    const uint32_t n = b->mDataByteSize / (ch * (uint32_t)sizeof(float));
    const float *src = b->mData;

    const uint64_t cycles = AADD(&r->cycles, 1);
    AADD(&r->frames, n);
    if (in_t) {
        if (cycles == 0) { ASTORE(&r->first_st, in_t->mSampleTime); ASTORE(&r->first_ht, in_t->mHostTime); }
        ASTORE(&r->last_st, in_t->mSampleTime);
        ASTORE(&r->last_ht, in_t->mHostTime);
        if (r->have_expected) {
            const double diff = in_t->mSampleTime - r->expected_st;
            if (diff > 0.5 || diff < -0.5) AADD(&r->discontinuities, 1);
        }
        r->expected_st = in_t->mSampleTime + n;
        r->have_expected = 1;
        if (in_t->mFlags & kAudioTimeStampRateScalarValid) {
            const double rs = in_t->mRateScalar;
            AADD(&r->rs_valid, 1);
            ASTORE(&r->rs_last, rs);
            if (rs < ALOAD(&r->rs_min)) ASTORE(&r->rs_min, rs);
            if (rs > ALOAD(&r->rs_max)) ASTORE(&r->rs_max, rs);
        }
    }
    if (n < ALOAD(&r->block_min)) ASTORE(&r->block_min, n);
    if (n > ALOAD(&r->block_max)) ASTORE(&r->block_max, n);

    const uint64_t w = ALOAD(&r->written);
    const uint64_t rd = atomic_load_explicit(&r->read, memory_order_acquire);
    const uint32_t space = r->capacity - (uint32_t)(w - rd);
    const uint32_t take = n < space ? n : space;
    if (take < n) AADD(&r->overflows, n - take);
    const uint32_t rc = r->channels;
    for (uint32_t f = 0; f < take; f++) {
        float *dst = r->ring + (size_t)((w + f) & (r->capacity - 1)) * rc;
        for (uint32_t c = 0; c < rc; c++) dst[c] = c < ch ? src[(size_t)f * ch + c] : 0.0f;
    }
    atomic_store_explicit(&r->written, w + take, memory_order_release);
    return noErr;
}

daf_recorder *daf_recorder_start(AudioObjectID device, uint32_t capacity_frames, OSStatus *err)
{
    OSStatus st = noErr;
    AudioObjectPropertyAddress a = {kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput,
                                    kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    uint32_t channels = 0;
    if ((st = AudioObjectGetPropertyDataSize(device, &a, 0, NULL, &size)) == noErr && size >= sizeof(AudioBufferList)) {
        AudioBufferList *list = malloc(size);
        if (list && AudioObjectGetPropertyData(device, &a, 0, NULL, &size, list) == noErr && list->mNumberBuffers > 0)
            channels = list->mBuffers[0].mNumberChannels;
        free(list);
    }
    if (channels == 0) { if (err) *err = st ? st : kAudioHardwareBadDeviceError; return NULL; }

    uint32_t cap = 1;
    const uint32_t target = capacity_frames ? capacity_frames : 1024;
    while (cap < target && cap < (1u << 26)) cap <<= 1;

    daf_recorder *r = calloc(1, sizeof(daf_recorder));
    if (!r || !(r->ring = calloc((size_t)cap * channels, sizeof(float)))) {
        free(r);
        if (err) *err = kAudioHardwareUnspecifiedError;
        return NULL;
    }
    r->device = device;
    r->channels = channels;
    r->capacity = cap;
    atomic_init(&r->rs_min, 1e9);
    atomic_init(&r->rs_max, 0.0);
    atomic_init(&r->block_min, UINT32_MAX);
    if ((st = AudioDeviceCreateIOProcID(device, recorder_proc, r, &r->proc)) != noErr) goto fail;
    daf_disable_io_streams(device, r->proc, kAudioObjectPropertyScopeOutput);
    if ((st = AudioDeviceStart(device, r->proc)) != noErr) goto fail;
    if (err) *err = noErr;
    return r;
fail:
    if (r->proc) AudioDeviceDestroyIOProcID(device, r->proc);
    free(r->ring);
    free(r);
    if (err) *err = st;
    return NULL;
}

void daf_recorder_stop(daf_recorder *r)
{
    if (!r) return;
    AudioDeviceStop(r->device, r->proc);
    AudioDeviceDestroyIOProcID(r->device, r->proc);
    free(r->ring);
    free(r);
}

uint32_t daf_recorder_channels(const daf_recorder *r) { return r ? r->channels : 0; }

uint32_t daf_recorder_read(daf_recorder *r, float *out, uint32_t max_frames)
{
    if (!r || !out || max_frames == 0) return 0;
    const uint64_t w = atomic_load_explicit(&r->written, memory_order_acquire);
    const uint64_t rd = ALOAD(&r->read);
    uint32_t avail = (uint32_t)(w - rd);
    if (avail > max_frames) avail = max_frames;
    for (uint32_t f = 0; f < avail; f++) {
        memcpy(out + (size_t)f * r->channels,
               r->ring + (size_t)((rd + f) & (r->capacity - 1)) * r->channels,
               r->channels * sizeof(float));
    }
    atomic_store_explicit(&r->read, rd + avail, memory_order_release);
    return avail;
}

void daf_recorder_get_timing(daf_recorder *r, daf_recorder_timing *t)
{
    if (!r || !t) return;
    t->cycles = ALOAD(&r->cycles);
    t->frames = ALOAD(&r->frames);
    t->overflows = ALOAD(&r->overflows);
    t->discontinuities = ALOAD(&r->discontinuities);
    t->rate_scalar_valid = ALOAD(&r->rs_valid);
    t->rate_scalar_min = ALOAD(&r->rs_min);
    t->rate_scalar_max = ALOAD(&r->rs_max);
    t->rate_scalar_last = ALOAD(&r->rs_last);
    t->block_min = ALOAD(&r->block_min);
    t->block_max = ALOAD(&r->block_max);
    t->first_sample_time = ALOAD(&r->first_st);
    t->last_sample_time = ALOAD(&r->last_st);
    t->first_host_time = ALOAD(&r->first_ht);
    t->last_host_time = ALOAD(&r->last_ht);
}

struct daf_tone_writer {
    AudioObjectID device;
    AudioDeviceIOProcID proc;
    uint32_t n;
    float amp;
    double cr[MAX_TONE_CHANNELS], ci[MAX_TONE_CHANNELS], re[MAX_TONE_CHANNELS], im[MAX_TONE_CHANNELS];
    int on[MAX_TONE_CHANNELS];
};

static DAF_RT OSStatus tone_proc(AudioObjectID d, const AudioTimeStamp *now, const AudioBufferList *in,
                                 const AudioTimeStamp *in_t, AudioBufferList *out, const AudioTimeStamp *out_t,
                                 void *ctx)
{
    (void)d, (void)now, (void)in, (void)in_t, (void)out_t;
    daf_tone_writer *w = ctx;
    if (!out || out->mNumberBuffers == 0 || !out->mBuffers[0].mData) return noErr;
    AudioBuffer *b = &out->mBuffers[0];
    const uint32_t ch = b->mNumberChannels;
    if (ch == 0) return noErr;
    const uint32_t frames = b->mDataByteSize / (ch * (uint32_t)sizeof(float));
    float *dst = b->mData;
    memset(dst, 0, b->mDataByteSize);
    for (uint32_t c = 0; c < ch && c < w->n; c++) {
        if (!w->on[c]) continue;
        double re = w->re[c], im = w->im[c], cr = w->cr[c], ci = w->ci[c];
        for (uint32_t f = 0; f < frames; f++) {
            dst[(size_t)f * ch + c] = w->amp * (float)im;
            const double nre = re * cr - im * ci;
            im = re * ci + im * cr;
            re = nre;
        }
        const double g = 1.5 - 0.5 * (re * re + im * im);
        w->re[c] = re * g;
        w->im[c] = im * g;
    }
    return noErr;
}

daf_tone_writer *daf_tone_writer_start(AudioObjectID device, const double *hz, uint32_t n, float amplitude,
                                       OSStatus *err)
{
    Float64 rate = 0;
    UInt32 size = sizeof(rate);
    AudioObjectPropertyAddress a = {kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal,
                                    kAudioObjectPropertyElementMain};
    OSStatus st = AudioObjectGetPropertyData(device, &a, 0, NULL, &size, &rate);
    if (st != noErr || rate <= 0) { if (err) *err = st ? st : kAudioHardwareBadDeviceError; return NULL; }
    daf_tone_writer *w = calloc(1, sizeof(daf_tone_writer));
    if (!w) { if (err) *err = kAudioHardwareUnspecifiedError; return NULL; }
    w->device = device;
    w->n = hz ? (n > MAX_TONE_CHANNELS ? MAX_TONE_CHANNELS : n) : 0;
    w->amp = amplitude;
    for (uint32_t c = 0; c < w->n; c++) {
        w->on[c] = hz[c] > 0;
        const double om = 2.0 * M_PI * hz[c] / rate;
        w->cr[c] = cos(om); w->ci[c] = sin(om); w->re[c] = 1.0; w->im[c] = 0.0;
    }
    if ((st = AudioDeviceCreateIOProcID(device, tone_proc, w, &w->proc)) != noErr ||
        (st = AudioDeviceStart(device, w->proc)) != noErr) {
        if (w->proc) AudioDeviceDestroyIOProcID(device, w->proc);
        free(w);
        if (err) *err = st;
        return NULL;
    }
    if (err) *err = noErr;
    return w;
}

void daf_tone_writer_stop(daf_tone_writer *w)
{
    if (!w) return;
    AudioDeviceStop(w->device, w->proc);
    AudioDeviceDestroyIOProcID(w->device, w->proc);
    free(w);
}
