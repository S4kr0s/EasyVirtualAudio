#include "daf_core.h"

#include "daf_rate_ctrl.h"
#include "daf_resampler.h"
#include "daf_triple.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define RING_MASK ((int64_t)DAF_INPUT_RING_FRAMES - 1)
#define RING_GUARD DAF_RESAMPLER_MAX_TAPS
#define RING_STRIDE (DAF_INPUT_RING_FRAMES + RING_GUARD)
#define RESYNC_MARGIN 96
#define FADE_FRAMES 240
#define ALOAD(p) atomic_load_explicit((p), memory_order_relaxed)
#define ASTORE(p, v) atomic_store_explicit((p), (v), memory_order_relaxed)
#define AADD(p, v) atomic_fetch_add_explicit((p), (v), memory_order_relaxed)

typedef struct {
    _Atomic uint32_t seq;
    _Atomic int64_t written;
    _Atomic uint64_t host_end;
    _Atomic double tpf_in, rs_in;
    _Atomic uint32_t last_block, epoch;
} prod_snapshot;

typedef struct {
    int64_t written;
    uint64_t host_end;
    double tpf_in, rs_in;
    uint32_t last_block, epoch;
} snapshot;

struct daf_renderer {
    daf_core *core;
    daf_renderer_config cfg;
    double nominal_ratio, nominal_tpf_out;

    daf_triple params;
    daf_resampler rs;
    daf_rate_ctrl rc;
    float *scratch; // in_channels * max_out_frames
    float *mix;     // 16 * (monitor ? max_out_frames : DAF_PUSH_CHUNK)
    float kernel[DAF_RESAMPLER_MAX_TAPS];
    float cur_gain[DAF_SLOTS][2][DAF_MAX_INPUTS];
    float cur_monitor[DAF_SLOTS];
    uint32_t cur_used_mask, state, seen_epoch, fade_pos;
    uint8_t cur_slot_mask;
    int64_t r_base, resync_after;
    double r_frac;

    _Atomic uint32_t peak[DAF_OUT_CHANNELS];
    _Atomic uint64_t render_cycles, resyncs, underruns, overruns, stalls, epoch_changes, render_errors;
    _Atomic uint32_t st_state, st_locked, st_last_out_block;
    _Atomic double st_ratio, st_latency, st_error, st_target, st_rs_out;
};

struct daf_core {
    daf_core_config cfg;
    double nominal_tpf_in;

    float *ring; // in_channels * RING_STRIDE
    prod_snapshot snap;
    _Atomic uint32_t in_peak[DAF_MAX_INPUTS];
    _Atomic uint64_t capture_cycles, capture_discontinuities, zero_blocks;

    int64_t cap_written;
    double cap_expected_sample_time, tone_re, tone_im;
    int cap_have_expected;
    uint32_t cap_epoch, tone_seen_gen;

    _Atomic int32_t tone_channel;
    _Atomic double tone_cos, tone_sin;
    _Atomic float tone_amp;
    _Atomic uint32_t tone_gen;

    daf_renderer *main;
    int64_t push_w;
    int push_valid;
};

static inline uint32_t float_bits(float f) { uint32_t u; memcpy(&u, &f, sizeof(u)); return u; }
static inline float bits_float(uint32_t u) { float f; memcpy(&f, &u, sizeof(f)); return f; }
static inline float fabs_f(float x) { return x < 0.0f ? -x : x; }
static inline float clamp_unit(float v) { return !(v == v) ? 0.0f : (v > 1.0f ? 1.0f : (v < -1.0f ? -1.0f : v)); }

static DAF_RT void peak_store(_Atomic uint32_t *cell, float value)
{
    uint32_t cur = ALOAD(cell);
    const uint32_t v = float_bits(value);
    while (value > bits_float(cur) &&
           !atomic_compare_exchange_weak_explicit(cell, &cur, v, memory_order_relaxed, memory_order_relaxed)) {
    }
}

static inline DAF_RT double valid_rate_scalar(const AudioTimeStamp *t)
{
    return (t->mFlags & kAudioTimeStampRateScalarValid) && __builtin_isfinite(t->mRateScalar) &&
                   t->mRateScalar > 0.1 && t->mRateScalar < 10.0
               ? t->mRateScalar
               : 1.0;
}

