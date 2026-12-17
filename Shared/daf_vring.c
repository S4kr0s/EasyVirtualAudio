#include "daf_vring.h"
#include "daf_protocol.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define VRING_MASK ((int64_t)DAF_VRING_FRAMES - 1)
#define STAMP_INVALID INT64_MIN
#if defined(__has_feature) && __has_feature(thread_sanitizer)
#define VRING_PUB memory_order_release
#define VRING_CON memory_order_acquire
#else
#define VRING_PUB memory_order_relaxed
#define VRING_CON memory_order_relaxed
#endif

struct daf_vring {
    float data[DAF_MAX_SLOTS][DAF_VRING_FRAMES][DAF_MIC_CHANNELS];
    _Atomic int64_t stamp[DAF_VRING_FRAMES];
    uint8_t written_mask[DAF_VRING_FRAMES];
    _Atomic uint64_t frames_written;
    _Atomic uint32_t feeder_running;
    _Atomic uint64_t read_frames[DAF_MAX_SLOTS], gap_frames[DAF_MAX_SLOTS], gap_frames_while_feeding[DAF_MAX_SLOTS];
};
_Static_assert(DAF_FEEDER_CHANNELS == DAF_MAX_SLOTS * DAF_MIC_CHANNELS && (DAF_VRING_FRAMES & (DAF_VRING_FRAMES - 1)) == 0, "layout");

size_t daf_vring_bytes(void) { return sizeof(daf_vring); }
void daf_vring_destroy(daf_vring *r) { free(r); }
daf_vring *daf_vring_create(void) { return daf_vring_init_at(malloc(sizeof(daf_vring))); }
daf_vring *daf_vring_init_at(void *mem) {
    if (!mem) return NULL;
    daf_vring *r = memset(mem, 0, sizeof(daf_vring));
    for (uint32_t i = 0; i < DAF_VRING_FRAMES; i++) atomic_init(&r->stamp[i], STAMP_INVALID);
    return r;
}

static DAF_RT void store_stamps(_Atomic int64_t *s, uint32_t st, uint32_t n, int64_t base, int seq, memory_order o) {
    for (uint32_t f = 0; f < n; f++) atomic_store_explicit(&s[(st + f) & VRING_MASK], seq ? base + (int64_t)f : base, o);
}
static DAF_RT int check_stamps(const _Atomic int64_t *stamps, uint32_t st, uint32_t n, int64_t t0, memory_order o) {
    _Atomic int64_t *s = (_Atomic int64_t *)stamps;
    for (uint32_t f = 0; f < n; f++)
        if (DAF_UNLIKELY(atomic_load_explicit(&s[(st + f) & VRING_MASK], o) != t0 + (int64_t)f)) return 0;
    return 1;
}

static DAF_RT void copy_slot_run(const daf_vring *r, uint32_t slot, uint8_t bit, uint32_t idx, float *dst, uint32_t n) {
    uint8_t all = bit, any = 0; const uint8_t *mask = r->written_mask + idx;
    for (uint32_t f = 0; f < n; f++) { const uint8_t b = mask[f] & bit; all &= b; any |= b; }
    if (DAF_LIKELY(all)) memcpy(dst, r->data[slot][idx], (size_t)n * DAF_MIC_CHANNELS * sizeof(float));
    else if (!any) memset(dst, 0, (size_t)n * DAF_MIC_CHANNELS * sizeof(float));
    else {
        const float (*src)[DAF_MIC_CHANNELS] = r->data[slot] + idx;
        for (uint32_t f = 0; f < n; f++) {
            const int on = (mask[f] & bit) != 0;
            dst[2u * f] = on ? src[f][0] : 0.0f; dst[2u * f + 1u] = on ? src[f][1] : 0.0f;
        }
    }
}

