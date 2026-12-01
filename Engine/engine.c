#include "daf_engine.h"

#include "daf_core.h"
#include "daf_protocol.h"
#include "daf_rt.h"

#include <mach/mach_time.h>
#include <pthread.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

// What the capture IOProc needs in push mode (stable address inside the engine).
typedef struct {
    daf_core *core;
    daf_vring *ring;
    uint64_t anchor;
    double ticks_per_frame;
} push_target;

struct daf_engine {
    pthread_mutex_t lock; // control side only; never taken on IO threads
    daf_core *core;
    AudioObjectID source, feeder;
    AudioDeviceIOProcID in_proc, out_proc;
    int running;
    push_target push; // push.ring != NULL: shared-memory mode, no feeder IOProc

    // live monitor: an extra renderer playing monitored slots on an output device
    AudioObjectID monitor_device;
    uint32_t monitor_channel;
    AudioDeviceIOProcID monitor_proc;
    daf_renderer *monitor;

    daf_params params;
    int have_params;
    int32_t tone_channel;
    double tone_hz;
    float tone_amp;
};

static DAF_RT OSStatus capture_proc(AudioObjectID device, const AudioTimeStamp *now,
                                    const AudioBufferList *in, const AudioTimeStamp *in_time,
                                    AudioBufferList *out, const AudioTimeStamp *out_time,
                                    void *ctx)
{
    (void)device, (void)now, (void)out, (void)out_time;
    daf_core_capture((daf_core *)ctx, in, in_time);
    return noErr;
}

static DAF_RT OSStatus capture_push_proc(AudioObjectID device, const AudioTimeStamp *now,
                                         const AudioBufferList *in, const AudioTimeStamp *in_time,
                                         AudioBufferList *out, const AudioTimeStamp *out_time,
                                         void *ctx)
{
    (void)device, (void)out, (void)out_time;
    push_target *t = ctx;
    daf_core_capture(t->core, in, in_time);
    const uint64_t now_host = (now && (now->mFlags & kAudioTimeStampHostTimeValid))
                                  ? now->mHostTime
                                  : (in_time ? in_time->mHostTime : 0);
    daf_core_push(t->core, t->ring, now_host, t->anchor, t->ticks_per_frame);
    return noErr;
}

static DAF_RT OSStatus monitor_proc(AudioObjectID device, const AudioTimeStamp *now,
                                    const AudioBufferList *in, const AudioTimeStamp *in_time,
                                    AudioBufferList *out, const AudioTimeStamp *out_time, void *ctx)
{
    (void)device, (void)in, (void)in_time;
    daf_renderer_render((daf_renderer *)ctx, out, out_time, now);
    return noErr;
}

static DAF_RT OSStatus feeder_proc(AudioObjectID device, const AudioTimeStamp *now,
                                   const AudioBufferList *in, const AudioTimeStamp *in_time,
                                   AudioBufferList *out, const AudioTimeStamp *out_time, void *ctx)
{
    (void)device, (void)in, (void)in_time;
    daf_core_render((daf_core *)ctx, out, out_time, now);
    return noErr;
}

static OSStatus get_prop(AudioObjectID obj, AudioObjectPropertySelector sel,
                         AudioObjectPropertyScope scope, UInt32 size, void *out)
{
    AudioObjectPropertyAddress a = {sel, scope, kAudioObjectPropertyElementMain};
    return AudioObjectGetPropertyData(obj, &a, 0, NULL, &size, out);
}

static uint32_t stream_channels(AudioObjectID dev, AudioObjectPropertyScope scope,
                                uint32_t *buffers)
{
    AudioObjectPropertyAddress a = {kAudioDevicePropertyStreamConfiguration, scope,
                                    kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(dev, &a, 0, NULL, &size) != noErr || size == 0) {
        return 0;
    }
    AudioBufferList *list = malloc(size);
    if (!list) {
        return 0;
    }
    uint32_t channels = 0;
    if (AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, list) == noErr) {
        for (UInt32 i = 0; i < list->mNumberBuffers; i++) {
            channels += list->mBuffers[i].mNumberChannels;
        }
        if (buffers) {
            *buffers = list->mNumberBuffers;
        }
    }
    free(list);
    return channels;
}

