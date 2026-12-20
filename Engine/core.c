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

typedef struct {
    _Atomic uint32_t seq, last_block, epoch;
    _Atomic int64_t written;
    _Atomic uint64_t host_end;
    _Atomic double tpf_in, rs_in;
} prod_snapshot;
typedef struct { int64_t written; uint64_t host_end; double tpf_in, rs_in; uint32_t last_block, epoch; } snapshot;

struct daf_renderer {
    daf_core *core;
    daf_renderer_config cfg;
    double nominal_ratio, nominal_tpf_out, r_frac;
    daf_triple params;
    daf_resampler rs;
    daf_rate_ctrl rc;
    float *scratch, *mix;
    float kernel[DAF_RESAMPLER_MAX_TAPS], cur_gain[DAF_SLOTS][2][DAF_MAX_INPUTS], cur_monitor[DAF_SLOTS];
    uint32_t cur_used_mask, state, seen_epoch, fade_pos;
    uint8_t cur_slot_mask;
    int64_t r_base, resync_after;
    _Atomic uint32_t peak[DAF_OUT_CHANNELS], st_state, st_locked, st_last_out_block;
    _Atomic uint64_t render_cycles, resyncs, underruns, overruns, stalls, epoch_changes, render_errors;
    _Atomic double st_ratio, st_latency, st_error, st_target, st_rs_out;
};

struct daf_core {
    daf_core_config cfg;
    double nominal_tpf_in, cap_expected_st, tone_re, tone_im;
    float *ring;
    prod_snapshot snap;
    _Atomic uint32_t in_peak[DAF_MAX_INPUTS], tone_gen;
    _Atomic uint64_t capture_cycles, capture_discontinuities, zero_blocks;
    int64_t cap_written, push_w;
    int cap_have_expected, push_valid;
    uint32_t cap_epoch, tone_seen_gen;
    _Atomic int32_t tone_channel;
    _Atomic double tone_cos, tone_sin;
    _Atomic float tone_amp;
    daf_renderer *main;
};

static inline uint32_t float_bits(float f) { uint32_t u; memcpy(&u, &f, 4); return u; }
static inline float bits_float(uint32_t u) { float f; memcpy(&f, &u, 4); return f; }
static inline float fabs_f(float x) { return x < 0.0f ? -x : x; }
static inline float clamp_unit(float v) { return !(v == v) ? 0.0f : (v > 1.0f ? 1.0f : (v < -1.0f ? -1.0f : v)); }
static inline DAF_RT void ring_put(float *ring, int64_t pos, float v) { ring[pos] = v; if (pos < RING_GUARD) ring[DAF_INPUT_RING_FRAMES + pos] = v; }
static inline DAF_RT double valid_rs(const AudioTimeStamp *t) {
    return (t->mFlags & kAudioTimeStampRateScalarValid) && __builtin_isfinite(t->mRateScalar) && t->mRateScalar > 0.1 && t->mRateScalar < 10.0 ? t->mRateScalar : 1.0;
}
static DAF_RT void peak_store(_Atomic uint32_t *cell, float value) {
    uint32_t cur = DAF_ALOAD(cell), v = float_bits(value);
    while (value > bits_float(cur) && !atomic_compare_exchange_weak_explicit(cell, &cur, v, memory_order_relaxed, memory_order_relaxed)) {}
}
static DAF_RT int read_snapshot(daf_core *c, snapshot *s) {
    for (int i = 0; i < 4; i++) {
        const uint32_t s1 = atomic_load_explicit(&c->snap.seq, memory_order_acquire);
        if (s1 & 1u) continue;
        *s = (snapshot){DAF_ALOAD(&c->snap.written), DAF_ALOAD(&c->snap.host_end), DAF_ALOAD(&c->snap.tpf_in),
                        DAF_ALOAD(&c->snap.rs_in), DAF_ALOAD(&c->snap.last_block), DAF_ALOAD(&c->snap.epoch)};
        atomic_thread_fence(memory_order_acquire);
        if (DAF_ALOAD(&c->snap.seq) == s1) return 1;
    }
    return 0;
}

