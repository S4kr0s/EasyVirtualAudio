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
typedef struct { uint32_t in_channels; double in_rate, out_rate; uint32_t max_out_frames; double host_ticks_per_second; } daf_core_config;
typedef enum { DAF_SINK_SLOTS = 0, DAF_SINK_MONITOR = 1 } daf_sink_kind;
typedef struct { daf_sink_kind kind; double out_rate; uint32_t max_out_frames, monitor_channel; } daf_renderer_config;

daf_core *daf_core_create(const daf_core_config *cfg);
void daf_core_destroy(daf_core *core);
DAF_RT void daf_core_capture(daf_core *core, const AudioBufferList *in, const AudioTimeStamp *in_time);
DAF_RT void daf_core_render(daf_core *core, AudioBufferList *out, const AudioTimeStamp *out_time, const AudioTimeStamp *now);
DAF_RT void daf_core_push(daf_core *core, daf_vring *ring, uint64_t now_host, uint64_t anchor, double ticks_per_frame);

daf_renderer *daf_renderer_create(daf_core *core, const daf_renderer_config *cfg);
void daf_renderer_destroy(daf_renderer *r);
DAF_RT void daf_renderer_render(daf_renderer *r, AudioBufferList *out, const AudioTimeStamp *out_time, const AudioTimeStamp *now);
void daf_renderer_publish(daf_renderer *r, const daf_params *params);
void daf_renderer_get_stats(daf_renderer *r, daf_engine_stats *stats);

void daf_core_publish(daf_core *core, const daf_params *params);
void daf_core_set_test_tone(daf_core *core, int32_t channel, double hz, float amplitude);
void daf_core_read_meters(daf_core *core, float *in_peaks, uint32_t n, float *mic_peaks);
void daf_core_get_stats(daf_core *core, daf_engine_stats *stats);
#endif
