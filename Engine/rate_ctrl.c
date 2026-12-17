#include "daf_rate_ctrl.h"

static inline DAF_RT int finite_d(double x)
{
    return __builtin_isfinite(x);
}

void daf_rate_ctrl_defaults(daf_rate_ctrl *c)
{
    if (!c) {
        return;
    }
    // Latency error decays with time constant ~1 / (kp * 48000) ≈ 10 s; ki gives a critically
    // damped loop (zeta = 1): ki = 48000 * kp^2 / 4.
    c->kp = 2.0e-6;
    c->ki = 48000.0 * c->kp * c->kp / 4.0;
    c->max_corr = 500e-6;
    c->tau = 5.0;
    c->meas_tau = 1.0;
    c->lock_window = 32.0;
    c->lock_time = 5.0;
    c->target = 0.0;
    c->latency_lp = 0.0;
    c->integ = 0.0;
    c->rs_in_lp = 1.0;
    c->rs_out_lp = 1.0;
    c->in_window_s = 0.0;
    c->last_error = 0.0;
    c->last_ratio = 1.0;
    c->locked = 0;
}

DAF_RT void daf_rate_ctrl_reset(daf_rate_ctrl *c, double target, double rs_in, double rs_out)
{
    if (!c) {
        return;
    }
    c->target = finite_d(target) ? target : 0.0;
    c->latency_lp = c->target;
    c->integ = 0.0;
    c->rs_in_lp = (finite_d(rs_in) && rs_in > 0.0) ? rs_in : 1.0;
    c->rs_out_lp = (finite_d(rs_out) && rs_out > 0.0) ? rs_out : 1.0;
    c->in_window_s = 0.0;
    c->last_error = 0.0;
    c->locked = 0;
}

DAF_RT double daf_rate_ctrl_update(daf_rate_ctrl *c, double latency, double rs_in, double rs_out,
                                   double nominal_ratio, double dt)
{
    if (DAF_UNLIKELY(!c || !finite_d(nominal_ratio) || nominal_ratio <= 0.0)) {
        return 1.0;
    }
    if (DAF_UNLIKELY(!finite_d(dt) || dt <= 0.0 || !finite_d(latency))) {
        return c->last_ratio > 0.0 ? c->last_ratio : nominal_ratio;
    }
    const double alpha = dt / (c->tau + dt);
    if (finite_d(rs_in) && rs_in > 0.0) {
        c->rs_in_lp += alpha * (rs_in - c->rs_in_lp);
    }
    if (finite_d(rs_out) && rs_out > 0.0) {
        c->rs_out_lp += alpha * (rs_out - c->rs_out_lp);
    }
    // Rate scalars are actual/nominal host ticks per frame: a slower clock has a larger scalar.
    const double ff = nominal_ratio * c->rs_out_lp / c->rs_in_lp;

    c->latency_lp += dt / (c->meas_tau + dt) * (latency - c->latency_lp);
    const double e = c->latency_lp - c->target;
    const double integ = c->integ + e * dt;
    double corr = c->kp * e + c->ki * integ;
    if (corr > c->max_corr) {
        corr = c->max_corr; // anti-windup: keep the old integral while saturated
    } else if (corr < -c->max_corr) {
        corr = -c->max_corr;
    } else {
        c->integ = integ;
    }

    const double ae = e < 0.0 ? -e : e;
    if (ae < c->lock_window) {
        c->in_window_s += dt;
    } else {
        c->in_window_s = 0.0;
    }
    c->locked = c->in_window_s >= c->lock_time;
    c->last_error = e;
    c->last_ratio = ff * (1.0 + corr);
    return c->last_ratio;
}