daf_renderer *daf_renderer_create(daf_core *core, const daf_renderer_config *cfg) {
    if (!core || !cfg || !__builtin_isfinite(cfg->out_rate) || cfg->out_rate <= 0.0 || !cfg->max_out_frames) return NULL;
    daf_renderer *r = calloc(1, sizeof(daf_renderer));
    if (!r) return NULL;
    r->core = core; r->cfg = *cfg;
    r->nominal_ratio = core->cfg.in_rate / cfg->out_rate;
    r->nominal_tpf_out = core->cfg.host_ticks_per_second / cfg->out_rate;
    const uint32_t mf = cfg->kind == DAF_SINK_MONITOR ? cfg->max_out_frames : DAF_PUSH_CHUNK;
    r->scratch = calloc((size_t)core->cfg.in_channels * cfg->max_out_frames, sizeof(float));
    r->mix = calloc((size_t)DAF_OUT_CHANNELS * mf, sizeof(float));
    if (!r->scratch || !r->mix || daf_resampler_init(&r->rs, r->nominal_ratio) != 0) { daf_renderer_destroy(r); return NULL; }
    daf_params empty; daf_params_clear(&empty, core->cfg.in_channels);
    daf_triple_init(&r->params, &empty); daf_rate_ctrl_defaults(&r->rc);
    r->state = DAF_STATE_WAITING; r->resync_after = -1;
    atomic_init(&r->st_ratio, r->nominal_ratio); atomic_init(&r->st_rs_out, 1.0);
    return r;
}

void daf_renderer_destroy(daf_renderer *r) { if (!r) return; daf_resampler_free(&r->rs); free(r->scratch); free(r->mix); free(r); }

daf_core *daf_core_create(const daf_core_config *cfg) {
    if (!cfg || !cfg->in_channels || cfg->in_channels > DAF_MAX_INPUTS || !__builtin_isfinite(cfg->in_rate) || cfg->in_rate <= 0.0 ||
        !__builtin_isfinite(cfg->out_rate) || cfg->out_rate <= 0.0 || !cfg->max_out_frames ||
        !__builtin_isfinite(cfg->host_ticks_per_second) || cfg->host_ticks_per_second <= 0.0) return NULL;
    daf_core *c = calloc(1, sizeof(daf_core));
    if (!c) return NULL;
    c->cfg = *cfg; c->nominal_tpf_in = cfg->host_ticks_per_second / cfg->in_rate;
    c->ring = calloc((size_t)cfg->in_channels * RING_STRIDE, sizeof(float));
    const daf_renderer_config mc = {DAF_SINK_SLOTS, cfg->out_rate, cfg->max_out_frames > DAF_PUSH_CHUNK ? cfg->max_out_frames : DAF_PUSH_CHUNK, 0};
    if (!c->ring || !(c->main = daf_renderer_create(c, &mc))) { daf_core_destroy(c); return NULL; }
    atomic_init(&c->tone_channel, -1); c->tone_re = 1.0;
    atomic_init(&c->snap.tpf_in, c->nominal_tpf_in); atomic_init(&c->snap.rs_in, 1.0);
    return c;
}

void daf_core_destroy(daf_core *c) { if (!c) return; daf_renderer_destroy(c->main); free(c->ring); free(c); }

