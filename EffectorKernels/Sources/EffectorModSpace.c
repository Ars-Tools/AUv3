//
//  EffectorModSpace.c
//  AUv3.EffectorKernels — C11 Modulation (`Chorus`, `Flanger`, `Phaser`) & Space (`StereoDelay`, `Reverb`)
//

#include "EffectorKernels.h"
#include <math.h>
#include <string.h>

#if defined(__clang__)
#pragma clang optimize on
#endif

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

static inline float efx_mod_finite_f32(float x) {
    uint32_t bits;
    memcpy(&bits, &x, sizeof(bits));
    uint32_t abs_bits = bits & 0x7FFFFFFFu;
    if (__builtin_expect(abs_bits >= 0x7F800000u || abs_bits < 0x00800000u, 0)) {
        return 0.0f;
    }
    return x;
}

static inline float efx_mod_flush_f32(float x) {
    uint32_t bits;
    memcpy(&bits, &x, sizeof(bits));
    uint32_t abs_bits = bits & 0x7FFFFFFFu;
    if (__builtin_expect(abs_bits >= 0x7F800000u || abs_bits < 0x1E3CE508u, 0)) {
        return 0.0f; // flush NaN/Inf and |x| < 1e-20f
    }
    return x;
}

static inline double efx_mod_flush_f64(double x) {
    uint64_t bits;
    memcpy(&bits, &x, sizeof(bits));
    uint64_t abs_bits = bits & 0x7FFFFFFFFFFFFFFFULL;
    if (__builtin_expect(abs_bits >= 0x7FF0000000000000ULL || abs_bits < 0x3970000000000000ULL, 0)) {
        return 0.0;
    }
    return x;
}

/// 4-point Catmull-Rom cubic fractional delay reader (`delay_samples >= 2.0` so `i0` never reads `write_idx` before write).
/// At exact integer `delay_samples` (`frac == 0.0f`), returns `ring[(write_idx - int_d) & mask]` bit-for-bit.
static inline float efx_ring_read_cubic_f32(
    const float *__restrict ring,
    int32_t mask,
    int32_t write_idx,
    double delay_samples
) {
    double max_d = (double)(mask - 3);
    double d = delay_samples < 2.0 ? 2.0 : (delay_samples > max_d ? max_d : delay_samples);
    int32_t int_d = (int32_t)d;
    float frac = (float)(d - (double)int_d);
    int32_t i1 = (write_idx - int_d) & mask;
    if (frac == 0.0f) {
        return ring[i1];
    }
    int32_t i0 = (i1 + 1) & mask;
    int32_t i2 = (i1 - 1) & mask;
    int32_t i3 = (i1 - 2) & mask;

    float y0 = ring[i0];
    float y1 = ring[i1];
    float y2 = ring[i2];
    float y3 = ring[i3];

    float c0 = y1;
    float c1 = 0.5f * (y2 - y0);
    float c2 = y0 - 2.5f * y1 + 2.0f * y2 - 0.5f * y3;
    float c3 = 0.5f * (y3 - y0) + 1.5f * (y1 - y2);
    return fmaf(fmaf(fmaf(c3, frac, c2), frac, c1), frac, c0);
}

// MARK: - Ensemble Chorus (4-Point Cubic + Soft-Saturated Feedback)

void efx_chorus_delay_f32(
    float *delay_ring,
    int32_t ring_capacity_pow2,
    int32_t *io_write_idx,
    double *io_lfo_phase,
    const efx_chorus_params_t *params,
    float *const *audio_channels,
    float *wet_planar,
    int32_t wet_channel_stride,
    int32_t active_channels,
    int32_t frame_count
) {
    if (active_channels <= 0 || frame_count <= 0 || ring_capacity_pow2 < 8) {
        return;
    }
    const double fs = params->sample_rate;
    const double two_pi = 2.0 * M_PI;
    const double phase_inc = two_pi * params->rate_hz / fs;
    const double center_smp = params->center_delay_ms * 0.001 * fs;
    const double depth_smp = params->depth_ms * 0.001 * fs;
    const double spread = params->stereo_spread_rad;
    const float fb = params->feedback;
    const int32_t mask = ring_capacity_pow2 - 1;

    int32_t w_idx = *io_write_idx & mask;
    double lfo = *io_lfo_phase;

    for (int32_t i = 0; i < frame_count; ++i) {
        for (int32_t ch = 0; ch < active_channels; ++ch) {
            float *__restrict ch_ring = delay_ring + (size_t)ch * (size_t)ring_capacity_pow2;
            double ph = lfo + (double)ch * spread;
            double mod_delay = fma(depth_smp, sin(ph), center_smp);
            float delayed = efx_ring_read_cubic_f32(ch_ring, mask, w_idx, mod_delay);
            float x = efx_mod_finite_f32(audio_channels[ch][i]);
            ch_ring[w_idx] = efx_mod_flush_f32(tanhf(fmaf(fb, delayed, x)));
            wet_planar[(size_t)ch * (size_t)wet_channel_stride + (size_t)i] = efx_mod_finite_f32(delayed);
        }
        w_idx = (w_idx + 1) & mask;
        lfo += phase_inc;
        if (lfo >= two_pi) {
            lfo -= two_pi;
        }
    }

    *io_write_idx = w_idx;
    *io_lfo_phase = lfo;
}