static DAF_RT int read_snapshot(daf_core *c, snapshot *s)
{
    for (int attempt = 0; attempt < 4; attempt++) {
        const uint32_t s1 = atomic_load_explicit(&c->snap.seq, memory_order_acquire);
        if (s1 & 1u) continue;
        s->written = ALOAD(&c->snap.written);
        s->host_end = ALOAD(&c->snap.host_end);
        s->tpf_in = ALOAD(&c->snap.tpf_in);
        s->rs_in = ALOAD(&c->snap.rs_in);
        s->last_block = ALOAD(&c->snap.last_block);
        s->epoch = ALOAD(&c->snap.epoch);
        atomic_thread_fence(memory_order_acquire);
        if (ALOAD(&c->snap.seq) == s1) return 1;
    }
    return 0;
}

// ---------------------------------------------------------------- lifecycle

daf_renderer *daf_renderer_create(daf_core *core, const daf_renderer_config *cfg)
{
    if (!core || !cfg || !__builtin_isfinite(cfg->out_rate) || cfg->out_rate <= 0.0 || cfg->max_out_frames == 0)
        return NULL;
    daf_renderer *r = calloc(1, sizeof(daf_renderer));
    if (!r) return NULL;
    r->core = core;
    r->cfg = *cfg;
    r->nominal_ratio = core->cfg.in_rate / cfg->out_rate;
    r->nominal_tpf_out = core->cfg.host_ticks_per_second / cfg->out_rate;
    const uint32_t mix_frames = cfg->kind == DAF_SINK_MONITOR ? cfg->max_out_frames : DAF_PUSH_CHUNK;
    r->scratch = calloc((size_t)core->cfg.in_channels * cfg->max_out_frames, sizeof(float));
    r->mix = calloc((size_t)DAF_OUT_CHANNELS * mix_frames, sizeof(float));
    if (!r->scratch || !r->mix || daf_resampler_init(&r->rs, r->nominal_ratio) != 0) {
        daf_renderer_destroy(r);
        return NULL;
    }
    daf_params empty;
    daf_params_clear(&empty, core->cfg.in_channels);
    daf_triple_init(&r->params, &empty);
    daf_rate_ctrl_defaults(&r->rc);
    r->state = DAF_STATE_WAITING;
    r->resync_after = -1;
    atomic_init(&r->st_ratio, r->nominal_ratio);
    atomic_init(&r->st_rs_out, 1.0);
    return r;
}

void daf_renderer_destroy(daf_renderer *r)
{
    if (!r) return;
    daf_resampler_free(&r->rs);
    free(r->scratch);
    free(r->mix);
    free(r);
}

daf_core *daf_core_create(const daf_core_config *cfg)
{
    if (!cfg || cfg->in_channels == 0 || cfg->in_channels > DAF_MAX_INPUTS ||
        !__builtin_isfinite(cfg->in_rate) || cfg->in_rate <= 0.0 ||
        !__builtin_isfinite(cfg->out_rate) || cfg->out_rate <= 0.0 || cfg->max_out_frames == 0 ||
        !__builtin_isfinite(cfg->host_ticks_per_second) || cfg->host_ticks_per_second <= 0.0)
        return NULL;
    daf_core *c = calloc(1, sizeof(daf_core));
    if (!c) return NULL;
    c->cfg = *cfg;
    c->nominal_tpf_in = cfg->host_ticks_per_second / cfg->in_rate;
    c->ring = calloc((size_t)cfg->in_channels * RING_STRIDE, sizeof(float));
    const daf_renderer_config main_cfg = {
        .kind = DAF_SINK_SLOTS,
        .out_rate = cfg->out_rate,
        .max_out_frames = cfg->max_out_frames > DAF_PUSH_CHUNK ? cfg->max_out_frames : DAF_PUSH_CHUNK,
    };
    if (!c->ring || !(c->main = daf_renderer_create(c, &main_cfg))) {
        daf_core_destroy(c);
        return NULL;
    }
    atomic_init(&c->tone_channel, -1);
    c->tone_re = 1.0;
    atomic_init(&c->snap.tpf_in, c->nominal_tpf_in);
    atomic_init(&c->snap.rs_in, 1.0);
    return c;
}

