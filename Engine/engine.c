#include "daf_engine.h"
#include "daf_core.h"
#include "daf_protocol.h"
#include "daf_rt.h"
#include <mach/mach_time.h>
#include <pthread.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

typedef struct { daf_core *core; daf_vring *ring; uint64_t anchor; double tpf; } push_target;
struct daf_engine {
    pthread_mutex_t lock;
    daf_core *core;
    daf_renderer *monitor;
    AudioObjectID source, feeder, monitor_device;
    AudioDeviceIOProcID in_proc, out_proc, monitor_proc;
    int running, have_params;
    push_target push;
    uint32_t monitor_channel;
    daf_params params;
    int32_t tone_channel;
    double tone_hz;
    float tone_amp;
};

#define IOPROC_ARGS AudioObjectID d, const AudioTimeStamp *now, const AudioBufferList *in, \
    const AudioTimeStamp *in_t, AudioBufferList *out, const AudioTimeStamp *out_t, void *ctx
static DAF_RT OSStatus capture_proc(IOPROC_ARGS) { (void)d,(void)now,(void)out,(void)out_t; daf_core_capture(ctx, in, in_t); return noErr; }
static DAF_RT OSStatus render_proc(IOPROC_ARGS) { (void)d,(void)in,(void)in_t; daf_renderer_render(ctx, out, out_t, now); return noErr; }
static DAF_RT OSStatus feeder_proc(IOPROC_ARGS) { (void)d,(void)in,(void)in_t; daf_core_render(ctx, out, out_t, now); return noErr; }
static DAF_RT OSStatus capture_push_proc(IOPROC_ARGS) {
    (void)d,(void)out,(void)out_t; push_target *t = ctx;
    daf_core_capture(t->core, in, in_t);
    const uint64_t nh = (now && (now->mFlags & kAudioTimeStampHostTimeValid)) ? now->mHostTime : (in_t ? in_t->mHostTime : 0);
    daf_core_push(t->core, t->ring, nh, t->anchor, t->tpf);
    return noErr;
}

OSStatus daf_hal_prop(AudioObjectID obj, AudioObjectPropertySelector sel, AudioObjectPropertyScope scope, UInt32 size, void *out) {
    AudioObjectPropertyAddress a = {sel, scope, kAudioObjectPropertyElementMain};
    return AudioObjectGetPropertyData(obj, &a, 0, NULL, &size, out);
}

uint32_t daf_hal_channels(AudioObjectID dev, AudioObjectPropertyScope scope, uint32_t *buffers, uint32_t *first_buf_ch) {
    AudioObjectPropertyAddress a = {kAudioDevicePropertyStreamConfiguration, scope, kAudioObjectPropertyElementMain};
    UInt32 size = 0; uint32_t ch = 0;
    if (AudioObjectGetPropertyDataSize(dev, &a, 0, NULL, &size) != noErr || size < sizeof(AudioBufferList)) return 0;
    AudioBufferList *list = malloc(size);
    if (list && AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, list) == noErr && size >= sizeof(AudioBufferList)) {
        for (UInt32 i = 0; i < list->mNumberBuffers; i++) ch += list->mBuffers[i].mNumberChannels;
        if (buffers) *buffers = list->mNumberBuffers;
        if (first_buf_ch) *first_buf_ch = list->mNumberBuffers ? list->mBuffers[0].mNumberChannels : 0;
    }
    free(list); return ch;
}

static void disable_io_streams(AudioObjectID dev, AudioDeviceIOProcID proc, AudioObjectPropertyScope scope) {
    AudioObjectPropertyAddress sa = {kAudioDevicePropertyStreams, scope, kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(dev, &sa, 0, NULL, &size) != noErr || size < sizeof(AudioObjectID)) return;
    const UInt32 n = size / sizeof(AudioObjectID), usz = (UInt32)(offsetof(AudioHardwareIOProcStreamUsage, mStreamIsOn) + n * sizeof(UInt32));
    AudioHardwareIOProcStreamUsage *u = calloc(1, usz);
    if (!u) return;
    u->mIOProc = (void *)proc; u->mNumberStreams = n;
    AudioObjectPropertyAddress ua = {kAudioDevicePropertyIOProcStreamUsage, scope, kAudioObjectPropertyElementMain};
    AudioObjectSetPropertyData(dev, &ua, 0, NULL, usz, u);
    free(u);
}

OSStatus daf_hal_start_proc(AudioObjectID dev, AudioDeviceIOProc proc, void *ctx, AudioObjectPropertyScope disable_scope, AudioDeviceIOProcID *out) {
    OSStatus st = AudioDeviceCreateIOProcID(dev, proc, ctx, out);
    if (st != noErr) { *out = NULL; return st; }
    if (disable_scope) disable_io_streams(dev, *out, disable_scope);
    if ((st = AudioDeviceStart(dev, *out)) != noErr) { AudioDeviceDestroyIOProcID(dev, *out); *out = NULL; }
    return st;
}

