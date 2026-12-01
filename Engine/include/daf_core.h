// The realtime core, independent of any device. Tests drive it with simulated clocks.
//
//   capture:  de-interleave the source into a planar ring, meters, test tone, timing snapshot
//   renderer: rate control -> sinc resampling of the used inputs -> gain/pan matrix
//
// A core has one main renderer (the 16-channel slot mix for the driver) and can have more
// renderers reading the same input ring independently, each with its own output clock and
// rate — e.g. the live monitor on a hardware output.
#ifndef DAF_CORE_H
#define DAF_CORE_H

#include "daf_params.h"
#include "daf_rt.h"
#include "daf_vring.h"

#include <CoreAudio/CoreAudioTypes.h>

#define DAF_OUT_CHANNELS 16
#define DAF_INPUT_RING_FRAMES 16384u
#define DAF_PUSH_CHUNK 256u

typedef struct daf_core daf_core;
typedef struct daf_renderer daf_renderer;

typedef struct {
    uint32_t in_channels;         // 1..DAF_MAX_INPUTS
    double in_rate;               // nominal source rate
    double out_rate;              // nominal rate of the main renderer (48000)
    uint32_t max_out_frames;      // largest render block
    double host_ticks_per_second; // 1e9 * denom / numer
} daf_core_config;

typedef enum {
    DAF_SINK_SLOTS = 0,   // 16 channels: slot k -> channels 2k, 2k+1 (the driver's layout)
    DAF_SINK_MONITOR = 1, // monitored slots summed to one stereo pair of an output device
} daf_sink_kind;

typedef struct {
    daf_sink_kind kind;
    double out_rate;
    uint32_t max_out_frames;
    uint32_t monitor_channel; // DAF_SINK_MONITOR: first output channel (0-based) of the pair
} daf_renderer_config;

daf_core *daf_core_create(const daf_core_config *cfg);
void daf_core_destroy(daf_core *core);

DAF_RT void daf_core_capture(daf_core *core, const AudioBufferList *in, const AudioTimeStamp *in_time);

// Main renderer into a 16-channel buffer (the feeder device's output).
DAF_RT void daf_core_render(daf_core *core, AudioBufferList *out, const AudioTimeStamp *out_time,
                            const AudioTimeStamp *now);

// Main renderer straight into the driver's loopback ring, on the driver's clock
// (sample time t plays at anchor + t * ticks_per_frame). Called from the capture callback
// right after daf_core_capture; keeps the ring filled a little ahead of `now_host`.
DAF_RT void daf_core_push(daf_core *core, daf_vring *ring, uint64_t now_host, uint64_t anchor,
                          double ticks_per_frame);

// Additional renderers (non-realtime create/destroy; the core must outlive them).
daf_renderer *daf_renderer_create(daf_core *core, const daf_renderer_config *cfg);
void daf_renderer_destroy(daf_renderer *r);
DAF_RT void daf_renderer_render(daf_renderer *r, AudioBufferList *out, const AudioTimeStamp *out_time,
                                const AudioTimeStamp *now);
void daf_renderer_publish(daf_renderer *r, const daf_params *params);
void daf_renderer_get_stats(daf_renderer *r, daf_engine_stats *stats);

// Control side (any single non-realtime thread).
void daf_core_publish(daf_core *core, const daf_params *params);
void daf_core_set_test_tone(daf_core *core, int32_t channel, double hz, float amplitude);
// Peaks since the previous call; in_peaks has room for n entries, mic_peaks for 16.
void daf_core_read_meters(daf_core *core, float *in_peaks, uint32_t n, float *mic_peaks);
void daf_core_get_stats(daf_core *core, daf_engine_stats *stats);

#endif