void daf_core_destroy(daf_core *c)
{
    if (!c) return;
    daf_renderer_destroy(c->main);
    free(c->ring);
    free(c);
}

// ---------------------------------------------------------------- capture

DAF_RT void daf_core_capture(daf_core *c, const AudioBufferList *in, const AudioTimeStamp *t)
{
    if (!c || !in || in->mNumberBuffers == 0 || !t) return;
    const AudioBuffer *b0 = &in->mBuffers[0];
    if (b0->mNumberChannels == 0) return;
    const uint32_t n = b0->mDataByteSize / (b0->mNumberChannels * (uint32_t)sizeof(float));
    if (n == 0) return;
    const uint32_t nch = c->cfg.in_channels;

    const int st_valid = (t->mFlags & kAudioTimeStampSampleTimeValid) != 0 && __builtin_isfinite(t->mSampleTime);
    if (st_valid && c->cap_have_expected) {
        const double d = t->mSampleTime - c->cap_expected_sample_time;
        if (d > 0.5 || d < -0.5) {
            c->cap_epoch++;
            AADD(&c->capture_discontinuities, 1);
        }
    }
    c->cap_expected_sample_time = st_valid ? t->mSampleTime + (double)n : 0.0;
    c->cap_have_expected = st_valid;

    int all_zero = 1;
    uint32_t ch_base = 0;
    for (uint32_t b = 0; b < in->mNumberBuffers && ch_base < nch; b++) {
        const AudioBuffer *buf = &in->mBuffers[b];
        const float *src = (const float *)buf->mData;
        const uint32_t bch = buf->mNumberChannels;
        if (!src || bch == 0 || (size_t)buf->mDataByteSize < (size_t)n * bch * sizeof(float)) {
            ch_base += bch;
            continue;
        }
        for (uint32_t k = 0; k < bch && ch_base + k < nch; k++) {
            float *ring = c->ring + (size_t)(ch_base + k) * RING_STRIDE;
            float peak = 0.0f;
            for (uint32_t f = 0; f < n; f++) {
                const float v = src[(size_t)f * bch + k];
                const int64_t pos = (c->cap_written + f) & RING_MASK;
                ring[pos] = v;
                if (pos < RING_GUARD) ring[DAF_INPUT_RING_FRAMES + pos] = v;
                const float a = fabs_f(v);
                if (a > peak) peak = a;
            }
            if (peak > 0.0f) {
                all_zero = 0;
                peak_store(&c->in_peak[ch_base + k], peak);
            }
        }
        ch_base += bch;
    }

    const int32_t tone_ch = atomic_load_explicit(&c->tone_channel, memory_order_acquire);
    if (DAF_UNLIKELY(tone_ch >= 0 && (uint32_t)tone_ch < nch)) {
        const uint32_t gen = atomic_load_explicit(&c->tone_gen, memory_order_acquire);
        if (gen != c->tone_seen_gen) { c->tone_seen_gen = gen; c->tone_re = 1.0; c->tone_im = 0.0; }
        const double cr = ALOAD(&c->tone_cos), ci = ALOAD(&c->tone_sin);
        const float amp = ALOAD(&c->tone_amp);
        float *ring = c->ring + (size_t)tone_ch * RING_STRIDE;
        double re = c->tone_re, im = c->tone_im;
        for (uint32_t f = 0; f < n; f++) {
            const float v = amp * (float)im;
            const int64_t pos = (c->cap_written + f) & RING_MASK;
            ring[pos] = v;
            if (pos < RING_GUARD) ring[DAF_INPUT_RING_FRAMES + pos] = v;
            const double nre = re * cr - im * ci;
            im = re * ci + im * cr;
            re = nre;
        }
        const double g = 1.5 - 0.5 * (re * re + im * im);
        c->tone_re = re * g;
        c->tone_im = im * g;
        all_zero = 0;
    }

    if (all_zero) AADD(&c->zero_blocks, 1); else ASTORE(&c->zero_blocks, 0);

    c->cap_written += n;
    const double rs = valid_rate_scalar(t);
    const double tpf = c->nominal_tpf_in * rs;
    const uint64_t host_end = t->mHostTime + (uint64_t)((double)n * tpf);

    const uint32_t seq = ALOAD(&c->snap.seq);
    ASTORE(&c->snap.seq, seq + 1);
    atomic_thread_fence(memory_order_release);
    ASTORE(&c->snap.written, c->cap_written);
    ASTORE(&c->snap.host_end, host_end);
    ASTORE(&c->snap.tpf_in, tpf);
    ASTORE(&c->snap.rs_in, rs);
    ASTORE(&c->snap.last_block, n);
    ASTORE(&c->snap.epoch, c->cap_epoch);
    atomic_store_explicit(&c->snap.seq, seq + 2, memory_order_release);
    AADD(&c->capture_cycles, 1);
}