DAF_RT void daf_core_capture(daf_core *c, const AudioBufferList *in, const AudioTimeStamp *t) {
    if (!c || !in || !in->mNumberBuffers || !t || !in->mBuffers[0].mNumberChannels) return;
    const uint32_t n = in->mBuffers[0].mDataByteSize / (in->mBuffers[0].mNumberChannels * (uint32_t)sizeof(float)), nch = c->cfg.in_channels;
    if (!n) return;

    const int st_ok = (t->mFlags & kAudioTimeStampSampleTimeValid) != 0 && __builtin_isfinite(t->mSampleTime);
    if (st_ok && c->cap_have_expected) {
        const double d = t->mSampleTime - c->cap_expected_st;
        if (d > 0.5 || d < -0.5) { c->cap_epoch++; DAF_AADD(&c->capture_discontinuities, 1); }
    }
    c->cap_expected_st = st_ok ? t->mSampleTime + (double)n : 0.0; c->cap_have_expected = st_ok;

    int all_zero = 1;
    for (uint32_t b = 0, ch_base = 0; b < in->mNumberBuffers && ch_base < nch; b++) {
        const AudioBuffer *buf = &in->mBuffers[b];
        const float *src = buf->mData;
        const uint32_t bch = buf->mNumberChannels;
        if (!src || !bch || (size_t)buf->mDataByteSize < (size_t)n * bch * sizeof(float)) { ch_base += bch; continue; }
        for (uint32_t k = 0; k < bch && ch_base + k < nch; k++) {
            float *ring = c->ring + (size_t)(ch_base + k) * RING_STRIDE, peak = 0.0f;
            for (uint32_t f = 0; f < n; f++) {
                const float v = src[(size_t)f * bch + k], a = fabs_f(v);
                ring_put(ring, (c->cap_written + f) & RING_MASK, v);
                if (a > peak) peak = a;
            }
            if (peak > 0.0f) { all_zero = 0; peak_store(&c->in_peak[ch_base + k], peak); }
        }
        ch_base += bch;
    }

    const int32_t tch = atomic_load_explicit(&c->tone_channel, memory_order_acquire);
    if (DAF_UNLIKELY(tch >= 0 && (uint32_t)tch < nch)) {
        const uint32_t gen = atomic_load_explicit(&c->tone_gen, memory_order_acquire);
        if (gen != c->tone_seen_gen) { c->tone_seen_gen = gen; c->tone_re = 1.0; c->tone_im = 0.0; }
        const double cr = DAF_ALOAD(&c->tone_cos), ci = DAF_ALOAD(&c->tone_sin);
        const float amp = DAF_ALOAD(&c->tone_amp);
        float *ring = c->ring + (size_t)tch * RING_STRIDE;
        double re = c->tone_re, im = c->tone_im;
        for (uint32_t f = 0; f < n; f++) ring_put(ring, (c->cap_written + f) & RING_MASK, amp * daf_osc_step(&re, &im, cr, ci));
        daf_osc_norm(&re, &im); c->tone_re = re; c->tone_im = im; all_zero = 0;
    }

    if (all_zero) DAF_AADD(&c->zero_blocks, 1); else DAF_ASTORE(&c->zero_blocks, 0);
    c->cap_written += n;
    const double rs = valid_rs(t), tpf = c->nominal_tpf_in * rs;
    const uint32_t seq = DAF_ALOAD(&c->snap.seq);
    DAF_ASTORE(&c->snap.seq, seq + 1); atomic_thread_fence(memory_order_release);
    DAF_ASTORE(&c->snap.written, c->cap_written);
    DAF_ASTORE(&c->snap.host_end, t->mHostTime + (uint64_t)((double)n * tpf));
    DAF_ASTORE(&c->snap.tpf_in, tpf); DAF_ASTORE(&c->snap.rs_in, rs);
    DAF_ASTORE(&c->snap.last_block, n); DAF_ASTORE(&c->snap.epoch, c->cap_epoch);
    atomic_store_explicit(&c->snap.seq, seq + 2, memory_order_release);
    DAF_AADD(&c->capture_cycles, 1);
}

static DAF_RT double measure_latency(const daf_renderer *r, const snapshot *s, uint64_t out_host, double tpf_out) {
    return ((double)(int64_t)(out_host - s->host_end) + ((double)(s->written - r->r_base) - r->r_frac) * s->tpf_in) / tpf_out;
}

