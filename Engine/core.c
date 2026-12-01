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
    _Atomic uint32_t seq;
    _Atomic int64_t written;   // input frames written so far
    _Atomic uint64_t host_end; // capture host time of frame `written`
    _Atomic double tpf_in;     // host ticks per input frame (actual)
    _Atomic double rs_in;
    _Atomic uint32_t last_block;
    _Atomic uint32_t epoch;
} prod_snapshot;

typedef struct {
    int64_t written;
    uint64_t host_end;
    double tpf_in;
    double rs_in;
    uint32_t last_block;
    uint32_t epoch;
} snapshot;

struct daf_renderer {
    daf_core *core;
    daf_renderer_config cfg;
    double nominal_ratio;  // in_rate / out_rate
    double nominal_tpf_out;

    // ---- render-thread private
    daf_triple params;
    daf_resampler rs;
    daf_rate_ctrl rc;
    float *scratch; // in_channels * max_out_frames, resampled inputs
    float *mix;     // 16 * max_out_frames, slot mix (push and monitor sinks)
    float kernel[DAF_RESAMPLER_MAX_TAPS];
    float cur_gain[DAF_SLOTS][2][DAF_MAX_INPUTS];
    float cur_monitor[DAF_SLOTS];
    uint32_t cur_used_mask;
    uint32_t state;
    uint32_t seen_epoch;
    int64_t r_base;
    double r_frac;
    uint32_t fade_pos;
    int64_t resync_after; // after an underrun, wait until the source delivers past this

    // ---- shared, written by render
    _Atomic uint32_t peak[DAF_OUT_CHANNELS];
    _Atomic uint64_t render_cycles, resyncs, underruns, overruns, stalls, epoch_changes, render_errors;
    _Atomic uint32_t st_state, st_locked, st_last_out_block;
    _Atomic double st_ratio, st_latency, st_error, st_target, st_rs_out;
};

struct daf_core {
    daf_core_config cfg;
    double nominal_tpf_in; // host ticks per input frame at the nominal rate

    // ---- shared, written by capture
    float *ring; // in_channels * RING_STRIDE
    prod_snapshot snap;
    _Atomic uint32_t in_peak[DAF_MAX_INPUTS];
    _Atomic uint64_t capture_cycles;
    _Atomic uint64_t capture_discontinuities;
    _Atomic uint64_t zero_blocks;

    // ---- capture-thread private
    int64_t cap_written;
    double cap_expected_sample_time;
    int cap_have_expected;
    uint32_t cap_epoch;
    double tone_re, tone_im;
    uint32_t tone_seen_gen;

    // ---- test tone control (written by control thread)
    _Atomic int32_t tone_channel;
    _Atomic double tone_cos, tone_sin;
    _Atomic float tone_amp;
    _Atomic uint32_t tone_gen;

    // ---- main renderer and push state (push runs on the capture thread)
    daf_renderer *main;
    int64_t push_w; // next driver sample time to write
    int push_valid;
};

// ---------------------------------------------------------------- helpers

static inline uint32_t float_bits(float f)
{
    uint32_t u;
    memcpy(&u, &f, sizeof(u));
    return u;
}

static inline float bits_float(uint32_t u)
{
    float f;
    memcpy(&f, &u, sizeof(f));
    return f;
}

// Lock-free "max into cell"; the reader resets cells by exchanging in 0.
static DAF_RT void peak_store(_Atomic uint32_t *cell, float value)
{
    uint32_t cur = atomic_load_explicit(cell, memory_order_relaxed);
    const uint32_t v = float_bits(value);
    while (value > bits_float(cur) &&
           !atomic_compare_exchange_weak_explicit(cell, &cur, v, memory_order_relaxed,
                                                  memory_order_relaxed)) {
    }
}

static inline float fabs_f(float x)
{
    return x < 0.0f ? -x : x;
}

