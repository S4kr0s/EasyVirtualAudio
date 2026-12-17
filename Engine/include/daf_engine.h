// Device glue around daf_core: one IOProc captures the source device (input streams only),
// a second IOProc renders into the driver's hidden feeder device.
// All functions are for one control thread, except read_meters/get_stats which may be called
// from any thread.
#ifndef DAF_ENGINE_H
#define DAF_ENGINE_H

#include "daf_params.h"
#include "daf_vring.h"

#include <CoreAudio/CoreAudio.h>

typedef struct daf_engine daf_engine;

daf_engine *daf_engine_create(void);
void daf_engine_destroy(daf_engine *e);

// Blocking; returns noErr when capture and output are running.
// Feeder mode: renders through an output IOProc on the driver's hidden feeder device.
OSStatus daf_engine_start(daf_engine *e, AudioObjectID source, AudioObjectID feeder,
                          uint32_t feeder_buffer_frames);
// Push mode: the capture IOProc writes straight into the driver's shared-memory ring
// (driver clock: sample t at anchor + t * ticks_per_frame). The app produces no audio output,
// so screen capture can't record the virtual mics.
OSStatus daf_engine_start_push(daf_engine *e, AudioObjectID source, daf_vring *ring, uint64_t anchor,
                               double ticks_per_frame);

// Live monitor: monitored slots (daf_params.monitor_mask) on `device`, channels
// channel/channel+1. Device 0 turns it off. Remembered across restarts; never interrupts capture.
OSStatus daf_engine_set_monitor(daf_engine *e, AudioObjectID device, uint32_t channel);
int daf_engine_monitor_active(daf_engine *e);
void daf_engine_get_monitor_stats(daf_engine *e, daf_engine_stats *stats);
void daf_engine_stop(daf_engine *e);
int daf_engine_is_running(daf_engine *e);
uint32_t daf_engine_input_channels(daf_engine *e);

// Remembered across restarts.
void daf_engine_publish(daf_engine *e, const daf_params *params);
void daf_engine_set_test_tone(daf_engine *e, int32_t channel, double hz, float amplitude);

void daf_engine_read_meters(daf_engine *e, float *in_peaks, uint32_t n, float *mic_peaks);
void daf_engine_get_stats(daf_engine *e, daf_engine_stats *stats);

// Switch one direction's streams off for an IOProc (shared by engine and probe recorder).
void daf_disable_io_streams(AudioObjectID dev, AudioDeviceIOProcID proc, AudioObjectPropertyScope scope);

#endif
