#ifndef DAF_PROBE_IO_H
#define DAF_PROBE_IO_H
#include <CoreAudio/CoreAudio.h>

typedef struct daf_recorder daf_recorder;
typedef struct {
    uint64_t cycles, frames, overflows, discontinuities, rate_scalar_valid, first_host_time, last_host_time;
    double rate_scalar_min, rate_scalar_max, rate_scalar_last, first_sample_time, last_sample_time;
    uint32_t block_min, block_max;
} daf_recorder_timing;

daf_recorder *daf_recorder_start(AudioObjectID device, uint32_t capacity_frames, OSStatus *err);
void daf_recorder_stop(daf_recorder *r);
uint32_t daf_recorder_channels(const daf_recorder *r);
uint32_t daf_recorder_read(daf_recorder *r, float *out, uint32_t max_frames);
void daf_recorder_get_timing(daf_recorder *r, daf_recorder_timing *t);

typedef struct daf_tone_writer daf_tone_writer;
daf_tone_writer *daf_tone_writer_start(AudioObjectID device, const double *hz, uint32_t n, float amplitude, OSStatus *err);
void daf_tone_writer_stop(daf_tone_writer *w);
#endif
