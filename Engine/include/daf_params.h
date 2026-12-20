#ifndef DAF_PARAMS_H
#define DAF_PARAMS_H
#include <stdint.h>
#include <string.h>

#define DAF_MAX_INPUTS 32
#define DAF_SLOTS 8

typedef struct {
    uint32_t num_inputs, used_mask;
    uint8_t slot_active[DAF_SLOTS];
    float gain[DAF_SLOTS][2][DAF_MAX_INPUTS];
    uint8_t monitor_mask;
    float monitor_gain;
    uint64_t generation;
} daf_params;

static inline void daf_params_clear(daf_params *p, uint32_t num_inputs) { memset(p, 0, sizeof(*p)); p->num_inputs = num_inputs; }
static inline void daf_params_set_gain(daf_params *p, uint32_t slot, uint32_t side, uint32_t input, float gain) {
    if (slot >= DAF_SLOTS || side > 1 || input >= DAF_MAX_INPUTS) return;
    p->gain[slot][side][input] = gain;
    if (gain != 0.0f) p->used_mask |= 1u << input;
}
static inline void daf_params_set_slot_active(daf_params *p, uint32_t slot, int active) { if (slot < DAF_SLOTS) p->slot_active[slot] = active ? 1 : 0; }
static inline void daf_params_set_monitor(daf_params *p, uint8_t mask, float gain) { p->monitor_mask = mask; p->monitor_gain = gain; }
static inline float daf_params_get_gain(const daf_params *p, uint32_t slot, uint32_t side, uint32_t input) {
    return (slot < DAF_SLOTS && side <= 1 && input < DAF_MAX_INPUTS) ? p->gain[slot][side][input] : 0.0f;
}

typedef enum { DAF_STATE_WAITING = 0, DAF_STATE_RESYNC = 1, DAF_STATE_RUNNING = 2 } daf_render_state;

typedef struct {
    uint64_t capture_cycles, render_cycles, resyncs, underruns, overruns, stalls;
    uint64_t epoch_changes, capture_discontinuities, render_errors, zero_input_blocks;
    uint32_t state, locked, last_in_block, last_out_block, in_channels;
    double in_rate, ratio, ratio_ppm, latency_frames, latency_error, target_latency, rate_scalar_in, rate_scalar_out;
} daf_engine_stats;
#endif