// Switch one direction's streams off for an IOProc: the capture IOProc never plays into the
// source, and the monitor IOProc never records from its output device.
static void disable_streams(AudioObjectID dev, AudioDeviceIOProcID proc, AudioObjectPropertyScope scope)
{
    AudioObjectPropertyAddress sa = {kAudioDevicePropertyStreams, scope,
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
    AudioObjectPropertyAddress ua = {kAudioDevicePropertyIOProcStreamUsage, scope,
                                     kAudioObjectPropertyElementMain};
    AudioObjectSetPropertyData(dev, &ua, 0, NULL, usage_size, usage);
    free(usage);
}

daf_engine *daf_engine_create(void)
{
    daf_engine *e = calloc(1, sizeof(daf_engine));
    if (!e) {
        return NULL;
    }
    pthread_mutex_init(&e->lock, NULL);
    e->tone_channel = -1;
    return e;
}

void daf_engine_destroy(daf_engine *e)
{
    if (!e) {
        return;
    }
    daf_engine_stop(e);
    pthread_mutex_destroy(&e->lock);
    free(e);
}

static void monitor_stop_locked(daf_engine *e)
{
    if (e->monitor_proc) {
        AudioDeviceStop(e->monitor_device, e->monitor_proc);
        AudioDeviceDestroyIOProcID(e->monitor_device, e->monitor_proc);
        e->monitor_proc = NULL;
    }
    daf_renderer_destroy(e->monitor);
    e->monitor = NULL;
}

static OSStatus monitor_start_locked(daf_engine *e)
{
    monitor_stop_locked(e);
    if (!e->core || !e->monitor_device) {
        return noErr;
    }
    const AudioObjectID dev = e->monitor_device;
    Float64 rate = 0;
    OSStatus st = get_prop(dev, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal,
                           sizeof(rate), &rate);
    if (st != noErr || rate <= 0) {
        return st ? st : kAudioHardwareBadDeviceError;
    }
    AudioValueRange range = {0, 0};
    get_prop(dev, kAudioDevicePropertyBufferFrameSizeRange, kAudioObjectPropertyScopeGlobal,
             sizeof(range), &range);
    uint32_t max_frames = (uint32_t)range.mMaximum;
    if (max_frames < 4096) {
        max_frames = 4096;
    }
    const daf_renderer_config cfg = {
        .kind = DAF_SINK_MONITOR,
        .out_rate = rate,
        .max_out_frames = max_frames,
        .monitor_channel = e->monitor_channel,
    };
    e->monitor = daf_renderer_create(e->core, &cfg);
    if (!e->monitor) {
        return kAudioHardwareUnspecifiedError;
    }
    if (e->have_params) {
        daf_renderer_publish(e->monitor, &e->params);
    }
    if ((st = AudioDeviceCreateIOProcID(dev, monitor_proc, e->monitor, &e->monitor_proc)) != noErr) {
        e->monitor_proc = NULL;
        monitor_stop_locked(e);
        return st;
    }
    disable_streams(dev, e->monitor_proc, kAudioObjectPropertyScopeInput);
    if ((st = AudioDeviceStart(dev, e->monitor_proc)) != noErr) {
        monitor_stop_locked(e);
        return st;
    }
    return noErr;
}

static void teardown_locked(daf_engine *e)
{
    monitor_stop_locked(e);
    if (e->push.ring) {
        daf_vring_set_feeder_running(e->push.ring, 0);
    }
    if (e->in_proc) {
        AudioDeviceStop(e->source, e->in_proc);
    }
    if (e->out_proc) {
        AudioDeviceStop(e->feeder, e->out_proc);
    }
    if (e->in_proc) {
        AudioDeviceDestroyIOProcID(e->source, e->in_proc);
        e->in_proc = NULL;
    }
    if (e->out_proc) {
        AudioDeviceDestroyIOProcID(e->feeder, e->out_proc);
        e->out_proc = NULL;
    }
    daf_core_destroy(e->core);
    e->core = NULL;
    e->running = 0;
    memset(&e->push, 0, sizeof(e->push));
}

// Starts capture from `source` and rendering into either the feeder device (feeder != 0) or
// the driver's shared-memory ring (ring != NULL). Caller holds the lock.
static OSStatus start_locked(daf_engine *e, AudioObjectID source, AudioObjectID feeder,
                             uint32_t feeder_buffer_frames, daf_vring *ring, uint64_t anchor,
                             double ticks_per_frame)
{
    teardown_locked(e);

    OSStatus st = noErr;
    Float64 in_rate = 0, out_rate = DAF_SAMPLE_RATE;
    if ((st = get_prop(source, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal,
                       sizeof(in_rate), &in_rate)) != noErr) {
        goto fail;
    }
    uint32_t in_channels = stream_channels(source, kAudioObjectPropertyScopeInput, NULL);
    if (in_channels == 0 || in_rate <= 0) {
        st = kAudioHardwareBadDeviceError;
        goto fail;
    }
    if (in_channels > DAF_MAX_INPUTS) {
        in_channels = DAF_MAX_INPUTS;
    }

    uint32_t max_out = 4096;
    if (!ring) {
        uint32_t out_buffers = 0;
        const uint32_t out_channels = stream_channels(feeder, kAudioObjectPropertyScopeOutput, &out_buffers);
        if ((st = get_prop(feeder, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal,
                           sizeof(out_rate), &out_rate)) != noErr) {
            goto fail;
        }
        if (out_channels != DAF_OUT_CHANNELS || out_buffers != 1 || out_rate != DAF_SAMPLE_RATE) {
            st = kAudioHardwareBadDeviceError;
            goto fail;
        }
        // Our buffer size request on the feeder only affects this process's IO on it.
        if (feeder_buffer_frames) {
            UInt32 frames = feeder_buffer_frames;
            AudioObjectPropertyAddress a = {kAudioDevicePropertyBufferFrameSize,
                                            kAudioObjectPropertyScopeGlobal,
                                            kAudioObjectPropertyElementMain};
            AudioObjectSetPropertyData(feeder, &a, 0, NULL, sizeof(frames), &frames);
        }
        AudioValueRange range = {0, 0};
        get_prop(feeder, kAudioDevicePropertyBufferFrameSizeRange, kAudioObjectPropertyScopeGlobal,
                 sizeof(range), &range);
        UInt32 cur_frames = 0;
        get_prop(feeder, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal,
                 sizeof(cur_frames), &cur_frames);
        if ((uint32_t)range.mMaximum > max_out) {
            max_out = (uint32_t)range.mMaximum;
        }
        if (cur_frames > max_out) {
            max_out = cur_frames;
        }
    }

    mach_timebase_info_data_t tb = {0, 0};
    mach_timebase_info(&tb);
    const daf_core_config cfg = {
        .in_channels = in_channels,
        .in_rate = in_rate,
        .out_rate = out_rate,
        .max_out_frames = max_out,
        .host_ticks_per_second = 1e9 * (double)tb.denom / (double)tb.numer,
    };
    e->core = daf_core_create(&cfg);
    if (!e->core) {
        st = kAudioHardwareUnspecifiedError;
        goto fail;
    }
    if (e->have_params) {
        daf_core_publish(e->core, &e->params);
    }
    daf_core_set_test_tone(e->core, e->tone_channel, e->tone_hz, e->tone_amp);

    e->source = source;
    e->feeder = ring ? 0 : feeder;
    if (ring) {
        e->push = (push_target){e->core, ring, anchor, ticks_per_frame};
        if ((st = AudioDeviceCreateIOProcID(source, capture_push_proc, &e->push, &e->in_proc)) != noErr) {
            goto fail;
        }
    } else if ((st = AudioDeviceCreateIOProcID(feeder, feeder_proc, e->core, &e->out_proc)) != noErr ||
               (st = AudioDeviceCreateIOProcID(source, capture_proc, e->core, &e->in_proc)) != noErr) {
        goto fail;
    }
    disable_streams(source, e->in_proc, kAudioObjectPropertyScopeOutput);

    if (e->out_proc && (st = AudioDeviceStart(feeder, e->out_proc)) != noErr) {
        goto fail;
    }
    if ((st = AudioDeviceStart(source, e->in_proc)) != noErr) {
        goto fail;
    }
    if (ring) {
        daf_vring_set_feeder_running(ring, 1);
    }
    e->running = 1;
    // A monitor problem must never take the virtual mics down.
    monitor_start_locked(e);
    return noErr;

fail:
    teardown_locked(e);
    return st ? st : kAudioHardwareUnspecifiedError;
}

OSStatus daf_engine_start(daf_engine *e, AudioObjectID source, AudioObjectID feeder,
                          uint32_t feeder_buffer_frames)
{
    pthread_mutex_lock(&e->lock);
    const OSStatus st = start_locked(e, source, feeder, feeder_buffer_frames, NULL, 0, 0);
    pthread_mutex_unlock(&e->lock);
    return st;
}

OSStatus daf_engine_start_push(daf_engine *e, AudioObjectID source, daf_vring *ring, uint64_t anchor,
                               double ticks_per_frame)
{
    if (!ring || ticks_per_frame <= 0) {
        return kAudioHardwareIllegalOperationError;
    }
    pthread_mutex_lock(&e->lock);
    const OSStatus st = start_locked(e, source, 0, 0, ring, anchor, ticks_per_frame);
    pthread_mutex_unlock(&e->lock);
    return st;
}

OSStatus daf_engine_set_monitor(daf_engine *e, AudioObjectID device, uint32_t channel)
{
    pthread_mutex_lock(&e->lock);
    e->monitor_device = device;
    e->monitor_channel = channel;
    const OSStatus st = e->running ? monitor_start_locked(e) : noErr;
    pthread_mutex_unlock(&e->lock);
    return st;
}

int daf_engine_monitor_active(daf_engine *e)
{
    pthread_mutex_lock(&e->lock);
    const int active = e->monitor_proc ? 1 : 0;
    pthread_mutex_unlock(&e->lock);
    return active;
}

void daf_engine_get_monitor_stats(daf_engine *e, daf_engine_stats *stats)
{
    if (pthread_mutex_trylock(&e->lock) != 0) {
        memset(stats, 0, sizeof(*stats));
        return;
    }
    if (e->monitor) {
        daf_renderer_get_stats(e->monitor, stats);
    } else {
        memset(stats, 0, sizeof(*stats));
    }
    pthread_mutex_unlock(&e->lock);
}

void daf_engine_stop(daf_engine *e)
{
    pthread_mutex_lock(&e->lock);
    teardown_locked(e);
    pthread_mutex_unlock(&e->lock);
}

int daf_engine_is_running(daf_engine *e)
{
    pthread_mutex_lock(&e->lock);
    const int r = e->running;
    pthread_mutex_unlock(&e->lock);
    return r;
}

uint32_t daf_engine_input_channels(daf_engine *e)
{
    pthread_mutex_lock(&e->lock);
    daf_engine_stats st;
    uint32_t n = 0;
    if (e->core) {
        daf_core_get_stats(e->core, &st);
        n = st.in_channels;
    }
    pthread_mutex_unlock(&e->lock);
    return n;
}

void daf_engine_publish(daf_engine *e, const daf_params *params)
{
    pthread_mutex_lock(&e->lock);
    e->params = *params;
    e->have_params = 1;
    if (e->core) {
        daf_core_publish(e->core, params);
    }
    if (e->monitor) {
        daf_renderer_publish(e->monitor, params);
    }
    pthread_mutex_unlock(&e->lock);
}

void daf_engine_set_test_tone(daf_engine *e, int32_t channel, double hz, float amplitude)
{
    pthread_mutex_lock(&e->lock);
    e->tone_channel = channel;
    e->tone_hz = hz;
    e->tone_amp = amplitude;
    if (e->core) {
        daf_core_set_test_tone(e->core, channel, hz, amplitude);
    }
    pthread_mutex_unlock(&e->lock);
}

// Meters and stats never wait for a (possibly slow) start/stop on the control thread.
void daf_engine_read_meters(daf_engine *e, float *in_peaks, uint32_t n, float *mic_peaks)
{
    if (pthread_mutex_trylock(&e->lock) != 0) {
        memset(in_peaks, 0, n * sizeof(float));
        if (mic_peaks) {
            memset(mic_peaks, 0, DAF_OUT_CHANNELS * sizeof(float));
        }
        return;
    }
    if (e->core) {
        daf_core_read_meters(e->core, in_peaks, n, mic_peaks);
    } else {
        memset(in_peaks, 0, n * sizeof(float));
        if (mic_peaks) {
            memset(mic_peaks, 0, DAF_OUT_CHANNELS * sizeof(float));
        }
    }
    pthread_mutex_unlock(&e->lock);
}

void daf_engine_get_stats(daf_engine *e, daf_engine_stats *stats)
{
    if (pthread_mutex_trylock(&e->lock) != 0) {
        memset(stats, 0, sizeof(*stats));
        return;
    }
    if (e->core) {
        daf_core_get_stats(e->core, stats);
    } else {
        memset(stats, 0, sizeof(*stats));
    }
    pthread_mutex_unlock(&e->lock);
}