// MARK: - 4-Point Cubic Comb Stereo Flanger

void efx_flanger_process_f32(
    float *delay_ring,
    int32_t ring_capacity_pow2,
    int32_t *io_write_idx,
    double *io_lfo_phase,
    const efx_flanger_params_t *params,
    float *const *audio_channels,
    int32_t active_channels,
    int32_t frame_count
) {
    if (active_channels <= 0 || frame_count <= 0 || ring_capacity_pow2 < 8) {
        return;
    }
    const double fs = params->sample_rate;
    const double two_pi = 2.0 * M_PI;
    const double phase_inc = two_pi * params->rate_hz / fs;
    const double manual_smp = params->manual_ms * 0.001 * fs;
    const double depth_smp = params->depth_ms * 0.001 * fs;
    const double spread = params->stereo_spread_rad;
    const float fb = params->feedback;
    const float dry_gain = 1.0f - 0.5f * params->mix;
    const float wet_gain = 0.5f * params->mix;
    const int32_t mask = ring_capacity_pow2 - 1;

    int32_t w_idx = *io_write_idx & mask;
    double lfo = *io_lfo_phase;

    for (int32_t i = 0; i < frame_count; ++i) {
        for (int32_t ch = 0; ch < active_channels; ++ch) {
            float *__restrict ch_ring = delay_ring + (size_t)ch * (size_t)ring_capacity_pow2;
            double mod01 = 0.5 * (1.0 + sin(lfo + (double)ch * spread));
            double d = fma(depth_smp, mod01, manual_smp);
            float delayed = efx_ring_read_cubic_f32(ch_ring, mask, w_idx, d);

            float x = efx_mod_finite_f32(audio_channels[ch][i]);
            ch_ring[w_idx] = efx_mod_flush_f32(tanhf(fmaf(fb, delayed, x)));
            audio_channels[ch][i] = efx_mod_finite_f32(fmaf(wet_gain, delayed, dry_gain * x));
        }
        w_idx = (w_idx + 1) & mask;
        lfo += phase_inc;
        if (lfo >= two_pi) {
            lfo -= two_pi;
        }
    }

    *io_write_idx = w_idx;
    *io_lfo_phase = lfo;
}

// MARK: - Multi-Stage All-Pass Phaser (True 1-Sample Outer Feedback, Per-Sample Smooth APF, `/ a0` Last)