static DAF_RT int read_snapshot(daf_core *c, snapshot *s)
{
    for (int attempt = 0; attempt < 4; attempt++) {
        const uint32_t s1 = atomic_load_explicit(&c->snap.seq, memory_order_acquire);
        if (s1 & 1u) {
            continue;
        }
        s->written = atomic_load_explicit(&c->snap.written, memory_order_relaxed);
        s->host_end = atomic_load_explicit(&c->snap.host_end, memory_order_relaxed);
        s->tpf_in = atomic_load_explicit(&c->snap.tpf_in, memory_order_relaxed);
        s->rs_in = atomic_load_explicit(&c->snap.rs_in, memory_order_relaxed);
        s->last_block = atomic_load_explicit(&c->snap.last_block, memory_order_relaxed);
        s->epoch = atomic_load_explicit(&c->snap.epoch, memory_order_relaxed);
        atomic_thread_fence(memory_order_acquire);
        if (atomic_load_explicit(&c->snap.seq, memory_order_relaxed) == s1) {
            return 1;
        }
    }
    return 0;
}

// ---------------------------------------------------------------- lifecycle

daf_renderer *daf_renderer_create(daf_core *core, const daf_renderer_config *cfg)
{
    if (!core || cfg->out_rate <= 0 || cfg->max_out_frames == 0) {
        return NULL;
    }
    daf_renderer *r = calloc(1, sizeof(daf_renderer));
    if (!r) {
        return NULL;
    }
    r->core = core;
    r->cfg = *cfg;
    r->nominal_ratio = core->cfg.in_rate / cfg->out_rate;
    r->nominal_tpf_out = core->cfg.host_ticks_per_second / cfg->out_rate;
    r->scratch = calloc((size_t)core->cfg.in_channels * cfg->max_out_frames, sizeof(float));
    r->mix = calloc((size_t)DAF_OUT_CHANNELS * cfg->max_out_frames, sizeof(float));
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
    if (!r) {
        return;
    }
    daf_resampler_free(&r->rs);
    free(r->scratch);
    free(r->mix);
    free(r);
}