static DAF_RT uint8_t render_mix(daf_renderer *r, uint32_t m, uint64_t out_host, double rs_out, uint64_t now_host, float *dst, const daf_params *p) {
    daf_core *c = r->core; snapshot s;
    if (!read_snapshot(c, &s)) return 0;
    const double tpf_out = r->nominal_tpf_out * rs_out;
    DAF_ASTORE(&r->st_rs_out, rs_out);

    const double stall_ticks = 4.0 * (double)(s.last_block ? s.last_block : 512) * s.tpf_in + 0.05 * c->cfg.host_ticks_per_second;
    if (!(s.written > 0 && (double)(int64_t)(now_host - s.host_end) < stall_ticks)) {
        if (r->state != DAF_STATE_WAITING) DAF_AADD(&r->stalls, 1);
        DAF_ASTORE(&r->st_state, r->state = DAF_STATE_WAITING); return 0;
    }
    if (r->state == DAF_STATE_WAITING) r->state = DAF_STATE_RESYNC;
    if (s.epoch != r->seen_epoch) {
        r->seen_epoch = s.epoch;
        if (r->state == DAF_STATE_RUNNING) DAF_AADD(&r->epoch_changes, 1);
        r->state = DAF_STATE_RESYNC;
    }

    const uint32_t half = r->rs.taps / 2;
    if (r->state == DAF_STATE_RESYNC) {
        if (s.written <= r->resync_after) { DAF_ASTORE(&r->st_state, r->state); return 0; }
        r->resync_after = -1;
        const double rs_in = s.rs_in > 0.0 ? s.rs_in : 1.0;
        const int64_t need = (int64_t)s.last_block + (int64_t)((double)m * (r->nominal_ratio * rs_out / rs_in)) + 1 + half + RESYNC_MARGIN;
        if (s.written < need + (int64_t)r->rs.taps) { DAF_ASTORE(&r->st_state, r->state); return 0; }
        r->r_base = s.written - need; r->r_frac = 0.0; r->fade_pos = 0; r->state = DAF_STATE_RUNNING;
        daf_rate_ctrl_reset(&r->rc, measure_latency(r, &s, out_host, tpf_out), rs_in, rs_out);
        DAF_AADD(&r->resyncs, 1);
    }

    const double latency = measure_latency(r, &s, out_host, tpf_out);
    double ratio = daf_rate_ctrl_update(&r->rc, latency, s.rs_in, rs_out, r->nominal_ratio, (double)m / r->cfg.out_rate);
    if (DAF_UNLIKELY(!__builtin_isfinite(ratio) || ratio <= 0.0 || ratio > 16.0)) ratio = r->nominal_ratio;

    if (r->r_base + (int64_t)(r->r_frac + (double)(m - 1) * ratio) + (int64_t)half + 1 > s.written) {
        DAF_AADD(&r->underruns, 1); r->resync_after = s.written; DAF_ASTORE(&r->st_state, r->state = DAF_STATE_RESYNC); return 0;
    }
    if (s.written - (r->r_base - (int64_t)half) > (int64_t)DAF_INPUT_RING_FRAMES - (int64_t)s.last_block) {
        DAF_AADD(&r->overruns, 1); DAF_ASTORE(&r->st_state, r->state = DAF_STATE_RESYNC); return 0;
    }

    const uint32_t nch = c->cfg.in_channels, stride = r->cfg.max_out_frames;
    uint32_t active_ch[DAF_MAX_INPUTS], n_active = 0;
    for (uint32_t mask = (p->used_mask | r->cur_used_mask) & (nch < 32 ? ((1u << nch) - 1u) : ~0u); mask; mask &= mask - 1u)
        active_ch[n_active++] = (uint32_t)__builtin_ctz(mask);

    if (n_active == 1) {
        const uint32_t ch = active_ch[0];
        const float *rc = c->ring + (size_t)ch * RING_STRIDE; float *sc = r->scratch + (size_t)ch * stride;
        for (uint32_t f = 0; f < m; f++) {
            const double pos = r->r_frac + (double)f * ratio; const int64_t ip = (int64_t)pos;
            sc[f] = daf_resampler_eval(&r->rs, pos - (double)ip, rc + ((r->r_base + ip - (int64_t)half + 1) & RING_MASK));
        }
    } else if (n_active > 1) {
        const uint32_t taps = r->rs.taps;
        for (uint32_t f = 0; f < m; f++) {
            const double pos = r->r_frac + (double)f * ratio;
            const int64_t ip = (int64_t)pos, start = (r->r_base + ip - (int64_t)half + 1) & RING_MASK;
            daf_resampler_kernel(&r->rs, pos - (double)ip, r->kernel);
            for (uint32_t i = 0; i < n_active; i++) {
                const uint32_t ch = active_ch[i];
                r->scratch[(size_t)ch * stride + f] = daf_dot(r->kernel, c->ring + (size_t)ch * RING_STRIDE + start, taps);
            }
        }
    }

    uint8_t work = r->cur_slot_mask, next_cur = 0, written = 0;
    for (uint32_t i = 0; i < DAF_SLOTS; i++) if (p->slot_active[i]) work |= (uint8_t)(1u << i);
    const float inv_m = 1.0f / (float)m;
    for (uint8_t sm = work; sm; sm &= (uint8_t)(sm - 1u)) {
        const uint32_t slot = (uint32_t)__builtin_ctz(sm);
        const int active = p->slot_active[slot] != 0;
        for (uint32_t side = 0; side < 2; side++) {
            float *o = dst + 2u * slot + side;
            for (uint32_t i = 0; i < n_active; i++) {
                const uint32_t ch = active_ch[i];
                const float g1 = active ? p->gain[slot][side][ch] : 0.0f, g0 = r->cur_gain[slot][side][ch];
                if (g0 == 0.0f && g1 == 0.0f) continue;
                r->cur_gain[slot][side][ch] = g1;
                if (g1 != 0.0f) next_cur |= (uint8_t)(1u << slot);
                written |= (uint8_t)(1u << slot);
                const float *x = r->scratch + (size_t)ch * stride;
                if (g0 == g1) for (uint32_t f = 0; f < m; f++) o[(size_t)f * DAF_OUT_CHANNELS] += g1 * x[f];
                else { const float st = (g1 - g0) * inv_m; for (uint32_t f = 0; f < m; f++) o[(size_t)f * DAF_OUT_CHANNELS] += (g0 + st * (float)(f + 1)) * x[f]; }
            }
        }
    }
    r->cur_used_mask = p->used_mask; r->cur_slot_mask = next_cur;

    const uint32_t f0 = r->fade_pos; const int fading = f0 < FADE_FRAMES;
    for (uint8_t sm = written; sm; sm &= (uint8_t)(sm - 1u)) {
        const uint32_t k0 = 2u * (uint32_t)__builtin_ctz(sm);
        float pk0 = 0.0f, pk1 = 0.0f;
        for (uint32_t f = 0; f < m; f++) {
            const float g = DAF_UNLIKELY(fading && f0 + f < FADE_FRAMES) ? (float)(f0 + f) / (float)FADE_FRAMES : 1.0f;
            float *fr = dst + (size_t)f * DAF_OUT_CHANNELS + k0;
            const float v0 = clamp_unit(fr[0] * g), v1 = clamp_unit(fr[1] * g);
            fr[0] = v0; fr[1] = v1;
            if (fabs_f(v0) > pk0) pk0 = fabs_f(v0);
            if (fabs_f(v1) > pk1) pk1 = fabs_f(v1);
        }
        if (pk0 > 0.0f) peak_store(&r->peak[k0], pk0);
        if (pk1 > 0.0f) peak_store(&r->peak[k0 + 1u], pk1);
    }
    if (fading) r->fade_pos = f0 + m > FADE_FRAMES ? FADE_FRAMES : f0 + m;

    const double adv = r->r_frac + (double)m * ratio; const int64_t whole = (int64_t)adv;
    r->r_base += whole; r->r_frac = adv - (double)whole;
    DAF_ASTORE(&r->st_state, r->state); DAF_ASTORE(&r->st_locked, (uint32_t)r->rc.locked);
    DAF_ASTORE(&r->st_ratio, ratio); DAF_ASTORE(&r->st_latency, latency);
    DAF_ASTORE(&r->st_error, r->rc.last_error); DAF_ASTORE(&r->st_target, r->rc.target);
    return written;
}

