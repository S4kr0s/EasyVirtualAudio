// Small realtime-safe IO helpers for the eva-probe diagnostics tool:
//  - recorder: captures a device's first input stream into a lock-free ring, with timing stats
//  - tone writer: plays phase-continuous sines on a device's first output stream
#ifndef DAF_PROBE_IO_H
#define DAF_PROBE_IO_H

#include <CoreAudio/CoreAudio.h>

typedef struct daf_recorder daf_recorder;

typedef struct {
    uint64_t cycles;
    uint64_t frames;
    uint64_t overflows;        // frames dropped because the reader fell behind
    uint64_t discontinuities;  // sample-time jumps between IO cycles
    uint64_t rate_scalar_valid;
    double rate_scalar_min, rate_scalar_max, rate_scalar_last;
    uint32_t block_min, block_max;
    double first_sample_time, last_sample_time;
    uint64_t first_host_time, last_host_time;
} daf_recorder_timing;

daf_recorder *daf_recorder_start(AudioObjectID device, uint32_t capacity_frames, OSStatus *err);
void daf_recorder_stop(daf_recorder *r);
uint32_t daf_recorder_channels(const daf_recorder *r);
// Interleaved frames; returns how many were copied.
uint32_t daf_recorder_read(daf_recorder *r, float *out, uint32_t max_frames);
void daf_recorder_get_timing(daf_recorder *r, daf_recorder_timing *t);

typedef struct daf_tone_writer daf_tone_writer;

// hz[c] <= 0 leaves channel c silent. Channels beyond n are silent.
daf_tone_writer *daf_tone_writer_start(AudioObjectID device, const double *hz, uint32_t n,
                                       float amplitude, OSStatus *err);
void daf_tone_writer_stop(daf_tone_writer *w);

#endif
