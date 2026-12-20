#include "daf_rate_ctrl.h"

static inline DAF_RT int pos_d(double x) { return __builtin_isfinite(x) && x > 0.0; }

void daf_rate_ctrl_defaults(daf_rate_ctrl *c) {
    if (!c) return;
    const double kp = 2.0e-6;
    *c = (daf_rate_ctrl){
        .kp = kp, .ki = 48000.0 * kp * kp / 4.0, .max_corr = 500e-6, .tau = 5.0, .meas_tau = 1.0,
        .lock_window = 32.0, .lock_time = 5.0, .rs_in_lp = 1.0, .rs_out_lp = 1.0, .last_ratio = 1.0,
    };
}

DAF_RT void daf_rate_ctrl_reset(daf_rate_ctrl *c, double target, double rs_in, double rs_out) {
    if (!c) return;
    c->target = c->latency_lp = __builtin_isfinite(target) ? target : 0.0;
    c->rs_in_lp = pos_d(rs_in) ? rs_in : 1.0;
    c->rs_out_lp = pos_d(rs_out) ? rs_out : 1.0;
    c->integ = c->in_window_s = c->last_error = 0.0;
    c->locked = 0;
}

DAF_RT double daf_rate_ctrl_update(daf_rate_ctrl *c, double latency, double rs_in, double rs_out,
                                   double nominal_ratio, double dt) {
    if (DAF_UNLIKELY(!c || !pos_d(nominal_ratio))) return 1.0;
    if (DAF_UNLIKELY(!pos_d(dt) || !__builtin_isfinite(latency)))
        return c->last_ratio > 0.0 ? c->last_ratio : nominal_ratio;
    const double alpha = dt / (c->tau + dt);
    if (pos_d(rs_in)) c->rs_in_lp += alpha * (rs_in - c->rs_in_lp);
    if (pos_d(rs_out)) c->rs_out_lp += alpha * (rs_out - c->rs_out_lp);
    const double ff = nominal_ratio * c->rs_out_lp / c->rs_in_lp;

    c->latency_lp += dt / (c->meas_tau + dt) * (latency - c->latency_lp);
    const double e = c->latency_lp - c->target, integ = c->integ + e * dt;
    double corr = c->kp * e + c->ki * integ;
    if (corr > c->max_corr) corr = c->max_corr;
    else if (corr < -c->max_corr) corr = -c->max_corr;
    else c->integ = integ;

    c->in_window_s = ((e < 0.0 ? -e : e) < c->lock_window) ? c->in_window_s + dt : 0.0;
    c->locked = c->in_window_s >= c->lock_time;
    c->last_error = e;
    return (c->last_ratio = ff * (1.0 + corr));
}
