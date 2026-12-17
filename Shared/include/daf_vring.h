// Loopback ring between the hidden feeder device and the mic slot devices.
// Indexed by sample time; every frame carries the sample time it was written for, so a
// reader can tell fresh data from stale data without any shared read/write cursor.
#ifndef DAF_VRING_H
#define DAF_VRING_H

#include "daf_rt.h"

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct daf_vring daf_vring;

typedef struct {
    uint64_t frames_written;
    uint32_t feeder_running;
    uint64_t read_frames[8];
    uint64_t gap_frames[8];
    uint64_t gap_frames_while_feeding[8];
} daf_vring_stats;

// Non-realtime: allocates and clears the ring once.
daf_vring *daf_vring_create(void);
// Size of the ring, and in-place initialization (e.g. inside shared memory).
size_t daf_vring_bytes(void);
daf_vring *daf_vring_init_at(void *mem);
void daf_vring_destroy(daf_vring *r);

// Realtime writer (single feeder IO thread). `interleaved` holds DAF_FEEDER_CHANNELS floats per frame.
DAF_RT void daf_vring_write(daf_vring *r, int64_t sample_time, const float *interleaved, uint32_t frames);
// Variant that only writes slots whose bit is set in `slot_mask`; unmasked slots read as silence.
DAF_RT void daf_vring_write_masked(daf_vring *r, int64_t sample_time, const float *interleaved,
                                   uint32_t frames, uint8_t slot_mask);

// Realtime reader (any number of mic IO threads). Writes DAF_MIC_CHANNELS floats per frame;
// frames that were not written for exactly that sample time come out as silence.
DAF_RT void daf_vring_read(daf_vring *r, uint32_t slot, int64_t sample_time, float *out, uint32_t frames);

// "A writer is active": the feeder device's IO or the app writing through shared memory.
void daf_vring_set_feeder_running(daf_vring *r, int running);
void daf_vring_get_stats(const daf_vring *r, daf_vring_stats *out);

#ifdef __cplusplus
}
#endif

#endif
