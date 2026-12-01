#include "daf_vring.h"

#include "daf_protocol.h"
#include "daf_rt.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define VRING_MASK ((int64_t)DAF_VRING_FRAMES - 1)
#define STAMP_INVALID INT64_MIN

struct daf_vring {
    // Slot-major so a mic read is one contiguous run of stereo frames.
    float data[DAF_MAX_SLOTS][DAF_VRING_FRAMES][DAF_MIC_CHANNELS];
    _Atomic int64_t stamp[DAF_VRING_FRAMES];
    _Atomic uint64_t frames_written;
    _Atomic uint32_t feeder_running;
    _Atomic uint64_t read_frames[DAF_MAX_SLOTS];
    _Atomic uint64_t gap_frames[DAF_MAX_SLOTS];
    _Atomic uint64_t gap_frames_while_feeding[DAF_MAX_SLOTS];
};

_Static_assert(DAF_FEEDER_CHANNELS == DAF_MAX_SLOTS * DAF_MIC_CHANNELS, "feeder layout");
_Static_assert((DAF_VRING_FRAMES & (DAF_VRING_FRAMES - 1)) == 0, "ring size must be a power of two");

size_t daf_vring_bytes(void)
{
    return sizeof(daf_vring);
}

daf_vring *daf_vring_init_at(void *mem)
{
    daf_vring *r = mem;
    memset(r, 0, sizeof(daf_vring));
    for (uint32_t i = 0; i < DAF_VRING_FRAMES; i++) {
        atomic_init(&r->stamp[i], STAMP_INVALID);
    }
    return r;
}

daf_vring *daf_vring_create(void)
{
    void *mem = malloc(sizeof(daf_vring));
    return mem ? daf_vring_init_at(mem) : NULL;
}

void daf_vring_destroy(daf_vring *r)
{
    free(r);
}

DAF_RT void daf_vring_write(daf_vring *r, int64_t sample_time, const float *interleaved,
                            uint32_t frames)
{
    for (uint32_t f = 0; f < frames; f++) {
        const int64_t t = sample_time + (int64_t)f;
        const int64_t i = t & VRING_MASK;
        // Seqlock-style: invalidate, publish the data, then stamp it.
        atomic_store_explicit(&r->stamp[i], STAMP_INVALID, memory_order_relaxed);
        atomic_thread_fence(memory_order_release);
        const float *src = interleaved + (size_t)f * DAF_FEEDER_CHANNELS;
        for (uint32_t s = 0; s < DAF_MAX_SLOTS; s++) {
            r->data[s][i][0] = src[2 * s];
            r->data[s][i][1] = src[2 * s + 1];
        }
        atomic_store_explicit(&r->stamp[i], t, memory_order_release);
    }
    atomic_fetch_add_explicit(&r->frames_written, frames, memory_order_relaxed);
}

DAF_RT void daf_vring_read(daf_vring *r, uint32_t slot, int64_t sample_time, float *out,
                           uint32_t frames)
{
    if (DAF_UNLIKELY(slot >= DAF_MAX_SLOTS)) {
        memset(out, 0, (size_t)frames * DAF_MIC_CHANNELS * sizeof(float));
        return;
    }
    uint64_t gaps = 0;
    for (uint32_t f = 0; f < frames; f++) {
        const int64_t t = sample_time + (int64_t)f;
        const int64_t i = t & VRING_MASK;
        float *dst = out + (size_t)f * DAF_MIC_CHANNELS;
        if (atomic_load_explicit(&r->stamp[i], memory_order_acquire) == t) {
            const float l = r->data[slot][i][0];
            const float rr = r->data[slot][i][1];
            atomic_thread_fence(memory_order_acquire);
            if (DAF_LIKELY(atomic_load_explicit(&r->stamp[i], memory_order_relaxed) == t)) {
                dst[0] = l;
                dst[1] = rr;
                continue;
            }
        }
        dst[0] = 0.0f;
        dst[1] = 0.0f;
        gaps++;
    }
    atomic_fetch_add_explicit(&r->read_frames[slot], frames, memory_order_relaxed);
    if (gaps) {
        atomic_fetch_add_explicit(&r->gap_frames[slot], gaps, memory_order_relaxed);
        if (atomic_load_explicit(&r->feeder_running, memory_order_relaxed)) {
            atomic_fetch_add_explicit(&r->gap_frames_while_feeding[slot], gaps,
                                      memory_order_relaxed);
        }
    }
}

void daf_vring_set_feeder_running(daf_vring *r, int running)
{
    atomic_store_explicit(&r->feeder_running, running ? 1u : 0u, memory_order_relaxed);
}

void daf_vring_get_stats(const daf_vring *r, daf_vring_stats *out)
{
    daf_vring *m = (daf_vring *)r; // atomic loads take non-const pointers
    out->frames_written = atomic_load_explicit(&m->frames_written, memory_order_relaxed);
    out->feeder_running = atomic_load_explicit(&m->feeder_running, memory_order_relaxed);
    for (uint32_t s = 0; s < DAF_MAX_SLOTS; s++) {
        out->read_frames[s] = atomic_load_explicit(&m->read_frames[s], memory_order_relaxed);
        out->gap_frames[s] = atomic_load_explicit(&m->gap_frames[s], memory_order_relaxed);
        out->gap_frames_while_feeding[s] =
            atomic_load_explicit(&m->gap_frames_while_feeding[s], memory_order_relaxed);
    }
}
