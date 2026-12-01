// Rate controller: keeps the capture-to-feeder latency constant.
//   ratio = feed_forward * (1 + PI(latency - target))
// feed_forward comes from the HAL rate scalars of both devices (their measured clock speeds);
// the PI term removes what is left. Pure functions, unit-tested with a simulated clock.
#ifndef DAF_RATE_CTRL_H
#define DAF_RATE_CTRL_H

#include "daf_rt.h"

#include <stdint.h>

typedef struct {
    double kp;          // per frame of latency error
    double ki;          // per frame*second
    double max_corr;    // clamp of the PI correction
    double tau;         // seconds, low-pass of the rate scalars
    double meas_tau;    // seconds, low-pass of the latency measurement (timestamp jitter)
    double lock_window; // frames
    double lock_time;   // seconds within the window before "locked"

    double target;
    double latency_lp;
    double integ;
    double rs_in_lp;
    double rs_out_lp;
    double in_window_s;
    double last_error;
    double last_ratio;
    int locked;
} daf_rate_ctrl;

void daf_rate_ctrl_defaults(daf_rate_ctrl *c);
DAF_RT void daf_rate_ctrl_reset(daf_rate_ctrl *c, double target, double rs_in, double rs_out);
// latency in output frames; dt = seconds covered by this render cycle.
DAF_RT double daf_rate_ctrl_update(daf_rate_ctrl *c, double latency, double rs_in, double rs_out,
                                   double nominal_ratio, double dt);

#endif