// ---------------------------------------------------------------- rendering

static DAF_RT double measure_latency(const daf_renderer *r, const snapshot *s, uint64_t out_host,
                                     double tpf_out)
{
    const double behind = (double)(s->written - r->r_base) - r->r_frac;
    return ((double)(int64_t)(out_host - s->host_end) + behind * s->tpf_in) / tpf_out;
}

static DAF_RT uint8_t render_mix(daf_renderer *r, uint32_t m, uint64_t out_host, double rs_out,
                                 uint64_t now_host, float *dst, const daf_params *p)
{
    daf_core *c = r->core;
    snapshot s;
    if (!read_snapshot(c, &s)) return 0;
    const double tpf_out = r->nominal_tpf_out * rs_out;
    ASTORE(&r->st_rs_out, rs_out);

    const double stall_ticks =
        4.0 * (double)(s.last_block ? s.last_block : 512) * s.tpf_in + 0.05 * c->cfg.host_ticks_per_second;
    if (!(s.written > 0 && (double)(int64_t)(now_host - s.host_end) < stall_ticks)) {
        if (r->state != DAF_STATE_WAITING) AADD(&r->stalls, 1);
        r->state = DAF_STATE_WAITING;
        ASTORE(&r->st_state, r->state);
        return 0;
    }
    if (r->state == DAF_STATE_WAITING) r->state = DAF_STATE_RESYNC;
    if (s.epoch != r->seen_epoch) {
        r->seen_epoch = s.epoch;
        if (r->state == DAF_STATE_RUNNING) AADD(&r->epoch_changes, 1);
        r->state = DAF_STATE_RESYNC;
    }

    const uint32_t half = r->rs.taps / 2;
    if (r->state == DAF_STATE_RESYNC) {
        if (s.written <= r->resync_after) { ASTORE(&r->st_state, r->state); return 0; }
        r->resync_after = -1;
        const double rs_in = s.rs_in > 0.0 ? s.rs_in : 1.0;
        const int64_t need =
            (int64_t)s.last_block + (int64_t)((double)m * (r->nominal_ratio * rs_out / rs_in)) + 1 + half + RESYNC_MARGIN;
        if (s.written < need + (int64_t)r->rs.taps) { ASTORE(&r->st_state, r->state); return 0; }
        r->r_base = s.written - need;
        r->r_frac = 0.0;
        daf_rate_ctrl_reset(&r->rc, measure_latency(r, &s, out_host, tpf_out), rs_in, rs_out);
        r->fade_pos = 0;
        r->state = DAF_STATE_RUNNING;
        AADD(&r->resyncs, 1);
    }

    const double latency = measure_latency(r, &s, out_host, tpf_out);
    double ratio = daf_rate_ctrl_update(&r->rc, latency, s.rs_in, rs_out, r->nominal_ratio,
                                        (double)m / r->cfg.out_rate);
    if (DAF_UNLIKELY(!__builtin_isfinite(ratio) || ratio <= 0.0 || ratio > 16.0)) ratio = r->nominal_ratio;

    const int64_t last_needed = r->r_base + (int64_t)(r->r_frac + (double)(m - 1) * ratio) + half + 1;
    if (last_needed > s.written) {
        AADD(&r->underruns, 1);
        r->resync_after = s.written;
        r->state = DAF_STATE_RESYNC;
        ASTORE(&r->st_state, r->state);
        return 0;
    }
    if (s.written - (r->r_base - (int64_t)half) > (int64_t)DAF_INPUT_RING_FRAMES - (int64_t)s.last_block) {
        AADD(&r->overruns, 1);
        r->state = DAF_STATE_RESYNC;
        ASTORE(&r->st_state, r->state);
        return 0;
    }

    const uint32_t nch = c->cfg.in_channels;
    uint32_t used = (p->used_mask | r->cur_used_mask) & (nch < 32 ? ((1u << nch) - 1u) : ~0u);
    uint32_t active_ch[DAF_MAX_INPUTS], n_active = 0;
    for (uint32_t mask = used; mask; mask &= mask - 1u) active_ch[n_active++] = (uint32_t)__builtin_ctz(mask);

    const uint32_t stride = r->cfg.max_out_frames;
    if (n_active == 1) {
        const uint32_t ch = active_ch[0];
        const float *ring_ch = c->ring + (size_t)ch * RING_STRIDE;
        float *sc = r->scratch + (size_t)ch * stride;
        for (uint32_t f = 0; f < m; f++) {
            const double pos = r->r_frac + (double)f * ratio;
            const int64_t ip = (int64_t)pos;
            sc[f] = daf_resampler_eval(&r->rs, pos - (double)ip,
                                       ring_ch + ((r->r_base + ip - (int64_t)half + 1) & RING_MASK));
        }
    } else if (n_active > 1) {
        const uint32_t taps = r->rs.taps;
        for (uint32_t f = 0; f < m; f++) {
            const double pos = r->r_frac + (double)f * ratio;
            const int64_t ip = (int64_t)pos;
            daf_resampler_kernel(&r->rs, pos - (double)ip, r->kernel);
            const int64_t start = (r->r_base + ip - (int64_t)half + 1) & RING_MASK;
            for (uint32_t idx = 0; idx < n_active; idx++) {
                const uint32_t ch = active_ch[idx];
                r->scratch[(size_t)ch * stride + f] =
                    daf_dot(r->kernel, c->ring + (size_t)ch * RING_STRIDE + start, taps);
            }
        }
    }

    uint8_t work_slots = r->cur_slot_mask, next_cur_slots = 0, written_slots = 0;
    for (uint32_t i = 0; i < DAF_SLOTS; i++) if (p->slot_active[i]) work_slots |= (uint8_t)(1u << i);
    const float inv_m = 1.0f / (float)m;
    for (uint8_t sm = work_slots; sm; sm &= (uint8_t)(sm - 1u)) {
        const uint32_t slot = (uint32_t)__builtin_ctz(sm);
        const int active = p->slot_active[slot] != 0;
        for (uint32_t side = 0; side < 2; side++) {
            float *o = dst + 2u * slot + side;
            for (uint32_t idx = 0; idx < n_active; idx++) {
                const uint32_t ch = active_ch[idx];
                const float g1 = active ? p->gain[slot][side][ch] : 0.0f;
                const float g0 = r->cur_gain[slot][side][ch];
                if (g0 == 0.0f && g1 == 0.0f) continue;
                r->cur_gain[slot][side][ch] = g1;
                if (g1 != 0.0f) next_cur_slots |= (uint8_t)(1u << slot);
                written_slots |= (uint8_t)(1u << slot);
                const float *x = r->scratch + (size_t)ch * stride;
                if (g0 == g1) {
                    for (uint32_t f = 0; f < m; f++) o[(size_t)f * DAF_OUT_CHANNELS] += g1 * x[f];
                } else {
                    const float step = (g1 - g0) * inv_m;
                    for (uint32_t f = 0; f < m; f++)
                        o[(size_t)f * DAF_OUT_CHANNELS] += (g0 + step * (float)(f + 1)) * x[f];
                }
            }
        }
    }
    r->cur_used_mask = p->used_mask;
    r->cur_slot_mask = next_cur_slots;

    if (written_slots) {
        float peaks[DAF_OUT_CHANNELS] = {0};
        if (DAF_LIKELY(r->fade_pos >= FADE_FRAMES)) {
            for (uint8_t sm = written_slots; sm; sm &= (uint8_t)(sm - 1u)) {
                const uint32_t k0 = 2u * (uint32_t)__builtin_ctz(sm);
                float pk0 = 0.0f, pk1 = 0.0f;
                for (uint32_t f = 0; f < m; f++) {
                    float *fr = dst + (size_t)f * DAF_OUT_CHANNELS + k0;
                    const float v0 = clamp_unit(fr[0]), v1 = clamp_unit(fr[1]);
                    fr[0] = v0; fr[1] = v1;
                    const float a0 = fabs_f(v0), a1 = fabs_f(v1);
                    if (a0 > pk0) pk0 = a0;
                    if (a1 > pk1) pk1 = a1;
                }
                peaks[k0] = pk0; peaks[k0 + 1u] = pk1;
            }
        } else {
            for (uint32_t f = 0; f < m; f++) {
                const float fade = r->fade_pos < FADE_FRAMES ? (float)(r->fade_pos++) / (float)FADE_FRAMES : 1.0f;
                float *frame = dst + (size_t)f * DAF_OUT_CHANNELS;
                for (uint8_t sm = written_slots; sm; sm &= (uint8_t)(sm - 1u)) {
                    const uint32_t k0 = 2u * (uint32_t)__builtin_ctz(sm);
                    const float v0 = clamp_unit(frame[k0] * fade), v1 = clamp_unit(frame[k0 + 1u] * fade);
                    frame[k0] = v0; frame[k0 + 1u] = v1;
                    const float a0 = fabs_f(v0), a1 = fabs_f(v1);
                    if (a0 > peaks[k0]) peaks[k0] = a0;
                    if (a1 > peaks[k0 + 1u]) peaks[k0 + 1u] = a1;
                }
            }
        }
        for (uint8_t sm = written_slots; sm; sm &= (uint8_t)(sm - 1u)) {
            const uint32_t k0 = 2u * (uint32_t)__builtin_ctz(sm);
            if (peaks[k0] > 0.0f) peak_store(&r->peak[k0], peaks[k0]);
            if (peaks[k0 + 1u] > 0.0f) peak_store(&r->peak[k0 + 1u], peaks[k0 + 1u]);
        }
    } else if (r->fade_pos < FADE_FRAMES) {
        r->fade_pos = r->fade_pos + m > FADE_FRAMES ? FADE_FRAMES : r->fade_pos + m;
    }

    const double adv = r->r_frac + (double)m * ratio;
    const int64_t whole = (int64_t)adv;
    r->r_base += whole;
    r->r_frac = adv - (double)whole;

    ASTORE(&r->st_state, r->state);
    ASTORE(&r->st_locked, (uint32_t)r->rc.locked);
    ASTORE(&r->st_ratio, ratio);
    ASTORE(&r->st_latency, latency);
    ASTORE(&r->st_error, r->rc.last_error);
    ASTORE(&r->st_target, r->rc.target);
    return written_slots;
}

