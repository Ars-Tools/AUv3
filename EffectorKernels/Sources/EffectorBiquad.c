//
//  EffectorBiquad.c
//  AUv3.EffectorKernels — C11 Biquad Cascades (`/ a0` Strictly Last), Gain Ramp, & Soft-Knee RMS Compressor
//

#include "EffectorKernels.h"
#include <math.h>
#include <string.h>

#if defined(__clang__)
#pragma clang optimize on
#endif

static inline float efx_finite_f32(float x) {
    uint32_t bits;
    memcpy(&bits, &x, sizeof(bits));
    uint32_t abs_bits = bits & 0x7FFFFFFFu;
    if (__builtin_expect(abs_bits >= 0x7F800000u || abs_bits < 0x00800000u, 0)) {
        return 0.0f;
    }
    return x;
}

static inline float efx_flush_state_f32(float x) {
    uint32_t bits;
    memcpy(&bits, &x, sizeof(bits));
    uint32_t abs_bits = bits & 0x7FFFFFFFu;
    if (__builtin_expect(abs_bits >= 0x7F800000u || abs_bits < 0x1E3CE508u, 0)) {
        return 0.0f; // flush NaN/Inf and |x| < 1e-20f
    }
    return x;
}

static inline double efx_flush_state_f64(double x) {
    uint64_t bits;
    memcpy(&bits, &x, sizeof(bits));
    uint64_t abs_bits = bits & 0x7FFFFFFFFFFFFFFFULL;
    if (__builtin_expect(abs_bits >= 0x7FF0000000000000ULL || abs_bits < 0x3970000000000000ULL, 0)) {
        return 0.0; // flush NaN/Inf and |x| < ~1.4e-32
    }
    return x;
}

static inline double efx_biquad_step_df1(
    efx_biquad_df1_t *__restrict st,
    const efx_biquad_coeff_t *__restrict c,
    double x0
) {
    // Policy: NEVER pre-divide by `1.0 / a0`. Divide by `a0` strictly LAST.
    double num = fma(c->b0, x0,
                 fma(c->b1, st->x1,
                 fma(c->b2, st->x2,
                 fma(-c->a1, st->y1, -c->a2 * st->y2))));
    double y0 = efx_flush_state_f64(num / c->a0);
    st->x2 = st->x1;
    st->x1 = x0;
    st->y2 = st->y1;
    st->y1 = y0;
    return y0;
}

void efx_biquad_states_reset(efx_biquad_df1_t *states, int32_t count) {
    if (count > 0) {
        memset(states, 0, (size_t)count * sizeof(efx_biquad_df1_t));
    }
}

void efx_biquad_cascade_process_f32(
    efx_biquad_df1_t *states,
    int32_t max_channels,
    int32_t stages,
    const efx_biquad_coeff_t *coeffs,
    float *const *channels,
    int32_t active_channels,
    int32_t frame_count,
    float *io_current_gain,
    float target_gain,
    int32_t *io_ramp_remaining
) {
    int32_t ch_count = active_channels < max_channels ? active_channels : max_channels;
    if (ch_count <= 0 || stages <= 0 || frame_count <= 0) {
        return;
    }

    float cur_gain = *io_current_gain;
    int32_t rem = *io_ramp_remaining;
    int32_t ramp_len = (rem > 0) ? (rem < frame_count ? rem : frame_count) : 0;
    float slope = (rem > 0) ? ((target_gain - cur_gain) / (float)rem) : 0.0f;

    for (int32_t ch = 0; ch < ch_count; ++ch) {
        float *__restrict buf = channels[ch];
        efx_biquad_df1_t *__restrict ch_states = states + (size_t)ch * (size_t)stages;

        for (int32_t i = 0; i < frame_count; ++i) {
            double sample = (double)efx_finite_f32(buf[i]);
            for (int32_t s = 0; s < stages; ++s) {
                sample = efx_biquad_step_df1(&ch_states[s], &coeffs[s], sample);
            }
            float out = (float)sample;
            if (i < ramp_len) {
                out *= fmaf((float)i, slope, cur_gain);
            } else if (target_gain != 1.0f) {
                out *= target_gain;
            }
            buf[i] = efx_finite_f32(out);
        }
    }

    if (rem > 0) {
        rem -= ramp_len;
        cur_gain = (rem == 0) ? target_gain : fmaf((float)ramp_len, slope, cur_gain);
        *io_current_gain = cur_gain;
        *io_ramp_remaining = rem;
    } else {
        *io_current_gain = target_gain;
    }
}