DAF_RT void daf_vring_write_masked(daf_vring *r, int64_t st_time, const float *in, uint32_t frames, uint8_t slot_mask) {
    if (DAF_UNLIKELY(!r || !frames || (slot_mask && !in))) return;
    uint32_t n = frames;
    if (DAF_UNLIKELY(n > DAF_VRING_FRAMES)) {
        const uint32_t skip = n - DAF_VRING_FRAMES;
        st_time += (int64_t)skip; if (in) in += (size_t)skip * DAF_FEEDER_CHANNELS; n = DAF_VRING_FRAMES;
    }
    const uint32_t start = (uint32_t)(st_time & VRING_MASK), first = DAF_VRING_FRAMES - start < n ? DAF_VRING_FRAMES - start : n;
    store_stamps(r->stamp, start, n, STAMP_INVALID, 0, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    for (uint8_t m = slot_mask; m; m &= (uint8_t)(m - 1u)) {
        const uint32_t s = (uint32_t)__builtin_ctz(m);
        float (*dst)[DAF_MIC_CHANNELS] = r->data[s]; const float *src = in + 2u * s;
        for (uint32_t f = 0; f < n; f++, src += DAF_FEEDER_CHANNELS) {
            const uint32_t idx = (start + f) & (DAF_VRING_FRAMES - 1u);
            dst[idx][0] = src[0]; dst[idx][1] = src[1];
        }
    }
    memset(r->written_mask + start, slot_mask, first);
    if (n > first) memset(r->written_mask, slot_mask, n - first);
    atomic_thread_fence(memory_order_release);
    store_stamps(r->stamp, start, n, st_time, 1, VRING_PUB);
    DAF_AADD(&r->frames_written, frames);
}

DAF_RT void daf_vring_write(daf_vring *r, int64_t t, const float *in, uint32_t frames) { daf_vring_write_masked(r, t, in, frames, 0xFFu); }

DAF_RT void daf_vring_read(daf_vring *r, uint32_t slot, int64_t st_time, float *out, uint32_t frames) {
    if (DAF_UNLIKELY(!out || !frames)) return;
    if (DAF_UNLIKELY(!r || slot >= DAF_MAX_SLOTS)) { memset(out, 0, (size_t)frames * DAF_MIC_CHANNELS * sizeof(float)); return; }
    const uint8_t bit = (uint8_t)(1u << slot);
    if (DAF_LIKELY(frames <= DAF_VRING_FRAMES)) {
        const uint32_t start = (uint32_t)(st_time & VRING_MASK), first = DAF_VRING_FRAMES - start < frames ? DAF_VRING_FRAMES - start : frames;
        if (DAF_LIKELY(check_stamps(r->stamp, start, frames, st_time, VRING_CON))) {
            atomic_thread_fence(memory_order_acquire);
            copy_slot_run(r, slot, bit, start, out, first);
            if (frames > first) copy_slot_run(r, slot, bit, 0, out + (size_t)first * DAF_MIC_CHANNELS, frames - first);
            atomic_thread_fence(memory_order_acquire);
            if (DAF_LIKELY(check_stamps(r->stamp, start, frames, st_time, memory_order_relaxed))) { DAF_AADD(&r->read_frames[slot], frames); return; }
        }
    }
    uint64_t gaps = 0;
    for (uint32_t f = 0; f < frames; f++) {
        const int64_t t = st_time + (int64_t)f, i = t & VRING_MASK; float *dst = out + (size_t)f * DAF_MIC_CHANNELS;
        if (atomic_load_explicit(&r->stamp[i], memory_order_acquire) == t) {
            const uint8_t m = r->written_mask[i] & bit;
            const float l = m ? r->data[slot][i][0] : 0.0f, rr = m ? r->data[slot][i][1] : 0.0f;
            atomic_thread_fence(memory_order_acquire);
            if (DAF_LIKELY(DAF_ALOAD(&r->stamp[i]) == t)) { dst[0] = l; dst[1] = rr; continue; }
        }
        dst[0] = dst[1] = 0.0f; gaps++;
    }
    DAF_AADD(&r->read_frames[slot], frames);
    if (gaps) { DAF_AADD(&r->gap_frames[slot], gaps); if (DAF_ALOAD(&r->feeder_running)) DAF_AADD(&r->gap_frames_while_feeding[slot], gaps); }
}

void daf_vring_set_feeder_running(daf_vring *r, int running) { if (r) DAF_ASTORE(&r->feeder_running, running ? 1u : 0u); }
void daf_vring_get_stats(const daf_vring *r, daf_vring_stats *out) {
    if (!out) return;
    if (!r) { memset(out, 0, sizeof(*out)); return; }
    daf_vring *m = (daf_vring *)r;
    out->frames_written = DAF_ALOAD(&m->frames_written); out->feeder_running = DAF_ALOAD(&m->feeder_running);
    for (uint32_t s = 0; s < DAF_MAX_SLOTS; s++) {
        out->read_frames[s] = DAF_ALOAD(&m->read_frames[s]); out->gap_frames[s] = DAF_ALOAD(&m->gap_frames[s]);
        out->gap_frames_while_feeding[s] = DAF_ALOAD(&m->gap_frames_while_feeding[s]);
    }
}