typedef struct { float *base; uint32_t stride; } chan_ptr;

static DAF_RT chan_ptr resolve_channel(AudioBufferList *out, uint32_t ch, uint32_t frames)
{
    uint32_t base = 0;
    for (uint32_t b = 0; b < out->mNumberBuffers; b++) {
        AudioBuffer *buf = &out->mBuffers[b];
        const uint32_t n = buf->mNumberChannels;
        if (ch < base + n) {
            return (buf->mData && (size_t)buf->mDataByteSize >= (size_t)frames * n * sizeof(float))
                       ? (chan_ptr){(float *)buf->mData + (ch - base), n}
                       : (chan_ptr){NULL, 0};
        }
        base += n;
    }
    return (chan_ptr){NULL, 0};
}

static DAF_RT void write_monitor(daf_renderer *r, AudioBufferList *out, uint32_t m, const daf_params *p)
{
    const chan_ptr ch_l = resolve_channel(out, r->cfg.monitor_channel, m);
    if (!ch_l.base) return;
    const chan_ptr ch_r = resolve_channel(out, r->cfg.monitor_channel + 1u, m);

    const float inv_m = 1.0f / (float)m;
    float g0[DAF_SLOTS], step[DAF_SLOTS];
    uint8_t mon_mask = 0;
    for (uint32_t s = 0; s < DAF_SLOTS; s++) {
        const float target = (p->monitor_mask & (1u << s)) && p->slot_active[s] ? p->monitor_gain : 0.0f;
        g0[s] = r->cur_monitor[s];
        step[s] = (target - g0[s]) * inv_m;
        r->cur_monitor[s] = target;
        if (g0[s] != 0.0f || target != 0.0f) mon_mask |= (uint8_t)(1u << s);
    }
    if (!mon_mask) return;
    for (uint32_t f = 0; f < m; f++) {
        const float *frame = r->mix + (size_t)f * DAF_OUT_CHANNELS;
        float l = 0.0f, rr = 0.0f;
        for (uint8_t sm = mon_mask; sm; sm &= (uint8_t)(sm - 1u)) {
            const uint32_t s = (uint32_t)__builtin_ctz(sm);
            const float g = g0[s] + step[s] * (float)(f + 1);
            l += g * frame[2u * s];
            rr += g * frame[2u * s + 1u];
        }
        l = clamp_unit(l);
        rr = clamp_unit(rr);
        if (ch_r.base) {
            ch_l.base[(size_t)f * ch_l.stride] = l;
            ch_r.base[(size_t)f * ch_r.stride] = rr;
        } else {
            ch_l.base[(size_t)f * ch_l.stride] = 0.5f * (l + rr);
        }
    }
}