static inline double efx_clamp_f64(double v, double lo, double hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

void efx_phaser_process_f32(
    efx_biquad_df1_t *ap_states,
    double *feedback_state,
    int32_t max_channels,
    double *io_lfo_phase,
    const efx_phaser_params_t *params,
    float *const *audio_channels,
    int32_t active_channels,
    int32_t frame_count
) {
    int32_t ch_count = active_channels < max_channels ? active_channels : max_channels;
    if (ch_count <= 0 || frame_count <= 0) {
        return;
    }

    int32_t stages = params->stages;
    if (stages < 2) { stages = 2; }
    if (stages > EFX_PHASER_MAX_STAGES) { stages = EFX_PHASER_MAX_STAGES; }

    const double fs = params->sample_rate;
    const double two_pi = 2.0 * M_PI;
    const double phase_inc = two_pi * params->rate_hz / fs;
    const double inv_two_q = 1.0 / (2.0 * (params->q > 0.1 ? params->q : 0.1));
    const double half_depth = 0.5 * params->depth_octaves;
    const double center_hz = params->center_hz;
    const double spread = params->stereo_spread_rad;
    const double fb_gain = params->feedback;
    // Deepest notch cancellation occurs at equal 50/50 dry+allpass sum when Mix == 100%
    const float dry_gain = 1.0f - 0.5f * params->mix;
    const float wet_gain = 0.5f * params->mix;

    double stage_ratios[EFX_PHASER_MAX_STAGES];
    for (int32_t st = 0; st < stages; ++st) {
        stage_ratios[st] = exp2(0.18 * (double)st - 0.09 * (double)(stages - 1));
    }

    double lfo_base = *io_lfo_phase;
    int32_t offset = 0;
    const int32_t micro_span_max = 16;

    while (offset < frame_count) {
        int32_t span = frame_count - offset;
        if (span > micro_span_max) {
            span = micro_span_max;
        }
        const double inv_span = 1.0 / (double)span;

        for (int32_t ch = 0; ch < ch_count; ++ch) {
            float *__restrict buf = audio_channels[ch] + offset;
            efx_biquad_df1_t *__restrict ch_ap = ap_states + (size_t)ch * (size_t)EFX_PHASER_MAX_STAGES;
            double fb_prev = efx_mod_flush_f64(feedback_state[ch]);

            double ph0 = lfo_base + (double)ch * spread;
            double ph1 = ph0 + (double)span * phase_inc;
            double base_f0 = efx_clamp_f64(center_hz * exp2(half_depth * sin(ph0)), 50.0, fs * 0.44);
            double base_f1 = efx_clamp_f64(center_hz * exp2(half_depth * sin(ph1)), 50.0, fs * 0.44);

            double alpha0[EFX_PHASER_MAX_STAGES];
            double d_alpha[EFX_PHASER_MAX_STAGES];
            double cs0[EFX_PHASER_MAX_STAGES];
            double d_cs[EFX_PHASER_MAX_STAGES];

            for (int32_t st = 0; st < stages; ++st) {
                double f_a = efx_clamp_f64(base_f0 * stage_ratios[st], 40.0, fs * 0.46);
                double f_b = efx_clamp_f64(base_f1 * stage_ratios[st], 40.0, fs * 0.46);
                double w_a = two_pi * f_a / fs;
                double w_b = two_pi * f_b / fs;
                double al_a = sin(w_a) * inv_two_q;
                double al_b = sin(w_b) * inv_two_q;
                double c_a = cos(w_a);
                double c_b = cos(w_b);
                alpha0[st] = al_a;
                d_alpha[st] = (al_b - al_a) * inv_span;
                cs0[st] = c_a;
                d_cs[st] = (c_b - c_a) * inv_span;
            }

            // True 1-sample outer feedback recurrence with `/ a0` strictly last at every all-pass stage
            for (int32_t i = 0; i < span; ++i) {
                float dry_x = efx_mod_finite_f32(buf[i]);
                double u = fma(fb_gain, fb_prev, (double)dry_x);
                double t = (double)i;

                for (int32_t st = 0; st < stages; ++st) {
                    double alpha = fma(t, d_alpha[st], alpha0[st]);
                    double cs = fma(t, d_cs[st], cs0[st]);
                    double b0 = 1.0 - alpha; // == a2
                    double b1 = -2.0 * cs;   // == a1
                    double a0 = 1.0 + alpha; // == b2 (> 1.0 always)
                    efx_biquad_df1_t *__restrict s_st = &ch_ap[st];
                    double num = fma(b0, u,
                                 fma(b1, s_st->x1,
                                 fma(a0, s_st->x2,
                                 fma(-b1, s_st->y1, -b0 * s_st->y2))));
                    double y0 = efx_mod_flush_f64(num / a0);
                    s_st->x2 = s_st->x1;
                    s_st->x1 = u;
                    s_st->y2 = s_st->y1;
                    s_st->y1 = y0;
                    u = y0;
                }

                fb_prev = efx_mod_flush_f64(tanh(u));
                buf[i] = efx_mod_finite_f32(fmaf(wet_gain, (float)u, dry_gain * dry_x));
            }

            feedback_state[ch] = fb_prev;
        }

        lfo_base += phase_inc * (double)span;
        while (lfo_base >= two_pi) {
            lfo_base -= two_pi;
        }
        offset += span;
    }

    *io_lfo_phase = lfo_base;
}

// MARK: - Stereo / True Ping-Pong Delay (4-Point Cubic + Doubly-Stochastic Asymmetric Crossfeed)

void efx_stereo_delay_f32(
    float *delay_ring,
    int32_t ring_capacity_pow2,
    int32_t *io_write_idx,
    double *io_smooth_l,
    double *io_smooth_r,
    const efx_delay_params_t *params,
    float *const *audio_channels,
    float *wet_planar,
    int32_t wet_channel_stride,
    int32_t active_channels,
    int32_t frame_count
) {
    if (active_channels <= 0 || frame_count <= 0 || ring_capacity_pow2 < 16) {
        return;
    }
    const double fs = params->sample_rate;
    const double target_l = params->time_l_ms * 0.001 * fs;
    const double target_r = params->time_r_ms * 0.001 * fs;
    const double slew_samples = (0.006 * fs) > 32.0 ? (0.006 * fs) : 32.0;
    const double slew = 1.0 - exp(-1.0 / slew_samples);
    const float fb = params->feedback;
    const float cross = params->crossfeed;
    const int32_t mask = ring_capacity_pow2 - 1;

    int32_t w_idx = *io_write_idx & mask;
    double sm_l = *io_smooth_l;
    double sm_r = *io_smooth_r;

    for (int32_t i = 0; i < frame_count; ++i) {
        sm_l += slew * (target_l - sm_l);
        sm_r += slew * (target_r - sm_r);
        if (fabs(target_l - sm_l) < 1.0e-4) { sm_l = target_l; }
        if (fabs(target_r - sm_r) < 1.0e-4) { sm_r = target_r; }

        int32_t ch = 0;
        // Process stereo channel pairs `(ch, ch + 1)` with true asymmetric Ping-Pong routing
        for (; ch + 1 < active_channels; ch += 2) {
            float *__restrict ring_l = delay_ring + (size_t)ch * (size_t)ring_capacity_pow2;
            float *__restrict ring_r = delay_ring + (size_t)(ch + 1) * (size_t)ring_capacity_pow2;

            float tap_l = efx_ring_read_cubic_f32(ring_l, mask, w_idx, sm_l);
            float tap_r = efx_ring_read_cubic_f32(ring_r, mask, w_idx, sm_r);

            float x_l = efx_mod_finite_f32(audio_channels[ch][i]);
            float x_r = efx_mod_finite_f32(audio_channels[ch + 1][i]);

            float in_l = fmaf(0.5f * cross, x_r - x_l, x_l); // (1 - 0.5*c)*xL + 0.5*c*xR
            float in_r = (1.0f - cross) * x_r;
            float fb_l = fmaf(cross, tap_r - tap_l, tap_l);  // (1 - c)*tapL + c*tapR
            float fb_r = fmaf(cross, tap_l - tap_r, tap_r);  // c*tapL + (1 - c)*tapR

            ring_l[w_idx] = efx_mod_flush_f32(tanhf(fmaf(fb, fb_l, in_l)));
            ring_r[w_idx] = efx_mod_flush_f32(tanhf(fmaf(fb, fb_r, in_r)));

            wet_planar[(size_t)ch * (size_t)wet_channel_stride + (size_t)i] = efx_mod_finite_f32(tap_l);
            wet_planar[(size_t)(ch + 1) * (size_t)wet_channel_stride + (size_t)i] = efx_mod_finite_f32(tap_r);
        }

        // Trailing odd mono/center channel (or 1ch mono bus)
        if (ch < active_channels) {
            float *__restrict ring_m = delay_ring + (size_t)ch * (size_t)ring_capacity_pow2;
            float tap_m = efx_ring_read_cubic_f32(ring_m, mask, w_idx, sm_l);
            float x_m = efx_mod_finite_f32(audio_channels[ch][i]);
            ring_m[w_idx] = efx_mod_flush_f32(tanhf(fmaf(fb, tap_m, x_m)));
            wet_planar[(size_t)ch * (size_t)wet_channel_stride + (size_t)i] = efx_mod_finite_f32(tap_m);
        }

        w_idx = (w_idx + 1) & mask;
    }

    *io_write_idx = w_idx;
    *io_smooth_l = sm_l;
    *io_smooth_r = sm_r;
}

// MARK: - Moorer-Schroeder Concert Hall Reverb (True Unity All-Pass, SR-Invariant Damping, Slewed Size)

void efx_reverb_state_reset(efx_reverb_state_t *state) {
    memset(state, 0, sizeof(efx_reverb_state_t));
}

void efx_reverb_tank_f32(
    efx_reverb_state_t *state,
    float *pre_delay_ring,
    int32_t pre_delay_cap_pow2,
    float *comb_rings,
    int32_t comb_cap_pow2,
    float *ap_rings,
    int32_t ap_cap_pow2,
    const efx_reverb_params_t *params,
    float *const *audio_channels,
    float *wet_planar,
    int32_t wet_channel_stride,
    int32_t active_channels,
    int32_t frame_count
) {
    if (active_channels <= 0 || frame_count <= 0 ||
        pre_delay_cap_pow2 < 8 || comb_cap_pow2 < 64 || ap_cap_pow2 < 32) {
        return;
    }

    if (!state->lengths_initialized) {
        for (int32_t k = 0; k < EFX_REVERB_TOTAL_COMBS; ++k) {
            state->smooth_comb_lengths[k] = params->target_comb_lengths[k];
        }
        for (int32_t k = 0; k < EFX_REVERB_TOTAL_APS; ++k) {
            state->smooth_ap_lengths[k] = params->target_ap_lengths[k];
        }
        state->lengths_initialized = true;
    }

    const int32_t pd_mask = pre_delay_cap_pow2 - 1;
    const int32_t comb_mask = comb_cap_pow2 - 1;
    const int32_t ap_mask = ap_cap_pow2 - 1;

    int32_t pd_delay = params->pre_delay_samples;
    if (pd_delay < 1) { pd_delay = 1; }
    if (pd_delay > pd_mask - 2) { pd_delay = pd_mask - 2; }

    const float damp_p = params->damp_pole;
    const float one_minus_damp = 1.0f - damp_p;
    const float ap_gain = params->diffusion;
    const float input_atten = 0.125f; // 1 / 8 parallel comb normalization

    const float slew_samples = (float)(0.018 * params->sample_rate);
    const float size_slew = 1.0f - expf(-1.0f / (slew_samples > 32.0f ? slew_samples : 32.0f));

    int32_t even_count = (active_channels + 1) / 2;
    int32_t odd_count = active_channels / 2;
    const float inv_even = even_count > 0 ? (1.0f / (float)even_count) : 1.0f;
    const float inv_odd = odd_count > 0 ? (1.0f / (float)odd_count) : 1.0f;

    int32_t pd_w = state->pre_delay_write & pd_mask;
    int32_t comb_w = state->comb_write_idx & comb_mask;
    int32_t ap_w = state->ap_write_idx & ap_mask;

    float *__restrict pd_line0 = pre_delay_ring;
    float *__restrict pd_line1 = pre_delay_ring + (size_t)pre_delay_cap_pow2;

    for (int32_t i = 0; i < frame_count; ++i) {
        // Smoothly slew fractional delay taps during Hall Size changes; snap to exact integer at rest.
        for (int32_t k = 0; k < EFX_REVERB_TOTAL_COMBS; ++k) {
            float tgt = params->target_comb_lengths[k];
            float cur = state->smooth_comb_lengths[k];
            if (cur != tgt) {
                cur += size_slew * (tgt - cur);
                if (fabsf(tgt - cur) < 1.0e-3f) { cur = tgt; }
                state->smooth_comb_lengths[k] = cur;
            }
        }
        for (int32_t k = 0; k < EFX_REVERB_TOTAL_APS; ++k) {
            float tgt = params->target_ap_lengths[k];
            float cur = state->smooth_ap_lengths[k];
            if (cur != tgt) {
                cur += size_slew * (tgt - cur);
                if (fabsf(tgt - cur) < 1.0e-3f) { cur = tgt; }
                state->smooth_ap_lengths[k] = cur;
            }
        }

        // Stereo-preserving hall feed (75% ipsilateral + 25% contralateral cross-reflection)
        float sum_e = 0.0f;
        float sum_o = 0.0f;
        for (int32_t ch = 0; ch < active_channels; ++ch) {
            float s = efx_mod_finite_f32(audio_channels[ch][i]);
            if ((ch & 1) == 0) {
                sum_e += s;
            } else {
                sum_o += s;
            }
        }
        float in_e = sum_e * inv_even;
        float in_o = (odd_count > 0) ? (sum_o * inv_odd) : in_e;

        pd_line0[pd_w] = efx_mod_flush_f32((0.75f * in_e + 0.25f * in_o) * input_atten);
        pd_line1[pd_w] = efx_mod_flush_f32((0.75f * in_o + 0.25f * in_e) * input_atten);

        int32_t pd_r = (pd_w - pd_delay) & pd_mask;
        float tank0 = pd_line0[pd_r];
        float tank1 = pd_line1[pd_r];
        pd_w = (pd_w + 1) & pd_mask;

        float out0 = 0.0f;
        float out1 = 0.0f;

        // 8 parallel damped feedback comb filters per stereo side (mutually prime odd lengths)
        for (int32_t c = 0; c < EFX_REVERB_COMBS_PER_SIDE; ++c) {
            int32_t idx0 = c;
            float *__restrict ring0 = comb_rings + (size_t)idx0 * (size_t)comb_cap_pow2;
            float y0 = efx_ring_read_cubic_f32(ring0, comb_mask, comb_w, (double)state->smooth_comb_lengths[idx0]);
            float fs0 = efx_mod_flush_f32(fmaf(y0, one_minus_damp, state->comb_filter_store[idx0] * damp_p));
            state->comb_filter_store[idx0] = fs0;
            ring0[comb_w] = efx_mod_flush_f32(fmaf(fs0, params->comb_feedback[idx0], tank0));
            out0 += y0;

            int32_t idx1 = EFX_REVERB_COMBS_PER_SIDE + c;
            float *__restrict ring1 = comb_rings + (size_t)idx1 * (size_t)comb_cap_pow2;
            float y1 = efx_ring_read_cubic_f32(ring1, comb_mask, comb_w, (double)state->smooth_comb_lengths[idx1]);
            float fs1 = efx_mod_flush_f32(fmaf(y1, one_minus_damp, state->comb_filter_store[idx1] * damp_p));
            state->comb_filter_store[idx1] = fs1;
            ring1[comb_w] = efx_mod_flush_f32(fmaf(fs1, params->comb_feedback[idx1], tank1));
            out1 += y1;
        }
        comb_w = (comb_w + 1) & comb_mask;

        // 4 series true Schroeder unity-gain all-pass diffusers per stereo side:
        // H(z) = (-g + z^-M) / (1 - g * z^-M), |H(e^jw)| === 1.0 across all frequencies and all g!
        for (int32_t a = 0; a < EFX_REVERB_APS_PER_SIDE; ++a) {
            int32_t idx0 = a;
            float *__restrict ap0 = ap_rings + (size_t)idx0 * (size_t)ap_cap_pow2;
            float buf0 = efx_ring_read_cubic_f32(ap0, ap_mask, ap_w, (double)state->smooth_ap_lengths[idx0]);
            float w_in0 = efx_mod_flush_f32(fmaf(ap_gain, buf0, out0));
            out0 = fmaf(-ap_gain, w_in0, buf0);
            ap0[ap_w] = w_in0;

            int32_t idx1 = EFX_REVERB_APS_PER_SIDE + a;
            float *__restrict ap1 = ap_rings + (size_t)idx1 * (size_t)ap_cap_pow2;
            float buf1 = efx_ring_read_cubic_f32(ap1, ap_mask, ap_w, (double)state->smooth_ap_lengths[idx1]);
            float w_in1 = efx_mod_flush_f32(fmaf(ap_gain, buf1, out1));
            out1 = fmaf(-ap_gain, w_in1, buf1);
            ap1[ap_w] = w_in1;
        }
        ap_w = (ap_w + 1) & ap_mask;

        out0 = efx_mod_finite_f32(out0);
        out1 = efx_mod_finite_f32(out1);
        for (int32_t ch = 0; ch < active_channels; ++ch) {
            wet_planar[(size_t)ch * (size_t)wet_channel_stride + (size_t)i] = ((ch & 1) == 0) ? out0 : out1;
        }
    }

    state->pre_delay_write = pd_w;
    state->comb_write_idx = comb_w;
    state->ap_write_idx = ap_w;
}