typedef struct { float *base; uint32_t stride; } chan_ptr;
static DAF_RT chan_ptr resolve_channel(AudioBufferList *out, uint32_t ch, uint32_t frames) {
    for (uint32_t b = 0, base = 0; b < out->mNumberBuffers; b++) {
        AudioBuffer *buf = &out->mBuffers[b]; const uint32_t n = buf->mNumberChannels;
        if (ch < base + n) return (buf->mData && (size_t)buf->mDataByteSize >= (size_t)frames * n * sizeof(float))
            ? (chan_ptr){(float *)buf->mData + (ch - base), n} : (chan_ptr){NULL, 0};
        base += n;
    }
    return (chan_ptr){NULL, 0};
}

static DAF_RT void write_monitor(daf_renderer *r, AudioBufferList *out, uint32_t m, const daf_params *p) {
    const chan_ptr cl = resolve_channel(out, r->cfg.monitor_channel, m), cr = resolve_channel(out, r->cfg.monitor_channel + 1u, m);
    if (!cl.base) return;
    const float inv_m = 1.0f / (float)m; float g0[DAF_SLOTS], step[DAF_SLOTS]; uint8_t mon = 0;
    for (uint32_t s = 0; s < DAF_SLOTS; s++) {
        const float tgt = (p->monitor_mask & (1u << s)) && p->slot_active[s] ? p->monitor_gain : 0.0f;
        g0[s] = r->cur_monitor[s]; step[s] = (tgt - g0[s]) * inv_m; r->cur_monitor[s] = tgt;
        if (g0[s] != 0.0f || tgt != 0.0f) mon |= (uint8_t)(1u << s);
    }
    if (!mon) return;
    for (uint32_t f = 0; f < m; f++) {
        const float *fr = r->mix + (size_t)f * DAF_OUT_CHANNELS; float l = 0.0f, rr = 0.0f;
        for (uint8_t sm = mon; sm; sm &= (uint8_t)(sm - 1u)) {
            const uint32_t s = (uint32_t)__builtin_ctz(sm); const float g = g0[s] + step[s] * (float)(f + 1);
            l += g * fr[2u * s]; rr += g * fr[2u * s + 1u];
        }
        l = clamp_unit(l); rr = clamp_unit(rr);
        if (cr.base) { cl.base[(size_t)f * cl.stride] = l; cr.base[(size_t)f * cr.stride] = rr; }
        else cl.base[(size_t)f * cl.stride] = 0.5f * (l + rr);
    }
}