DAF_RT void daf_renderer_render(daf_renderer *r, AudioBufferList *out, const AudioTimeStamp *out_time,
                                const AudioTimeStamp *now)
{
    if (!r) return;
    AADD(&r->render_cycles, 1);
    if (!out || out->mNumberBuffers == 0 || !out_time) return;
    for (uint32_t b = 0; b < out->mNumberBuffers; b++)
        if (out->mBuffers[b].mData) memset(out->mBuffers[b].mData, 0, out->mBuffers[b].mDataByteSize);

    const AudioBuffer *b0 = &out->mBuffers[0];
    if (!b0->mData || b0->mNumberChannels == 0) { AADD(&r->render_errors, 1); return; }
    const uint32_t m = b0->mDataByteSize / (b0->mNumberChannels * (uint32_t)sizeof(float));
    if (m == 0) return;
    ASTORE(&r->st_last_out_block, m);
    if (m > r->cfg.max_out_frames ||
        (r->cfg.kind == DAF_SINK_SLOTS && b0->mNumberChannels != DAF_OUT_CHANNELS)) {
        AADD(&r->render_errors, 1);
        return;
    }

    const daf_params *p = daf_triple_acquire(&r->params);
    const double rs_out = valid_rate_scalar(out_time);
    const uint64_t now_host =
        (now && (now->mFlags & kAudioTimeStampHostTimeValid)) ? now->mHostTime : out_time->mHostTime;

    if (r->cfg.kind == DAF_SINK_SLOTS) {
        render_mix(r, m, out_time->mHostTime, rs_out, now_host, (float *)b0->mData, p);
    } else {
        memset(r->mix, 0, (size_t)m * DAF_OUT_CHANNELS * sizeof(float));
        if (render_mix(r, m, out_time->mHostTime, rs_out, now_host, r->mix, p))
            write_monitor(r, out, m, p);
    }
}