void efx_biquad_crossfade_process_f32(
    efx_biquad_df1_t *active_states,
    efx_biquad_df1_t *next_states,
    int32_t max_channels,
    int32_t stages,
    const efx_biquad_coeff_t *active_coeffs,
    const efx_biquad_coeff_t *next_coeffs,
    float *const *channels,
    int32_t active_channels,
    int32_t frame_count,
    int32_t transition_total,
    int32_t *io_fade_remaining,
    float *io_current_gain,
    float target_gain,
    int32_t *io_ramp_remaining
) {
    int32_t ch_count = active_channels < max_channels ? active_channels : max_channels;
    int32_t fade_rem = *io_fade_remaining;
    if (ch_count <= 0 || stages <= 0 || frame_count <= 0) {
        return;
    }
    if (fade_rem <= 0 || transition_total <= 0) {
        efx_biquad_cascade_process_f32(
            active_states, max_channels, stages, active_coeffs,
            channels, active_channels, frame_count,
            io_current_gain, target_gain, io_ramp_remaining
        );
        return;
    }

    int32_t fade_len = fade_rem < frame_count ? fade_rem : frame_count;
    int32_t fade_offset = transition_total - fade_rem;
    double denom = (transition_total > 1) ? (double)(transition_total - 1) : 1.0;

    float cur_gain = *io_current_gain;
    int32_t rem = *io_ramp_remaining;
    int32_t ramp_len = (rem > 0) ? (rem < frame_count ? rem : frame_count) : 0;
    float slope = (rem > 0) ? ((target_gain - cur_gain) / (float)rem) : 0.0f;

    for (int32_t ch = 0; ch < ch_count; ++ch) {
        float *__restrict buf = channels[ch];
        efx_biquad_df1_t *__restrict st_old = active_states + (size_t)ch * (size_t)stages;
        efx_biquad_df1_t *__restrict st_new = next_states + (size_t)ch * (size_t)stages;

        for (int32_t i = 0; i < frame_count; ++i) {
            double x = (double)efx_finite_f32(buf[i]);
            double y_new = x;
            for (int32_t s = 0; s < stages; ++s) {
                y_new = efx_biquad_step_df1(&st_new[s], &next_coeffs[s], y_new);
            }
            double y;
            if (i < fade_len) {
                double y_old = x;
                for (int32_t s = 0; s < stages; ++s) {
                    y_old = efx_biquad_step_df1(&st_old[s], &active_coeffs[s], y_old);
                }
                double t = (double)(fade_offset + i) / denom;
                double w = t * t * (3.0 - 2.0 * t);
                y = fma(w, y_new - y_old, y_old);
            } else {
                y = y_new;
            }
            float out = (float)y;
            if (i < ramp_len) {
                out *= fmaf((float)i, slope, cur_gain);
            } else if (target_gain != 1.0f) {
                out *= target_gain;
            }
            buf[i] = efx_finite_f32(out);
        }
    }

    fade_rem -= fade_len;
    *io_fade_remaining = fade_rem;
    if (fade_rem == 0) {
        memcpy(
            active_states,
            next_states,
            (size_t)ch_count * (size_t)stages * sizeof(efx_biquad_df1_t)
        );
    }

    if (rem > 0) {
        rem -= ramp_len;
        cur_gain = (rem == 0) ? target_gain : fmaf((float)ramp_len, slope, cur_gain);
        *io_current_gain = cur_gain;
        *io_ramp_remaining = rem;
    } else {
        *io_current_gain = target_gain;
    }
}