DAF_RT void daf_renderer_render(daf_renderer *r, AudioBufferList *out, const AudioTimeStamp *ot, const AudioTimeStamp *now) {
    if (!r) return;
    DAF_AADD(&r->render_cycles, 1);
    if (!out || !out->mNumberBuffers || !ot) return;
    for (uint32_t b = 0; b < out->mNumberBuffers; b++) if (out->mBuffers[b].mData) memset(out->mBuffers[b].mData, 0, out->mBuffers[b].mDataByteSize);
    const AudioBuffer *b0 = &out->mBuffers[0];
    if (!b0->mData || !b0->mNumberChannels) { DAF_AADD(&r->render_errors, 1); return; }
    const uint32_t m = b0->mDataByteSize / (b0->mNumberChannels * (uint32_t)sizeof(float));
    if (!m) return;
    DAF_ASTORE(&r->st_last_out_block, m);
    if (m > r->cfg.max_out_frames || (r->cfg.kind == DAF_SINK_SLOTS && b0->mNumberChannels != DAF_OUT_CHANNELS)) { DAF_AADD(&r->render_errors, 1); return; }
    const daf_params *p = daf_triple_acquire(&r->params);
    const uint64_t nh = (now && (now->mFlags & kAudioTimeStampHostTimeValid)) ? now->mHostTime : ot->mHostTime;
    if (r->cfg.kind == DAF_SINK_SLOTS) render_mix(r, m, ot->mHostTime, valid_rs(ot), nh, (float *)b0->mData, p);
    else { memset(r->mix, 0, (size_t)m * DAF_OUT_CHANNELS * sizeof(float)); if (render_mix(r, m, ot->mHostTime, valid_rs(ot), nh, r->mix, p)) write_monitor(r, out, m, p); }
}

DAF_RT void daf_core_render(daf_core *c, AudioBufferList *out, const AudioTimeStamp *ot, const AudioTimeStamp *now) { if (c) daf_renderer_render(c->main, out, ot, now); }

