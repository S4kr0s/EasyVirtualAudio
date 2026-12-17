#ifndef DAF_ENGINE_H
#define DAF_ENGINE_H
#include "daf_params.h"
#include "daf_vring.h"
#include <CoreAudio/CoreAudio.h>

typedef struct daf_engine daf_engine;
daf_engine *daf_engine_create(void);
void daf_engine_destroy(daf_engine *e);
OSStatus daf_engine_start(daf_engine *e, AudioObjectID source, AudioObjectID feeder, uint32_t feeder_buffer_frames);
OSStatus daf_engine_start_push(daf_engine *e, AudioObjectID source, daf_vring *ring, uint64_t anchor, double ticks_per_frame);
OSStatus daf_engine_set_monitor(daf_engine *e, AudioObjectID device, uint32_t channel);
int daf_engine_monitor_active(daf_engine *e);
void daf_engine_get_monitor_stats(daf_engine *e, daf_engine_stats *stats);
void daf_engine_stop(daf_engine *e);
int daf_engine_is_running(daf_engine *e);
void daf_engine_publish(daf_engine *e, const daf_params *params);
void daf_engine_set_test_tone(daf_engine *e, int32_t channel, double hz, float amplitude);
void daf_engine_read_meters(daf_engine *e, float *in_peaks, uint32_t n, float *mic_peaks);
void daf_engine_get_stats(daf_engine *e, daf_engine_stats *stats);

OSStatus daf_hal_prop(AudioObjectID obj, AudioObjectPropertySelector sel, AudioObjectPropertyScope scope, UInt32 size, void *out);
uint32_t daf_hal_channels(AudioObjectID dev, AudioObjectPropertyScope scope, uint32_t *buffers, uint32_t *first_buf_ch);
OSStatus daf_hal_start_proc(AudioObjectID dev, AudioDeviceIOProc proc, void *ctx, AudioObjectPropertyScope disable_scope, AudioDeviceIOProcID *out);
void daf_hal_stop_proc(AudioObjectID dev, AudioDeviceIOProcID *proc);
#endif