DAF_RT void daf_core_render(daf_core *c, AudioBufferList *out, const AudioTimeStamp *out_time,
                            const AudioTimeStamp *now)
{
    if (c) daf_renderer_render(c->main, out, out_time, now);
}

DAF_RT void daf_core_push(daf_core *c, daf_vring *ring, uint64_t now_host, uint64_t anchor, double tpf)
{
    if (DAF_UNLIKELY(!c || !ring || !__builtin_isfinite(tpf) || tpf <= 0.0 || now_host < anchor)) return;
    daf_renderer *r = c->main;
    const int64_t now_st = (int64_t)((double)(now_host - anchor) / tpf);
    const uint32_t block = ALOAD(&c->snap.last_block);
    const int64_t lead = (int64_t)(block ? block : 512) + DAF_PUSH_CHUNK;
    const int64_t target = now_st + lead;

    if (!c->push_valid || c->push_w < now_st || c->push_w > target + 4 * lead) {
        if (c->push_valid && r->state == DAF_STATE_RUNNING) r->state = DAF_STATE_RESYNC;
        c->push_w = now_st + lead / 2;
        c->push_valid = 1;
    }

    const daf_params *p = daf_triple_acquire(&r->params);
    int64_t remaining = target - c->push_w;
    if (DAF_UNLIKELY(remaining > (int64_t)(DAF_VRING_FRAMES / 2))) {
        c->push_w = target - (int64_t)(DAF_VRING_FRAMES / 2);
        remaining = DAF_VRING_FRAMES / 2;
    }
    while (remaining > 0) {
        const uint32_t m = remaining > (int64_t)DAF_PUSH_CHUNK ? DAF_PUSH_CHUNK : (uint32_t)remaining;
        if (p->used_mask | r->cur_used_mask) memset(r->mix, 0, (size_t)m * DAF_OUT_CHANNELS * sizeof(float));
        const uint64_t out_host = anchor + (uint64_t)((double)c->push_w * tpf);
        AADD(&r->render_cycles, 1);
        ASTORE(&r->st_last_out_block, m);
        const uint8_t written = render_mix(r, m, out_host, 1.0, now_host, r->mix, p);
        daf_vring_write_masked(ring, c->push_w, r->mix, m, written);
        c->push_w += m;
        remaining -= m;
    }
}

