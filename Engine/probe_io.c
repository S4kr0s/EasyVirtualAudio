#include "daf_probe_io.h"

#include "daf_rt.h"

#include <math.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#define MAX_TONE_CHANNELS 64

struct daf_recorder {
    AudioObjectID device;
    AudioDeviceIOProcID proc;
    uint32_t channels;
    uint32_t capacity; // frames, power of two
    float *ring;
    _Atomic uint64_t written;
    _Atomic uint64_t read;
    _Atomic uint64_t overflows;

    // timing (IO thread writes, reader samples; plain fields guarded by a seqlock-free copy)
    _Atomic uint64_t cycles, frames, discontinuities, rs_valid;
    _Atomic double rs_min, rs_max, rs_last;
    _Atomic uint32_t block_min, block_max;
    _Atomic double first_st, last_st;
    _Atomic uint64_t first_ht, last_ht;
    double expected_st;
    int have_expected;
};

static void disable_output_streams(AudioObjectID dev, AudioDeviceIOProcID proc)
{
    AudioObjectPropertyAddress sa = {kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput,
                                     kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(dev, &sa, 0, NULL, &size) != noErr || size == 0) {
        return;
    }
    const UInt32 n = size / sizeof(AudioObjectID);
    const UInt32 usage_size = (UInt32)(offsetof(AudioHardwareIOProcStreamUsage, mStreamIsOn) + n * sizeof(UInt32));
    AudioHardwareIOProcStreamUsage *usage = calloc(1, usage_size);
    if (!usage) {
        return;
    }
    usage->mIOProc = (void *)proc;
    usage->mNumberStreams = n;
    AudioObjectPropertyAddress ua = {kAudioDevicePropertyIOProcStreamUsage,
                                     kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain};
    AudioObjectSetPropertyData(dev, &ua, 0, NULL, usage_size, usage);
    free(usage);
}

static DAF_RT OSStatus recorder_proc(AudioObjectID device, const AudioTimeStamp *now,
                                     const AudioBufferList *in, const AudioTimeStamp *in_time,
                                     AudioBufferList *out, const AudioTimeStamp *out_time, void *ctx)
{
    (void)device, (void)now, (void)out, (void)out_time;
    daf_recorder *r = ctx;
    if (!in || in->mNumberBuffers == 0 || !in->mBuffers[0].mData) {
        return noErr;
    }
    const AudioBuffer *b = &in->mBuffers[0];
    const uint32_t ch = b->mNumberChannels;
    if (ch == 0) {
        return noErr;
    }
    const uint32_t n = b->mDataByteSize / (ch * (uint32_t)sizeof(float));
    const float *src = b->mData;

    // timing
    const uint64_t cycles = atomic_fetch_add_explicit(&r->cycles, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&r->frames, n, memory_order_relaxed);
    if (in_time) {
        if (cycles == 0) {
            atomic_store_explicit(&r->first_st, in_time->mSampleTime, memory_order_relaxed);
            atomic_store_explicit(&r->first_ht, in_time->mHostTime, memory_order_relaxed);
        }
        atomic_store_explicit(&r->last_st, in_time->mSampleTime, memory_order_relaxed);
        atomic_store_explicit(&r->last_ht, in_time->mHostTime, memory_order_relaxed);
        if (r->have_expected) {
            const double d = in_time->mSampleTime - r->expected_st;
            if (d > 0.5 || d < -0.5) {
                atomic_fetch_add_explicit(&r->discontinuities, 1, memory_order_relaxed);
            }
        }
        r->expected_st = in_time->mSampleTime + n;
        r->have_expected = 1;
        if (in_time->mFlags & kAudioTimeStampRateScalarValid) {
            const double rs = in_time->mRateScalar;
            atomic_fetch_add_explicit(&r->rs_valid, 1, memory_order_relaxed);
            atomic_store_explicit(&r->rs_last, rs, memory_order_relaxed);
            if (rs < atomic_load_explicit(&r->rs_min, memory_order_relaxed)) {
                atomic_store_explicit(&r->rs_min, rs, memory_order_relaxed);
            }
            if (rs > atomic_load_explicit(&r->rs_max, memory_order_relaxed)) {
                atomic_store_explicit(&r->rs_max, rs, memory_order_relaxed);
            }
        }
    }
    if (n < atomic_load_explicit(&r->block_min, memory_order_relaxed)) {
        atomic_store_explicit(&r->block_min, n, memory_order_relaxed);
    }
    if (n > atomic_load_explicit(&r->block_max, memory_order_relaxed)) {
        atomic_store_explicit(&r->block_max, n, memory_order_relaxed);
    }

    // ring (only the first r->channels channels)
    const uint64_t w = atomic_load_explicit(&r->written, memory_order_relaxed);
    const uint64_t rd = atomic_load_explicit(&r->read, memory_order_acquire);
    uint32_t space = r->capacity - (uint32_t)(w - rd);
    uint32_t take = n < space ? n : space;
    if (take < n) {
        atomic_fetch_add_explicit(&r->overflows, n - take, memory_order_relaxed);
    }
    const uint32_t rc = r->channels;
    for (uint32_t f = 0; f < take; f++) {
        float *dst = r->ring + (size_t)((w + f) & (r->capacity - 1)) * rc;
        for (uint32_t c = 0; c < rc; c++) {
            dst[c] = c < ch ? src[(size_t)f * ch + c] : 0.0f;
        }
    }
    atomic_store_explicit(&r->written, w + take, memory_order_release);
    return noErr;
}