DAF_RT void daf_core_push(daf_core *c, daf_vring *ring, uint64_t now_host, uint64_t anchor, double tpf) {
    if (DAF_UNLIKELY(!c || !ring || !__builtin_isfinite(tpf) || tpf <= 0.0 || now_host < anchor)) return;
    daf_renderer *r = c->main;
    const int64_t now_st = (int64_t)((double)(now_host - anchor) / tpf);
    const uint32_t blk = DAF_ALOAD(&c->snap.last_block);
    const int64_t lead = (int64_t)(blk ? blk : 512) + DAF_PUSH_CHUNK, target = now_st + lead;
    if (!c->push_valid || c->push_w < now_st || c->push_w > target + 4 * lead) {
        if (c->push_valid && r->state == DAF_STATE_RUNNING) r->state = DAF_STATE_RESYNC;
        c->push_w = now_st + lead / 2; c->push_valid = 1;
    }
    const daf_params *p = daf_triple_acquire(&r->params);
    int64_t rem = target - c->push_w;
    if (DAF_UNLIKELY(rem > (int64_t)(DAF_VRING_FRAMES / 2))) { c->push_w = target - (int64_t)(DAF_VRING_FRAMES / 2); rem = DAF_VRING_FRAMES / 2; }
    while (rem > 0) {
        const uint32_t m = rem > (int64_t)DAF_PUSH_CHUNK ? DAF_PUSH_CHUNK : (uint32_t)rem;
        if (p->used_mask | r->cur_used_mask) memset(r->mix, 0, (size_t)m * DAF_OUT_CHANNELS * sizeof(float));
        DAF_AADD(&r->render_cycles, 1); DAF_ASTORE(&r->st_last_out_block, m);
        daf_vring_write_masked(ring, c->push_w, r->mix, m, render_mix(r, m, anchor + (uint64_t)((double)c->push_w * tpf), 1.0, now_host, r->mix, p));
        c->push_w += m; rem -= m;
    }
}

void daf_renderer_publish(daf_renderer *r, const daf_params *p) { if (r && p) daf_triple_publish(&r->params, p); }
void daf_core_publish(daf_core *c, const daf_params *p) { if (c) daf_renderer_publish(c->main, p); }
void daf_core_set_test_tone(daf_core *c, int32_t ch, double hz, float amp) {
    if (!c) return;
    if (ch < 0 || !__builtin_isfinite(hz) || hz <= 0.0) { atomic_store_explicit(&c->tone_channel, -1, memory_order_release); return; }
    const double w = 2.0 * 3.14159265358979323846 * hz / c->cfg.in_rate;
    DAF_ASTORE(&c->tone_cos, __builtin_cos(w)); DAF_ASTORE(&c->tone_sin, __builtin_sin(w)); DAF_ASTORE(&c->tone_amp, amp);
    atomic_fetch_add_explicit(&c->tone_gen, 1, memory_order_release);
    atomic_store_explicit(&c->tone_channel, ch, memory_order_release);
}
void daf_core_read_meters(daf_core *c, float *in_peaks, uint32_t n, float *mic_peaks) {
    if (!c) return;
    if (in_peaks) for (uint32_t i = 0; i < n && i < DAF_MAX_INPUTS; i++) in_peaks[i] = bits_float(atomic_exchange_explicit(&c->in_peak[i], 0, memory_order_relaxed));
    if (mic_peaks) for (uint32_t k = 0; k < DAF_OUT_CHANNELS; k++) mic_peaks[k] = bits_float(atomic_exchange_explicit(&c->main->peak[k], 0, memory_order_relaxed));
}
void daf_renderer_get_stats(daf_renderer *r, daf_engine_stats *st) {
    if (!st) return;
    memset(st, 0, sizeof(*st));
    if (!r) return;
    daf_core *c = r->core; const double ratio = DAF_ALOAD(&r->st_ratio);
    *st = (daf_engine_stats){
        DAF_ALOAD(&c->capture_cycles), DAF_ALOAD(&r->render_cycles), DAF_ALOAD(&r->resyncs), DAF_ALOAD(&r->underruns),
        DAF_ALOAD(&r->overruns), DAF_ALOAD(&r->stalls), DAF_ALOAD(&r->epoch_changes), DAF_ALOAD(&c->capture_discontinuities),
        DAF_ALOAD(&r->render_errors), DAF_ALOAD(&c->zero_blocks), DAF_ALOAD(&r->st_state), DAF_ALOAD(&r->st_locked),
        DAF_ALOAD(&c->snap.last_block), DAF_ALOAD(&r->st_last_out_block), c->cfg.in_channels, c->cfg.in_rate,
        ratio, (ratio / r->nominal_ratio - 1.0) * 1e6, DAF_ALOAD(&r->st_latency), DAF_ALOAD(&r->st_error),
        DAF_ALOAD(&r->st_target), DAF_ALOAD(&c->snap.rs_in), DAF_ALOAD(&r->st_rs_out),
    };
}
void daf_core_get_stats(daf_core *c, daf_engine_stats *st) { if (c) daf_renderer_get_stats(c->main, st); else if (st) memset(st, 0, sizeof(*st)); }