// ---------------------------------------------------------------- control side

void daf_renderer_publish(daf_renderer *r, const daf_params *params) { if (r && params) daf_triple_publish(&r->params, params); }
void daf_core_publish(daf_core *c, const daf_params *params) { if (c) daf_renderer_publish(c->main, params); }

void daf_core_set_test_tone(daf_core *c, int32_t channel, double hz, float amplitude)
{
    if (!c) return;
    if (channel < 0 || !__builtin_isfinite(hz) || hz <= 0.0) {
        atomic_store_explicit(&c->tone_channel, -1, memory_order_release);
        return;
    }
    const double w = 2.0 * 3.14159265358979323846 * hz / c->cfg.in_rate;
    ASTORE(&c->tone_cos, __builtin_cos(w));
    ASTORE(&c->tone_sin, __builtin_sin(w));
    ASTORE(&c->tone_amp, amplitude);
    atomic_fetch_add_explicit(&c->tone_gen, 1, memory_order_release);
    atomic_store_explicit(&c->tone_channel, channel, memory_order_release);
}

void daf_core_read_meters(daf_core *c, float *in_peaks, uint32_t n, float *mic_peaks)
{
    if (!c) return;
    if (in_peaks) {
        for (uint32_t i = 0; i < n && i < DAF_MAX_INPUTS; i++)
            in_peaks[i] = bits_float(atomic_exchange_explicit(&c->in_peak[i], 0, memory_order_relaxed));
    }
    if (mic_peaks) {
        for (uint32_t k = 0; k < DAF_OUT_CHANNELS; k++)
            mic_peaks[k] = bits_float(atomic_exchange_explicit(&c->main->peak[k], 0, memory_order_relaxed));
    }
}

void daf_renderer_get_stats(daf_renderer *r, daf_engine_stats *st)
{
    if (!st) return;
    memset(st, 0, sizeof(*st));
    if (!r) return;
    daf_core *c = r->core;
    st->capture_cycles = ALOAD(&c->capture_cycles);
    st->capture_discontinuities = ALOAD(&c->capture_discontinuities);
    st->zero_input_blocks = ALOAD(&c->zero_blocks);
    st->last_in_block = ALOAD(&c->snap.last_block);
    st->in_channels = c->cfg.in_channels;
    st->in_rate = c->cfg.in_rate;
    st->rate_scalar_in = ALOAD(&c->snap.rs_in);
    st->render_cycles = ALOAD(&r->render_cycles);
    st->resyncs = ALOAD(&r->resyncs);
    st->underruns = ALOAD(&r->underruns);
    st->overruns = ALOAD(&r->overruns);
    st->stalls = ALOAD(&r->stalls);
    st->epoch_changes = ALOAD(&r->epoch_changes);
    st->render_errors = ALOAD(&r->render_errors);
    st->state = ALOAD(&r->st_state);
    st->locked = ALOAD(&r->st_locked);
    st->last_out_block = ALOAD(&r->st_last_out_block);
    st->ratio = ALOAD(&r->st_ratio);
    st->ratio_ppm = (st->ratio / r->nominal_ratio - 1.0) * 1e6;
    st->latency_frames = ALOAD(&r->st_latency);
    st->latency_error = ALOAD(&r->st_error);
    st->target_latency = ALOAD(&r->st_target);
    st->rate_scalar_out = ALOAD(&r->st_rs_out);
}

void daf_core_get_stats(daf_core *c, daf_engine_stats *st)
{
    if (c) daf_renderer_get_stats(c->main, st); else if (st) memset(st, 0, sizeof(*st));
}