void efx_stage_input_filter_process_f32(
    efx_biquad_df1_t *states,
    int32_t max_channels,
    const efx_biquad_coeff_t *dc_coeff,
    const efx_biquad_coeff_t *lfe_coeffs_2,
    bool dc_enabled,
    uint32_t lfe_mask,
    float *const *channels,
    int32_t active_channels,
    int32_t frame_count
) {
    int32_t ch_count = active_channels < max_channels ? active_channels : max_channels;
    if (ch_count <= 0 || frame_count <= 0) {
        return;
    }

    for (int32_t ch = 0; ch < ch_count; ++ch) {
        bool is_lfe = (ch < 32) && ((lfe_mask & (1u << (uint32_t)ch)) != 0u);
        if (!dc_enabled && !is_lfe) {
            continue;
        }
        float *__restrict buf = channels[ch];
        efx_biquad_df1_t *__restrict st = states + (size_t)ch * 3u;

        if (dc_enabled && is_lfe) {
            for (int32_t i = 0; i < frame_count; ++i) {
                double s = (double)efx_finite_f32(buf[i]);
                s = efx_biquad_step_df1(&st[0], dc_coeff, s);
                s = efx_biquad_step_df1(&st[1], &lfe_coeffs_2[0], s);
                s = efx_biquad_step_df1(&st[2], &lfe_coeffs_2[1], s);
                buf[i] = efx_finite_f32((float)s);
            }
        } else if (dc_enabled) {
            for (int32_t i = 0; i < frame_count; ++i) {
                double s = (double)efx_finite_f32(buf[i]);
                s = efx_biquad_step_df1(&st[0], dc_coeff, s);
                buf[i] = efx_finite_f32((float)s);
            }
        } else {
            for (int32_t i = 0; i < frame_count; ++i) {
                double s = (double)efx_finite_f32(buf[i]);
                s = efx_biquad_step_df1(&st[1], &lfe_coeffs_2[0], s);
                s = efx_biquad_step_df1(&st[2], &lfe_coeffs_2[1], s);
                buf[i] = efx_finite_f32((float)s);
            }
        }
    }
}

void efx_gain_ramp_f32(
    float *const *channels,
    int32_t active_channels,
    int32_t frame_count,
    float *io_current_gain,
    float target_gain,
    int32_t *io_ramp_remaining
) {
    if (active_channels <= 0 || frame_count <= 0) {
        return;
    }
    float cur = *io_current_gain;
    int32_t rem = *io_ramp_remaining;
    if (rem <= 0 && target_gain == 1.0f) {
        *io_current_gain = 1.0f;
        return;
    }

    int32_t moving = (rem > 0) ? (rem < frame_count ? rem : frame_count) : 0;
    float delta = (rem > 0) ? ((target_gain - cur) / (float)rem) : 0.0f;
    bool finishes = (rem > 0) && (rem == moving);
    int32_t ramp_len = finishes ? (moving - 1) : moving;
    int32_t steady_start = ramp_len;

    for (int32_t ch = 0; ch < active_channels; ++ch) {
        float *__restrict buf = channels[ch];
        for (int32_t i = 0; i < ramp_len; ++i) {
            buf[i] = efx_finite_f32(buf[i] * fmaf((float)(i + 1), delta, cur));
        }
        if (target_gain != 1.0f) {
            for (int32_t i = steady_start; i < frame_count; ++i) {
                buf[i] = efx_finite_f32(buf[i] * target_gain);
            }
        }
    }

    if (rem > 0) {
        rem -= moving;
        *io_current_gain = (rem == 0) ? target_gain : fmaf((float)moving, delta, cur);
        *io_ramp_remaining = rem;
    } else {
        *io_current_gain = target_gain;
    }
}

void efx_wet_dry_mix_f32(
    float *const *dst_channels,
    const float *wet_planar,
    int32_t wet_channel_stride,
    int32_t active_channels,
    int32_t frame_count,
    float dry_gain,
    float wet_gain
) {
    if (active_channels <= 0 || frame_count <= 0) {
        return;
    }
    for (int32_t ch = 0; ch < active_channels; ++ch) {
        float *__restrict dst = dst_channels[ch];
        const float *__restrict wet = wet_planar + (size_t)ch * (size_t)wet_channel_stride;
        for (int32_t i = 0; i < frame_count; ++i) {
            float d = efx_finite_f32(dst[i]);
            float w = efx_finite_f32(wet[i]);
            dst[i] = efx_finite_f32(fmaf(wet_gain, w, dry_gain * d));
        }
    }
}

float efx_block_rms_f32(
    float *const *channels,
    int32_t active_channels,
    int32_t frame_count
) {
    if (active_channels <= 0 || frame_count <= 0) {
        return 0.0f;
    }
    double total_sq = 0.0;
    for (int32_t ch = 0; ch < active_channels; ++ch) {
        const float *__restrict buf = channels[ch];
        double ch_sq = 0.0;
        for (int32_t i = 0; i < frame_count; ++i) {
            float x = efx_finite_f32(buf[i]);
            ch_sq = fma((double)x, (double)x, ch_sq);
        }
        total_sq += ch_sq / (double)frame_count;
    }
    return (float)sqrt(total_sq / (double)active_channels);
}

