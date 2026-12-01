// Routing parameters and engine statistics exchanged between the app and the realtime core.
#ifndef DAF_PARAMS_H
#define DAF_PARAMS_H

#include <stdint.h>

#define DAF_MAX_INPUTS 32
#define DAF_SLOTS 8

// Final linear gains, computed by the app: gain[slot][0=L,1=R][input].
typedef struct {
    uint32_t num_inputs;
    uint32_t used_mask; // bit i set when any gain of input i is non-zero
    uint8_t slot_active[DAF_SLOTS];
    float gain[DAF_SLOTS][2][DAF_MAX_INPUTS];
    uint8_t monitor_mask; // slots mixed into the monitor output
    float monitor_gain;   // linear
    uint64_t generation;
} daf_params;

#include <string.h>

// Accessors for Swift, which imports the fixed-size arrays above as tuples.
static inline void daf_params_clear(daf_params *p, uint32_t num_inputs)
{
    memset(p, 0, sizeof(*p));
    p->num_inputs = num_inputs;
}

static inline void daf_params_set_gain(daf_params *p, uint32_t slot, uint32_t side, uint32_t input,
                                       float gain)
{
    if (slot >= DAF_SLOTS || side > 1 || input >= DAF_MAX_INPUTS) {
        return;
    }
    p->gain[slot][side][input] = gain;
    if (gain != 0.0f) {
        p->used_mask |= 1u << input;
    }
}

static inline void daf_params_set_slot_active(daf_params *p, uint32_t slot, int active)
{
    if (slot < DAF_SLOTS) {
        p->slot_active[slot] = active ? 1 : 0;
    }
}

static inline void daf_params_set_monitor(daf_params *p, uint8_t mask, float gain)
{
    p->monitor_mask = mask;
    p->monitor_gain = gain;
}

static inline float daf_params_get_gain(const daf_params *p, uint32_t slot, uint32_t side,
                                        uint32_t input)
{
    return (slot < DAF_SLOTS && side <= 1 && input < DAF_MAX_INPUTS) ? p->gain[slot][side][input] : 0.0f;
}

typedef enum {
    DAF_STATE_WAITING = 0, // no fresh input; outputs silence
    DAF_STATE_RESYNC = 1,  // choosing a new read position
    DAF_STATE_RUNNING = 2,
} daf_render_state;

typedef struct {
    uint64_t capture_cycles;
    uint64_t render_cycles;
    uint64_t resyncs;
    uint64_t underruns;
    uint64_t overruns;
    uint64_t stalls;
    uint64_t epoch_changes;
    uint64_t capture_discontinuities;
    uint64_t render_errors;
    uint64_t zero_input_blocks; // consecutive all-zero input blocks (permission/interface check)
    uint32_t state;
    uint32_t locked;
    uint32_t last_in_block;
    uint32_t last_out_block;
    uint32_t in_channels;
    double in_rate;
    double ratio;          // input frames consumed per output frame
    double ratio_ppm;      // deviation from the nominal ratio
    double latency_frames; // capture-to-feeder latency, output frames
    double latency_error;  // latency_frames - target
    double target_latency;
    double rate_scalar_in;
    double rate_scalar_out;
} daf_engine_stats;

#endif