void daf_hal_stop_proc(AudioObjectID dev, AudioDeviceIOProcID *proc) {
    if (!proc || !*proc) return;
    AudioDeviceStop(dev, *proc); AudioDeviceDestroyIOProcID(dev, *proc); *proc = NULL;
}

static uint32_t max_buf_frames(AudioObjectID dev, uint32_t floor_f) {
    AudioValueRange range = {0, 0}; UInt32 cur = 0;
    daf_hal_prop(dev, kAudioDevicePropertyBufferFrameSizeRange, kAudioObjectPropertyScopeGlobal, sizeof(range), &range);
    daf_hal_prop(dev, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal, sizeof(cur), &cur);
    uint32_t m = (uint32_t)range.mMaximum > floor_f ? (uint32_t)range.mMaximum : floor_f;
    return cur > m ? cur : m;
}

daf_engine *daf_engine_create(void) {
    daf_engine *e = calloc(1, sizeof(daf_engine));
    if (e) { pthread_mutex_init(&e->lock, NULL); e->tone_channel = -1; }
    return e;
}

void daf_engine_destroy(daf_engine *e) {
    if (!e) return;
    daf_engine_stop(e); pthread_mutex_destroy(&e->lock); free(e);
}

static void monitor_stop_locked(daf_engine *e) {
    daf_hal_stop_proc(e->monitor_device, &e->monitor_proc);
    daf_renderer_destroy(e->monitor); e->monitor = NULL;
}

static OSStatus monitor_start_locked(daf_engine *e) {
    monitor_stop_locked(e);
    if (!e->core || !e->monitor_device) return noErr;
    Float64 rate = 0;
    OSStatus st = daf_hal_prop(e->monitor_device, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, sizeof(rate), &rate);
    if (st != noErr || rate <= 0) return st ? st : kAudioHardwareBadDeviceError;
    const daf_renderer_config cfg = {DAF_SINK_MONITOR, rate, max_buf_frames(e->monitor_device, 4096), e->monitor_channel};
    if (!(e->monitor = daf_renderer_create(e->core, &cfg))) return kAudioHardwareUnspecifiedError;
    if (e->have_params) daf_renderer_publish(e->monitor, &e->params);
    if ((st = daf_hal_start_proc(e->monitor_device, render_proc, e->monitor, kAudioObjectPropertyScopeInput, &e->monitor_proc)) != noErr) {
        monitor_stop_locked(e); return st;
    }
    return noErr;
}

static void teardown_locked(daf_engine *e) {
    monitor_stop_locked(e);
    if (e->push.ring) daf_vring_set_feeder_running(e->push.ring, 0);
    if (e->in_proc) AudioDeviceStop(e->source, e->in_proc);
    if (e->out_proc) AudioDeviceStop(e->feeder, e->out_proc);
    if (e->in_proc) { AudioDeviceDestroyIOProcID(e->source, e->in_proc); e->in_proc = NULL; }
    if (e->out_proc) { AudioDeviceDestroyIOProcID(e->feeder, e->out_proc); e->out_proc = NULL; }
    daf_core_destroy(e->core); e->core = NULL; e->running = 0; memset(&e->push, 0, sizeof(e->push));
}