daf_core *daf_core_create(const daf_core_config *cfg)
{
    if (cfg->in_channels == 0 || cfg->in_channels > DAF_MAX_INPUTS || cfg->in_rate <= 0 ||
        cfg->out_rate <= 0 || cfg->max_out_frames == 0 || cfg->host_ticks_per_second <= 0) {
        return NULL;
    }
    daf_core *c = calloc(1, sizeof(daf_core));
    if (!c) {
        return NULL;
    }
    c->cfg = *cfg;
    c->nominal_tpf_in = cfg->host_ticks_per_second / cfg->in_rate;
    c->ring = calloc((size_t)cfg->in_channels * RING_STRIDE, sizeof(float));
    const daf_renderer_config main_cfg = {
        .kind = DAF_SINK_SLOTS,
        .out_rate = cfg->out_rate,
        // push renders in chunks of DAF_PUSH_CHUNK; the feeder in its buffer size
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
    if (!c) {
        return;
    }
    daf_renderer_destroy(c->main);
    free(c->ring);
    free(c);
}

// ---------------------------------------------------------------- capture (producer)

DAF_RT void daf_core_capture(daf_core *c, const AudioBufferList *in, const AudioTimeStamp *t)
{
    if (!in || in->mNumberBuffers == 0 || !t) {
        return;
    }
    const AudioBuffer *b0 = &in->mBuffers[0];
    if (b0->mNumberChannels == 0) {
        return;
    }
    const uint32_t n = b0->mDataByteSize / (b0->mNumberChannels * (uint32_t)sizeof(float));
    if (n == 0) {
        return;
    }
    const uint32_t nch = c->cfg.in_channels;

    // Timeline continuity: a jump in sample time means the device restarted or dropped data.
    if ((t->mFlags & kAudioTimeStampSampleTimeValid) && c->cap_have_expected) {
        const double d = t->mSampleTime - c->cap_expected_sample_time;
        if (d > 0.5 || d < -0.5) {
            c->cap_epoch++;
            atomic_fetch_add_explicit(&c->capture_discontinuities, 1, memory_order_relaxed);
        }
    }
    c->cap_expected_sample_time = t->mSampleTime + (double)n;
    c->cap_have_expected = (t->mFlags & kAudioTimeStampSampleTimeValid) != 0;

    // De-interleave every stream into the planar ring (with the mirrored guard region).
    int all_zero = 1;
    uint32_t ch_base = 0;
    for (uint32_t b = 0; b < in->mNumberBuffers && ch_base < nch; b++) {
        const AudioBuffer *buf = &in->mBuffers[b];
        const float *src = (const float *)buf->mData;
        const uint32_t bch = buf->mNumberChannels;
        if (!src || bch == 0 || buf->mDataByteSize < n * bch * sizeof(float)) {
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
                if (pos < RING_GUARD) {
                    ring[DAF_INPUT_RING_FRAMES + pos] = v;
                }
                const float a = fabs_f(v);
                peak = a > peak ? a : peak;
            }
            if (peak != 0.0f) {
                all_zero = 0;
            }
            peak_store(&c->in_peak[ch_base + k], peak);
        }
        ch_base += bch;
    }

    // Test tone: replaces one input with a phase-continuous sine clocked by the source device.
    const int32_t tone_ch = atomic_load_explicit(&c->tone_channel, memory_order_acquire);
    if (tone_ch >= 0 && (uint32_t)tone_ch < nch) {
        const uint32_t gen = atomic_load_explicit(&c->tone_gen, memory_order_acquire);
        if (gen != c->tone_seen_gen) {
            c->tone_seen_gen = gen;
            c->tone_re = 1.0;
            c->tone_im = 0.0;
        }
        const double cr = atomic_load_explicit(&c->tone_cos, memory_order_relaxed);
        const double ci = atomic_load_explicit(&c->tone_sin, memory_order_relaxed);
        const float amp = atomic_load_explicit(&c->tone_amp, memory_order_relaxed);
        float *ring = c->ring + (size_t)tone_ch * RING_STRIDE;
        double re = c->tone_re, im = c->tone_im;
        for (uint32_t f = 0; f < n; f++) {
            const float v = amp * (float)im;
            const int64_t pos = (c->cap_written + f) & RING_MASK;
            ring[pos] = v;
            if (pos < RING_GUARD) {
                ring[DAF_INPUT_RING_FRAMES + pos] = v;
            }
            const double nre = re * cr - im * ci;
            im = re * ci + im * cr;
            re = nre;
        }
        const double g = 1.5 - 0.5 * (re * re + im * im); // keep the phasor on the unit circle
        c->tone_re = re * g;
        c->tone_im = im * g;
        all_zero = 0;
    }

    if (all_zero) {
        atomic_fetch_add_explicit(&c->zero_blocks, 1, memory_order_relaxed);
    } else {
        atomic_store_explicit(&c->zero_blocks, 0, memory_order_relaxed);
    }

    c->cap_written += n;
    const double rs = (t->mFlags & kAudioTimeStampRateScalarValid) && t->mRateScalar > 0.0
                          ? t->mRateScalar
                          : 1.0;
    const double tpf = c->nominal_tpf_in * rs;
    const uint64_t host_end = t->mHostTime + (uint64_t)((double)n * tpf);

    // Publish the timing snapshot (seqlock).
    const uint32_t seq = atomic_load_explicit(&c->snap.seq, memory_order_relaxed);
    atomic_store_explicit(&c->snap.seq, seq + 1, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    atomic_store_explicit(&c->snap.written, c->cap_written, memory_order_relaxed);
    atomic_store_explicit(&c->snap.host_end, host_end, memory_order_relaxed);
    atomic_store_explicit(&c->snap.tpf_in, tpf, memory_order_relaxed);
    atomic_store_explicit(&c->snap.rs_in, rs, memory_order_relaxed);
    atomic_store_explicit(&c->snap.last_block, n, memory_order_relaxed);
    atomic_store_explicit(&c->snap.epoch, c->cap_epoch, memory_order_relaxed);
    atomic_store_explicit(&c->snap.seq, seq + 2, memory_order_release);

    atomic_fetch_add_explicit(&c->capture_cycles, 1, memory_order_relaxed);
}

// ---------------------------------------------------------------- rendering

static DAF_RT double measure_latency(const daf_renderer *r, const snapshot *s, uint64_t out_host,
                                     double tpf_out)
{
    // Capture time of read position R = r_base + r_frac, relative to the output's play time.
    const double behind = (double)(s->written - r->r_base) - r->r_frac; // input frames
    const double dt = (double)(int64_t)(out_host - s->host_end) + behind * s->tpf_in;
    return dt / tpf_out;
}

// Renders m frames of the 16-channel slot mix into dst (stride 16), which must be zeroed.
// Leaves silence when the source is stalled, resyncing or underrunning.
static DAF_RT void render_mix(daf_renderer *r, uint32_t m, uint64_t out_host, double rs_out,
                              uint64_t now_host, float *dst, const daf_params *p)
{
    daf_core *c = r->core;
    snapshot s;
    if (!read_snapshot(c, &s)) {
        return; // writer busy for 4 tries: extremely unlikely, emit one silent buffer
    }
    const double tpf_out = r->nominal_tpf_out * rs_out;
    atomic_store_explicit(&r->st_rs_out, rs_out, memory_order_relaxed);

    // ---- stall detection: is the source still delivering?
    const double block_ticks = (double)(s.last_block ? s.last_block : 512) * s.tpf_in;
    const double stall_ticks = 4.0 * block_ticks + 0.05 * c->cfg.host_ticks_per_second;
    const int fresh = s.written > 0 && (double)(int64_t)(now_host - s.host_end) < stall_ticks;
    if (!fresh) {
        if (r->state != DAF_STATE_WAITING) {
            atomic_fetch_add_explicit(&r->stalls, 1, memory_order_relaxed);
        }
        r->state = DAF_STATE_WAITING;
        atomic_store_explicit(&r->st_state, r->state, memory_order_relaxed);
        return;
    }
    if (r->state == DAF_STATE_WAITING) {
        r->state = DAF_STATE_RESYNC;
    }
    if (s.epoch != r->seen_epoch) {
        r->seen_epoch = s.epoch;
        if (r->state == DAF_STATE_RUNNING) {
            atomic_fetch_add_explicit(&r->epoch_changes, 1, memory_order_relaxed);
        }
        r->state = DAF_STATE_RESYNC;
    }

    const uint32_t half = r->rs.taps / 2;

    // ---- resync: pick a read position that is safe for every producer/consumer phase
    if (r->state == DAF_STATE_RESYNC) {
        if (s.written <= r->resync_after) {
            atomic_store_explicit(&r->st_state, r->state, memory_order_relaxed);
            return; // the source is late: resyncing onto stale data would just underrun again
        }
        r->resync_after = -1;
        const double ff = r->nominal_ratio * rs_out / s.rs_in;
        const int64_t need = (int64_t)s.last_block + (int64_t)((double)m * ff) + 1 + half + RESYNC_MARGIN;
        if (s.written < need + (int64_t)r->rs.taps) {
            atomic_store_explicit(&r->st_state, r->state, memory_order_relaxed);
            return; // not enough history yet
        }
        r->r_base = s.written - need;
        r->r_frac = 0.0;
        const double latency = measure_latency(r, &s, out_host, tpf_out);
        daf_rate_ctrl_reset(&r->rc, latency, s.rs_in, rs_out);
        r->fade_pos = 0;
        r->state = DAF_STATE_RUNNING;
        atomic_fetch_add_explicit(&r->resyncs, 1, memory_order_relaxed);
    }

    // ---- rate control
    const double latency = measure_latency(r, &s, out_host, tpf_out);
    const double dt = (double)m / r->cfg.out_rate;
    double ratio = daf_rate_ctrl_update(&r->rc, latency, s.rs_in, rs_out, r->nominal_ratio, dt);
    if (ratio <= 0.0) {
        ratio = r->nominal_ratio;
    }

    // ---- guards
    const int64_t last_needed = r->r_base + (int64_t)(r->r_frac + (double)(m - 1) * ratio) + half + 1;
    if (last_needed > s.written) {
        atomic_fetch_add_explicit(&r->underruns, 1, memory_order_relaxed);
        r->resync_after = s.written;
        r->state = DAF_STATE_RESYNC;
        atomic_store_explicit(&r->st_state, r->state, memory_order_relaxed);
        return;
    }
    const int64_t oldest_needed = r->r_base - (int64_t)half;
    if (s.written - oldest_needed > (int64_t)DAF_INPUT_RING_FRAMES - (int64_t)s.last_block) {
        atomic_fetch_add_explicit(&r->overruns, 1, memory_order_relaxed);
        r->state = DAF_STATE_RESYNC;
        atomic_store_explicit(&r->st_state, r->state, memory_order_relaxed);
        return;
    }

    // ---- which inputs are needed (targets plus gains still ramping down)
    const uint32_t nch = c->cfg.in_channels;
    uint32_t used = (p->used_mask | r->cur_used_mask);
    if (nch < 32) {
        used &= (1u << nch) - 1u;
    }

    // ---- resample used inputs into planar scratch
    const uint32_t stride = r->cfg.max_out_frames;
    if (used) {
        const uint32_t taps = r->rs.taps;
        for (uint32_t f = 0; f < m; f++) {
            const double pos = r->r_frac + (double)f * ratio;
            const int64_t ip = (int64_t)pos;
            const double mu = pos - (double)ip;
            daf_resampler_kernel(&r->rs, mu, r->kernel);
            const int64_t start = (r->r_base + ip - (int64_t)half + 1) & RING_MASK;
            for (uint32_t ch = 0; ch < nch; ch++) {
                if (!(used & (1u << ch))) {
                    continue;
                }
                const float *x = c->ring + (size_t)ch * RING_STRIDE + start;
                r->scratch[(size_t)ch * stride + f] = daf_dot(r->kernel, x, taps);
            }
        }
    }

    // ---- gain/pan matrix with per-buffer linear ramps
    const float inv_m = 1.0f / (float)m;
    for (uint32_t slot = 0; slot < DAF_SLOTS; slot++) {
        const int active = p->slot_active[slot] != 0;
        for (uint32_t side = 0; side < 2; side++) {
            float *o = dst + 2 * slot + side;
            for (uint32_t ch = 0; ch < nch; ch++) {
                const float g1 = active ? p->gain[slot][side][ch] : 0.0f;
                const float g0 = r->cur_gain[slot][side][ch];
                if (g0 == 0.0f && g1 == 0.0f) {
                    continue;
                }
                r->cur_gain[slot][side][ch] = g1;
                if (!(used & (1u << ch))) {
                    continue;
                }
                const float *x = r->scratch + (size_t)ch * stride;
                if (g0 == g1) {
                    for (uint32_t f = 0; f < m; f++) {
                        o[(size_t)f * DAF_OUT_CHANNELS] += g1 * x[f];
                    }
                } else {
                    const float step = (g1 - g0) * inv_m;
                    for (uint32_t f = 0; f < m; f++) {
                        o[(size_t)f * DAF_OUT_CHANNELS] += (g0 + step * (float)(f + 1)) * x[f];
                    }
                }
            }
        }
    }
    r->cur_used_mask = p->used_mask;

    // ---- fade-in after resync, sanitize, meters
    float peaks[DAF_OUT_CHANNELS] = {0};
    for (uint32_t f = 0; f < m; f++) {
        float fade = 1.0f;
        if (r->fade_pos < FADE_FRAMES) {
            fade = (float)r->fade_pos / (float)FADE_FRAMES;
            r->fade_pos++;
        }
        float *frame = dst + (size_t)f * DAF_OUT_CHANNELS;
        for (uint32_t k = 0; k < DAF_OUT_CHANNELS; k++) {
            float v = frame[k] * fade;
            if (!(v == v)) {
                v = 0.0f; // NaN
            }
            v = v > 1.0f ? 1.0f : (v < -1.0f ? -1.0f : v);
            frame[k] = v;
            const float a = fabs_f(v);
            peaks[k] = a > peaks[k] ? a : peaks[k];
        }
    }
    for (uint32_t k = 0; k < DAF_OUT_CHANNELS; k++) {
        if (peaks[k] > 0.0f) {
            peak_store(&r->peak[k], peaks[k]);
        }
    }

    // ---- advance the read position
    const double adv = r->r_frac + (double)m * ratio;
    const int64_t whole = (int64_t)adv;
    r->r_base += whole;
    r->r_frac = adv - (double)whole;

    atomic_store_explicit(&r->st_state, r->state, memory_order_relaxed);
    atomic_store_explicit(&r->st_locked, (uint32_t)r->rc.locked, memory_order_relaxed);
    atomic_store_explicit(&r->st_ratio, ratio, memory_order_relaxed);
    atomic_store_explicit(&r->st_latency, latency, memory_order_relaxed);
    atomic_store_explicit(&r->st_error, r->rc.last_error, memory_order_relaxed);
    atomic_store_explicit(&r->st_target, r->rc.target, memory_order_relaxed);
}

static DAF_RT void silence(AudioBufferList *out)
{
    for (uint32_t b = 0; b < out->mNumberBuffers; b++) {
        if (out->mBuffers[b].mData) {
            memset(out->mBuffers[b].mData, 0, out->mBuffers[b].mDataByteSize);
        }
    }
}

// Writes one sample to absolute output channel `ch`, wherever it lives in the buffer list.
static DAF_RT void store_channel(AudioBufferList *out, uint32_t ch, uint32_t frame, float v)
{
    uint32_t base = 0;
    for (uint32_t b = 0; b < out->mNumberBuffers; b++) {
        AudioBuffer *buf = &out->mBuffers[b];
        const uint32_t n = buf->mNumberChannels;
        if (ch < base + n) {
            if (buf->mData) {
                ((float *)buf->mData)[(size_t)frame * n + (ch - base)] = v;
            }
            return;
        }
        base += n;
    }
}

static DAF_RT uint32_t total_channels(const AudioBufferList *out)
{
    uint32_t n = 0;
    for (uint32_t b = 0; b < out->mNumberBuffers; b++) {
        n += out->mBuffers[b].mNumberChannels;
    }
    return n;
}

// Monitored slots summed into one stereo pair, with per-buffer ramps of each slot's level.
static DAF_RT void write_monitor(daf_renderer *r, AudioBufferList *out, uint32_t m, const daf_params *p)
{
    const uint32_t channels = total_channels(out);
    const uint32_t left = r->cfg.monitor_channel;
    if (left >= channels) {
        return;
    }
    const int stereo = left + 1 < channels;
    const float inv_m = 1.0f / (float)m;
    float g0[DAF_SLOTS], step[DAF_SLOTS];
    int any = 0;
    for (uint32_t s = 0; s < DAF_SLOTS; s++) {
        const float target = (p->monitor_mask & (1u << s)) && p->slot_active[s] ? p->monitor_gain : 0.0f;
        g0[s] = r->cur_monitor[s];
        step[s] = (target - g0[s]) * inv_m;
        r->cur_monitor[s] = target;
        any |= g0[s] != 0.0f || target != 0.0f;
    }
    if (!any) {
        return;
    }
    for (uint32_t f = 0; f < m; f++) {
        const float *frame = r->mix + (size_t)f * DAF_OUT_CHANNELS;
        float l = 0.0f, rr = 0.0f;
        for (uint32_t s = 0; s < DAF_SLOTS; s++) {
            const float g = g0[s] + step[s] * (float)(f + 1);
            l += g * frame[2 * s];
            rr += g * frame[2 * s + 1];
        }
        l = l > 1.0f ? 1.0f : (l < -1.0f ? -1.0f : l);
        rr = rr > 1.0f ? 1.0f : (rr < -1.0f ? -1.0f : rr);
        if (stereo) {
            store_channel(out, left, f, l);
            store_channel(out, left + 1, f, rr);
        } else {
            store_channel(out, left, f, 0.5f * (l + rr));
        }
    }
}

DAF_RT void daf_renderer_render(daf_renderer *r, AudioBufferList *out, const AudioTimeStamp *out_time,
                                const AudioTimeStamp *now)
{
    atomic_fetch_add_explicit(&r->render_cycles, 1, memory_order_relaxed);
    if (!out || out->mNumberBuffers == 0 || !out_time) {
        return;
    }
    silence(out);
    const AudioBuffer *b0 = &out->mBuffers[0];
    if (!b0->mData || b0->mNumberChannels == 0) {
        atomic_fetch_add_explicit(&r->render_errors, 1, memory_order_relaxed);
        return;
    }
    const uint32_t m = b0->mDataByteSize / (b0->mNumberChannels * (uint32_t)sizeof(float));
    if (m == 0) {
        return;
    }
    atomic_store_explicit(&r->st_last_out_block, m, memory_order_relaxed);
    if (m > r->cfg.max_out_frames ||
        (r->cfg.kind == DAF_SINK_SLOTS && b0->mNumberChannels != DAF_OUT_CHANNELS)) {
        atomic_fetch_add_explicit(&r->render_errors, 1, memory_order_relaxed);
        return;
    }

    const daf_params *p = daf_triple_acquire(&r->params);
    const double rs_out = (out_time->mFlags & kAudioTimeStampRateScalarValid) && out_time->mRateScalar > 0.0
                              ? out_time->mRateScalar
                              : 1.0;
    const uint64_t now_host =
        (now && (now->mFlags & kAudioTimeStampHostTimeValid)) ? now->mHostTime : out_time->mHostTime;

    if (r->cfg.kind == DAF_SINK_SLOTS) {
        render_mix(r, m, out_time->mHostTime, rs_out, now_host, (float *)b0->mData, p);
    } else {
        memset(r->mix, 0, (size_t)m * DAF_OUT_CHANNELS * sizeof(float));
        render_mix(r, m, out_time->mHostTime, rs_out, now_host, r->mix, p);
        write_monitor(r, out, m, p);
    }
}

DAF_RT void daf_core_render(daf_core *c, AudioBufferList *out, const AudioTimeStamp *out_time,
                            const AudioTimeStamp *now)
{
    daf_renderer_render(c->main, out, out_time, now);
}

DAF_RT void daf_core_push(daf_core *c, daf_vring *ring, uint64_t now_host, uint64_t anchor,
                          double tpf)
{
    daf_renderer *r = c->main;
    if (!ring || tpf <= 0.0 || now_host < anchor) {
        return;
    }
    const int64_t now_st = (int64_t)((double)(now_host - anchor) / tpf);
    const uint32_t block = atomic_load_explicit(&c->snap.last_block, memory_order_relaxed);
    // Stay ahead of the mic readers until the next capture callback, plus one chunk.
    const int64_t lead = (int64_t)(block ? block : 512) + DAF_PUSH_CHUNK;
    const int64_t target = now_st + lead;

    if (!c->push_valid || c->push_w < now_st || c->push_w > target + 4 * lead) {
        // First call, or the timelines jumped (sleep, stall): restart the write head.
        if (c->push_valid && r->state == DAF_STATE_RUNNING) {
            r->state = DAF_STATE_RESYNC;
        }
        c->push_w = now_st + lead / 2;
        c->push_valid = 1;
    }

    const daf_params *p = daf_triple_acquire(&r->params);
    while (c->push_w < target) {
        int64_t m = target - c->push_w;
        if (m > (int64_t)DAF_PUSH_CHUNK) {
            m = DAF_PUSH_CHUNK;
        }
        memset(r->mix, 0, (size_t)m * DAF_OUT_CHANNELS * sizeof(float));
        const uint64_t out_host = anchor + (uint64_t)((double)c->push_w * tpf);
        atomic_fetch_add_explicit(&r->render_cycles, 1, memory_order_relaxed);
        atomic_store_explicit(&r->st_last_out_block, (uint32_t)m, memory_order_relaxed);
        render_mix(r, (uint32_t)m, out_host, 1.0, now_host, r->mix, p);
        daf_vring_write(ring, c->push_w, r->mix, (uint32_t)m);
        c->push_w += m;
    }
}

// ---------------------------------------------------------------- control side

void daf_renderer_publish(daf_renderer *r, const daf_params *params)
{
    daf_triple_publish(&r->params, params);
}

void daf_core_publish(daf_core *c, const daf_params *params)
{
    daf_renderer_publish(c->main, params);
}

void daf_core_set_test_tone(daf_core *c, int32_t channel, double hz, float amplitude)
{
    if (channel < 0 || hz <= 0.0) {
        atomic_store_explicit(&c->tone_channel, -1, memory_order_release);
        return;
    }
    const double w = 2.0 * 3.14159265358979323846 * hz / c->cfg.in_rate;
    atomic_store_explicit(&c->tone_cos, __builtin_cos(w), memory_order_relaxed);
    atomic_store_explicit(&c->tone_sin, __builtin_sin(w), memory_order_relaxed);
    atomic_store_explicit(&c->tone_amp, amplitude, memory_order_relaxed);
    atomic_fetch_add_explicit(&c->tone_gen, 1, memory_order_release);
    atomic_store_explicit(&c->tone_channel, channel, memory_order_release);
}

void daf_core_read_meters(daf_core *c, float *in_peaks, uint32_t n, float *mic_peaks)
{
    for (uint32_t i = 0; i < n && i < DAF_MAX_INPUTS; i++) {
        in_peaks[i] = bits_float(atomic_exchange_explicit(&c->in_peak[i], 0, memory_order_relaxed));
    }
    if (mic_peaks) {
        for (uint32_t k = 0; k < DAF_OUT_CHANNELS; k++) {
            mic_peaks[k] =
                bits_float(atomic_exchange_explicit(&c->main->peak[k], 0, memory_order_relaxed));
        }
    }
}

void daf_renderer_get_stats(daf_renderer *r, daf_engine_stats *st)
{
    daf_core *c = r->core;
    memset(st, 0, sizeof(*st));
    st->capture_cycles = atomic_load_explicit(&c->capture_cycles, memory_order_relaxed);
    st->capture_discontinuities = atomic_load_explicit(&c->capture_discontinuities, memory_order_relaxed);
    st->zero_input_blocks = atomic_load_explicit(&c->zero_blocks, memory_order_relaxed);
    st->last_in_block = atomic_load_explicit(&c->snap.last_block, memory_order_relaxed);
    st->in_channels = c->cfg.in_channels;
    st->in_rate = c->cfg.in_rate;
    st->rate_scalar_in = atomic_load_explicit(&c->snap.rs_in, memory_order_relaxed);

    st->render_cycles = atomic_load_explicit(&r->render_cycles, memory_order_relaxed);
    st->resyncs = atomic_load_explicit(&r->resyncs, memory_order_relaxed);
    st->underruns = atomic_load_explicit(&r->underruns, memory_order_relaxed);
    st->overruns = atomic_load_explicit(&r->overruns, memory_order_relaxed);
    st->stalls = atomic_load_explicit(&r->stalls, memory_order_relaxed);
    st->epoch_changes = atomic_load_explicit(&r->epoch_changes, memory_order_relaxed);
    st->render_errors = atomic_load_explicit(&r->render_errors, memory_order_relaxed);
    st->state = atomic_load_explicit(&r->st_state, memory_order_relaxed);
    st->locked = atomic_load_explicit(&r->st_locked, memory_order_relaxed);
    st->last_out_block = atomic_load_explicit(&r->st_last_out_block, memory_order_relaxed);
    st->ratio = atomic_load_explicit(&r->st_ratio, memory_order_relaxed);
    st->ratio_ppm = (st->ratio / r->nominal_ratio - 1.0) * 1e6;
    st->latency_frames = atomic_load_explicit(&r->st_latency, memory_order_relaxed);
    st->latency_error = atomic_load_explicit(&r->st_error, memory_order_relaxed);
    st->target_latency = atomic_load_explicit(&r->st_target, memory_order_relaxed);
    st->rate_scalar_out = atomic_load_explicit(&r->st_rs_out, memory_order_relaxed);
}

void daf_core_get_stats(daf_core *c, daf_engine_stats *st)
{
    daf_renderer_get_stats(c->main, st);
}
