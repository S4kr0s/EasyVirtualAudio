#include "daf_resampler.h"

#include <math.h>
#include <stdlib.h>

static double bessel_i0(double x)
{
    double sum = 1.0, term = 1.0;
    const double q = x * x / 4.0;
    for (int k = 1; k < 64; k++) {
        term *= q / ((double)k * (double)k);
        sum += term;
        if (term < sum * 1e-17) {
            break;
        }
    }
    return sum;
}

int daf_resampler_init(daf_resampler *r, double ratio)
{
    const double down = ratio > 1.0 ? ratio : 1.0;
    uint32_t taps = 32u * (uint32_t)ceil(down);
    if (taps > DAF_RESAMPLER_MAX_TAPS) {
        taps = DAF_RESAMPLER_MAX_TAPS;
    }
    r->taps = taps;
    r->phases = DAF_RESAMPLER_PHASES;
    r->table = calloc((size_t)(r->phases + 1) * taps, sizeof(float));
    if (!r->table) {
        return -1;
    }

    // Cutoff in cycles per input sample: 0.45 of the output Nyquist, never above the input's.
    const double fc = 0.45 * (1.0 / down);
    const double beta = 8.6;
    const double half = (double)taps / 2.0;
    const double i0beta = bessel_i0(beta);

    for (uint32_t p = 0; p <= r->phases; p++) {
        const double mu = (double)p / (double)r->phases;
        double sum = 0.0;
        double coeffs[DAF_RESAMPLER_MAX_TAPS];
        for (uint32_t j = 0; j < taps; j++) {
            // Distance from the interpolation point to tap j.
            const double t = (double)j - (half - 1.0) - mu;
            const double x = 2.0 * fc * t;
            const double sinc = fabs(x) < 1e-12 ? 1.0 : sin(M_PI * x) / (M_PI * x);
            const double wpos = t / half;
            const double w = fabs(wpos) >= 1.0 ? 0.0 : bessel_i0(beta * sqrt(1.0 - wpos * wpos)) / i0beta;
            coeffs[j] = 2.0 * fc * sinc * w;
            sum += coeffs[j];
        }
        for (uint32_t j = 0; j < taps; j++) {
            r->table[(size_t)p * taps + j] = (float)(coeffs[j] / sum); // unity DC gain per phase
        }
    }
    return 0;
}

void daf_resampler_free(daf_resampler *r)
{
    free(r->table);
    r->table = NULL;
}

DAF_RT void daf_resampler_kernel(const daf_resampler *r, double mu, float *kernel)
{
    const double pos = mu * (double)r->phases;
    uint32_t p0 = (uint32_t)pos;
    if (p0 >= r->phases) {
        p0 = r->phases - 1;
    }
    const float a = (float)(pos - (double)p0);
    const float *h0 = r->table + (size_t)p0 * r->taps;
    const float *h1 = h0 + r->taps;
    for (uint32_t j = 0; j < r->taps; j++) {
        kernel[j] = h0[j] + a * (h1[j] - h0[j]);
    }
}

DAF_RT float daf_dot(const float *a, const float *b, uint32_t n)
{
    float s0 = 0.0f, s1 = 0.0f, s2 = 0.0f, s3 = 0.0f;
    uint32_t j = 0;
    for (; j + 4 <= n; j += 4) {
        s0 += a[j] * b[j];
        s1 += a[j + 1] * b[j + 1];
        s2 += a[j + 2] * b[j + 2];
        s3 += a[j + 3] * b[j + 3];
    }
    for (; j < n; j++) {
        s0 += a[j] * b[j];
    }
    return (s0 + s1) + (s2 + s3);
}