static OSStatus start_locked(daf_engine *e, AudioObjectID src, AudioObjectID fdr, uint32_t fbuf,
                             daf_vring *ring, uint64_t anchor, double tpf) {
    teardown_locked(e);
    OSStatus st = noErr; Float64 in_rate = 0, out_rate = DAF_SAMPLE_RATE;
    if ((st = daf_hal_prop(src, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, sizeof(in_rate), &in_rate)) != noErr) goto fail;
    uint32_t in_ch = daf_hal_channels(src, kAudioObjectPropertyScopeInput, NULL, NULL);
    if (!in_ch || in_rate <= 0) { st = kAudioHardwareBadDeviceError; goto fail; }
    if (in_ch > DAF_MAX_INPUTS) in_ch = DAF_MAX_INPUTS;

    uint32_t max_out = ring ? DAF_PUSH_CHUNK : 4096;
    if (!ring) {
        uint32_t ob = 0, oc = daf_hal_channels(fdr, kAudioObjectPropertyScopeOutput, &ob, NULL);
        if ((st = daf_hal_prop(fdr, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, sizeof(out_rate), &out_rate)) != noErr) goto fail;
        if (oc != DAF_OUT_CHANNELS || ob != 1 || out_rate != DAF_SAMPLE_RATE) { st = kAudioHardwareBadDeviceError; goto fail; }
        if (fbuf) {
            UInt32 f = fbuf; AudioObjectPropertyAddress a = {kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
            AudioObjectSetPropertyData(fdr, &a, 0, NULL, sizeof(f), &f);
        }
        max_out = max_buf_frames(fdr, max_out);
    }

    mach_timebase_info_data_t tb = {0, 0}; mach_timebase_info(&tb);
    if (!tb.numer || !tb.denom) { st = kAudioHardwareUnspecifiedError; goto fail; }
    const daf_core_config cfg = {in_ch, in_rate, out_rate, max_out, 1e9 * (double)tb.denom / (double)tb.numer};
    if (!(e->core = daf_core_create(&cfg))) { st = kAudioHardwareUnspecifiedError; goto fail; }
    if (e->have_params) daf_core_publish(e->core, &e->params);
    daf_core_set_test_tone(e->core, e->tone_channel, e->tone_hz, e->tone_amp);

    e->source = src; e->feeder = ring ? 0 : fdr;
    if (ring) {
        e->push = (push_target){e->core, ring, anchor, tpf};
        if ((st = daf_hal_start_proc(src, capture_push_proc, &e->push, kAudioObjectPropertyScopeOutput, &e->in_proc)) != noErr) goto fail;
        daf_vring_set_feeder_running(ring, 1);
    } else if ((st = daf_hal_start_proc(fdr, feeder_proc, e->core, 0, &e->out_proc)) != noErr ||
               (st = daf_hal_start_proc(src, capture_proc, e->core, kAudioObjectPropertyScopeOutput, &e->in_proc)) != noErr) goto fail;
    e->running = 1; monitor_start_locked(e);
    return noErr;
fail:
    teardown_locked(e); return st ? st : kAudioHardwareUnspecifiedError;
}

OSStatus daf_engine_start(daf_engine *e, AudioObjectID s, AudioObjectID f, uint32_t b) {
    if (!e) return kAudioHardwareIllegalOperationError;
    pthread_mutex_lock(&e->lock); OSStatus st = start_locked(e, s, f, b, NULL, 0, 0); pthread_mutex_unlock(&e->lock); return st;
}
OSStatus daf_engine_start_push(daf_engine *e, AudioObjectID s, daf_vring *r, uint64_t a, double tpf) {
    if (!e || !r || !(tpf > 0.0)) return kAudioHardwareIllegalOperationError;
    pthread_mutex_lock(&e->lock); OSStatus st = start_locked(e, s, 0, 0, r, a, tpf); pthread_mutex_unlock(&e->lock); return st;
}
OSStatus daf_engine_set_monitor(daf_engine *e, AudioObjectID dev, uint32_t ch) {
    if (!e) return kAudioHardwareIllegalOperationError;
    pthread_mutex_lock(&e->lock); e->monitor_device = dev; e->monitor_channel = ch;
    OSStatus st = e->running ? monitor_start_locked(e) : noErr; pthread_mutex_unlock(&e->lock); return st;
}
void daf_engine_stop(daf_engine *e) { if (!e) return; pthread_mutex_lock(&e->lock); teardown_locked(e); pthread_mutex_unlock(&e->lock); }
int daf_engine_monitor_active(daf_engine *e) { if (!e) return 0; pthread_mutex_lock(&e->lock); int a = e->monitor_proc ? 1 : 0; pthread_mutex_unlock(&e->lock); return a; }
int daf_engine_is_running(daf_engine *e) { if (!e) return 0; pthread_mutex_lock(&e->lock); int r = e->running; pthread_mutex_unlock(&e->lock); return r; }
void daf_engine_publish(daf_engine *e, const daf_params *p) {
    if (!e || !p) return;
    pthread_mutex_lock(&e->lock); e->params = *p; e->have_params = 1;
    if (e->core) daf_core_publish(e->core, p);
    if (e->monitor) daf_renderer_publish(e->monitor, p);
    pthread_mutex_unlock(&e->lock);
}
void daf_engine_set_test_tone(daf_engine *e, int32_t ch, double hz, float amp) {
    if (!e) return;
    pthread_mutex_lock(&e->lock); e->tone_channel = ch; e->tone_hz = hz; e->tone_amp = amp;
    if (e->core) daf_core_set_test_tone(e->core, ch, hz, amp);
    pthread_mutex_unlock(&e->lock);
}
static void read_stats(daf_engine *e, int mon, daf_engine_stats *st) {
    if (!st) return;
    if (!e || pthread_mutex_trylock(&e->lock) != 0) { memset(st, 0, sizeof(*st)); return; }
    if (mon && e->monitor) daf_renderer_get_stats(e->monitor, st);
    else if (!mon && e->core) daf_core_get_stats(e->core, st);
    else memset(st, 0, sizeof(*st));
    pthread_mutex_unlock(&e->lock);
}
void daf_engine_get_stats(daf_engine *e, daf_engine_stats *st) { read_stats(e, 0, st); }
void daf_engine_get_monitor_stats(daf_engine *e, daf_engine_stats *st) { read_stats(e, 1, st); }
void daf_engine_read_meters(daf_engine *e, float *in_p, uint32_t n, float *mic_p) {
    if (e && pthread_mutex_trylock(&e->lock) == 0) {
        if (e->core) { daf_core_read_meters(e->core, in_p, n, mic_p); pthread_mutex_unlock(&e->lock); return; }
        pthread_mutex_unlock(&e->lock);
    }
    if (in_p) memset(in_p, 0, n * sizeof(float));
    if (mic_p) memset(mic_p, 0, DAF_OUT_CHANNELS * sizeof(float));
}