daf_recorder *daf_recorder_start(AudioObjectID device, uint32_t capacity_frames, OSStatus *err)
{
    OSStatus st = noErr;
    AudioObjectPropertyAddress a = {kAudioDevicePropertyStreamConfiguration,
                                    kAudioObjectPropertyScopeInput, kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    uint32_t channels = 0;
    if ((st = AudioObjectGetPropertyDataSize(device, &a, 0, NULL, &size)) == noErr && size > 0) {
        AudioBufferList *list = malloc(size);
        if (list && AudioObjectGetPropertyData(device, &a, 0, NULL, &size, list) == noErr &&
            list->mNumberBuffers > 0) {
            channels = list->mBuffers[0].mNumberChannels;
        }
        free(list);
    }
    if (channels == 0) {
        if (err) {
            *err = st ? st : kAudioHardwareBadDeviceError;
        }
        return NULL;
    }
    uint32_t cap = 1;
    while (cap < capacity_frames) {
        cap <<= 1;
    }
    daf_recorder *r = calloc(1, sizeof(daf_recorder));
    r->ring = calloc((size_t)cap * channels, sizeof(float));
    r->device = device;
    r->channels = channels;
    r->capacity = cap;
    atomic_init(&r->rs_min, 1e9);
    atomic_init(&r->rs_max, 0.0);
    atomic_init(&r->block_min, UINT32_MAX);
    if ((st = AudioDeviceCreateIOProcID(device, recorder_proc, r, &r->proc)) != noErr) {
        goto fail;
    }
    disable_output_streams(device, r->proc);
    if ((st = AudioDeviceStart(device, r->proc)) != noErr) {
        goto fail;
    }
    if (err) {
        *err = noErr;
    }
    return r;
fail:
    if (r->proc) {
        AudioDeviceDestroyIOProcID(device, r->proc);
    }
    free(r->ring);
    free(r);
    if (err) {
        *err = st;
    }
    return NULL;
}

void daf_recorder_stop(daf_recorder *r)
{
    if (!r) {
        return;
    }
    AudioDeviceStop(r->device, r->proc);
    AudioDeviceDestroyIOProcID(r->device, r->proc);
    free(r->ring);
    free(r);
}

uint32_t daf_recorder_channels(const daf_recorder *r)
{
    return r->channels;
}

uint32_t daf_recorder_read(daf_recorder *r, float *out, uint32_t max_frames)
{
    const uint64_t w = atomic_load_explicit(&r->written, memory_order_acquire);
    const uint64_t rd = atomic_load_explicit(&r->read, memory_order_relaxed);
    uint32_t avail = (uint32_t)(w - rd);
    if (avail > max_frames) {
        avail = max_frames;
    }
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
    t->cycles = atomic_load(&r->cycles);
    t->frames = atomic_load(&r->frames);
    t->overflows = atomic_load(&r->overflows);
    t->discontinuities = atomic_load(&r->discontinuities);
    t->rate_scalar_valid = atomic_load(&r->rs_valid);
    t->rate_scalar_min = atomic_load(&r->rs_min);
    t->rate_scalar_max = atomic_load(&r->rs_max);
    t->rate_scalar_last = atomic_load(&r->rs_last);
    t->block_min = atomic_load(&r->block_min);
    t->block_max = atomic_load(&r->block_max);
    t->first_sample_time = atomic_load(&r->first_st);
    t->last_sample_time = atomic_load(&r->last_st);
    t->first_host_time = atomic_load(&r->first_ht);
    t->last_host_time = atomic_load(&r->last_ht);
}

struct daf_tone_writer {
    AudioObjectID device;
    AudioDeviceIOProcID proc;
    uint32_t n;
    float amp;
    double cr[MAX_TONE_CHANNELS], ci[MAX_TONE_CHANNELS];
    double re[MAX_TONE_CHANNELS], im[MAX_TONE_CHANNELS];
    int on[MAX_TONE_CHANNELS];
};

static DAF_RT OSStatus tone_proc(AudioObjectID device, const AudioTimeStamp *now,
                                 const AudioBufferList *in, const AudioTimeStamp *in_time,
                                 AudioBufferList *out, const AudioTimeStamp *out_time, void *ctx)
{
    (void)device, (void)now, (void)in, (void)in_time, (void)out_time;
    daf_tone_writer *w = ctx;
    if (!out || out->mNumberBuffers == 0 || !out->mBuffers[0].mData) {
        return noErr;
    }
    AudioBuffer *b = &out->mBuffers[0];
    const uint32_t ch = b->mNumberChannels;
    const uint32_t frames = b->mDataByteSize / (ch * (uint32_t)sizeof(float));
    float *dst = b->mData;
    memset(dst, 0, b->mDataByteSize);
    for (uint32_t c = 0; c < ch && c < w->n; c++) {
        if (!w->on[c]) {
            continue;
        }
        double re = w->re[c], im = w->im[c];
        const double cr = w->cr[c], ci = w->ci[c];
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

daf_tone_writer *daf_tone_writer_start(AudioObjectID device, const double *hz, uint32_t n,
                                       float amplitude, OSStatus *err)
{
    Float64 rate = 0;
    UInt32 size = sizeof(rate);
    AudioObjectPropertyAddress a = {kAudioDevicePropertyNominalSampleRate,
                                    kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    OSStatus st = AudioObjectGetPropertyData(device, &a, 0, NULL, &size, &rate);
    if (st != noErr || rate <= 0) {
        if (err) {
            *err = st ? st : kAudioHardwareBadDeviceError;
        }
        return NULL;
    }
    daf_tone_writer *w = calloc(1, sizeof(daf_tone_writer));
    w->device = device;
    w->n = n > MAX_TONE_CHANNELS ? MAX_TONE_CHANNELS : n;
    w->amp = amplitude;
    for (uint32_t c = 0; c < w->n; c++) {
        w->on[c] = hz[c] > 0;
        const double om = 2.0 * M_PI * hz[c] / rate;
        w->cr[c] = cos(om);
        w->ci[c] = sin(om);
        w->re[c] = 1.0;
        w->im[c] = 0.0;
    }
    if ((st = AudioDeviceCreateIOProcID(device, tone_proc, w, &w->proc)) != noErr ||
        (st = AudioDeviceStart(device, w->proc)) != noErr) {
        if (w->proc) {
            AudioDeviceDestroyIOProcID(device, w->proc);
        }
        free(w);
        if (err) {
            *err = st;
        }
        return NULL;
    }
    if (err) {
        *err = noErr;
    }
    return w;
}

void daf_tone_writer_stop(daf_tone_writer *w)
{
    if (!w) {
        return;
    }
    AudioDeviceStop(w->device, w->proc);
    AudioDeviceDestroyIOProcID(w->device, w->proc);
    free(w);
}