void efx_compressor_process_f32(
    efx_compressor_state_t *state,
    const efx_compressor_params_t *params,
    float *const *audio_channels,
    const float *const *sidechain_channels,
    int32_t active_channels,
    int32_t frame_count,
    float *out_max_gr_db
) {
    if (active_channels <= 0 || frame_count <= 0) {
        *out_max_gr_db = 0.0f;
        return;
    }

    const float inv_ch = 1.0f / (float)active_channels;
    const float ratio = params->ratio > 1.0f ? params->ratio : 1.0f;
    const float slope = 1.0f - (1.0f / ratio);
    const float knee = params->knee_db > 0.0f ? params->knee_db : 0.0f;
    const float half_knee = 0.5f * knee;
    const float inv_two_knee = (knee > 0.01f) ? (1.0f / (2.0f * knee)) : 0.0f;
    const float thresh = params->threshold_db;

    const float rms_c = params->rms_coeff;
    const float one_minus_rms = 1.0f - rms_c;
    const float att = params->attack_coeff;
    const float one_minus_att = 1.0f - att;
    const float rel = params->release_coeff;
    const float one_minus_rel = 1.0f - rel;
    const float wet_scale = params->mix * params->makeup_linear;
    const float dry_mix = 1.0f - params->mix;
    const float db_to_ln = -0.11512925464970229f; // -ln(10) / 20

    float rms_p = efx_flush_state_f32(state->rms_power);
    float cur_gr = efx_flush_state_f32(state->env_gr_db);
    if (cur_gr < 0.0f) { cur_gr = 0.0f; }
    float max_gr = *out_max_gr_db;

    for (int32_t i = 0; i < frame_count; ++i) {
        // 1. Linked multi-channel power average (antiphase-safe)
        float p_sum = 0.0f;
        for (int32_t ch = 0; ch < active_channels; ++ch) {
            float sc = efx_finite_f32(sidechain_channels[ch][i]);
            p_sum = fmaf(sc, sc, p_sum);
        }
        float inst_p = p_sum * inv_ch;

        // 2. Sample-rate-scaled short RMS power pre-window (prevents zero-crossing bass ripple)
        if (rms_c > 0.0f) {
            rms_p = fmaf(rms_c, rms_p, one_minus_rms * inst_p);
        } else {
            rms_p = inst_p;
        }

        // 3. Log-domain C1-continuous quadratic soft-knee gain computer
        float clamped_p = rms_p > 1.0e-12f ? rms_p : 1.0e-12f;
        float over_db = 10.0f * log10f(clamped_p) - thresh;
        float target_gr;
        if (knee > 0.01f) {
            float u = over_db + half_knee;
            float u_clip = u < 0.0f ? 0.0f : (u > knee ? knee : u);
            float lin_part = (over_db - half_knee) > 0.0f ? (over_db - half_knee) : 0.0f;
            target_gr = slope * fmaf(u_clip * u_clip, inv_two_knee, lin_part);
        } else {
            target_gr = over_db > 0.0f ? (slope * over_db) : 0.0f;
        }

        // 4. Decoupled 1-pole attack/release ballistics
        cur_gr = (target_gr > cur_gr)
            ? fmaf(att, cur_gr, one_minus_att * target_gr)
            : fmaf(rel, cur_gr, one_minus_rel * target_gr);

        if (cur_gr > max_gr) {
            max_gr = cur_gr;
        }

        // 5. Phase-coherent parallel wet/dry gain application
        float lin_gr = expf(cur_gr * db_to_ln);
        float gain = fmaf(wet_scale, lin_gr, dry_mix);
        for (int32_t ch = 0; ch < active_channels; ++ch) {
            float x = efx_finite_f32(audio_channels[ch][i]);
            audio_channels[ch][i] = efx_finite_f32(x * gain);
        }
    }

    state->rms_power = efx_flush_state_f32(rms_p);
    state->env_gr_db = efx_flush_state_f32(cur_gr);
    *out_max_gr_db = max_gr;
}
