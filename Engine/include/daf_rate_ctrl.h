#ifndef DAF_RATE_CTRL_H
#define DAF_RATE_CTRL_H
#include "daf_rt.h"
#include <stdint.h>

typedef struct {
    double kp, ki, max_corr, tau, meas_tau, lock_window, lock_time;
    double target, latency_lp, integ, rs_in_lp, rs_out_lp, in_window_s, last_error, last_ratio;
    int locked;
} daf_rate_ctrl;

void daf_rate_ctrl_defaults(daf_rate_ctrl *c);
DAF_RT void daf_rate_ctrl_reset(daf_rate_ctrl *c, double target, double rs_in, double rs_out);
DAF_RT double daf_rate_ctrl_update(daf_rate_ctrl *c, double latency, double rs_in, double rs_out, double nominal_ratio, double dt);
#endif
