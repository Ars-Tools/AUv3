//
//  EffectorKernels.h
//  AUv3.EffectorKernels — Pure C11 Real-Time DSP Kernels (Zero Swift Sample Loops, Strict `/ a0` Last)
//

#ifndef AUv3_EFFECTOR_KERNELS_H
#define AUv3_EFFECTOR_KERNELS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// MARK: - Unnormalized Float64 Biquad Primitives (`y0 = (...) / a0` Last)

typedef struct {
    double b0;
    double b1;
    double b2;
    double a0;
    double a1;
    double a2;
} efx_biquad_coeff_t;

typedef struct {
    double x1;
    double x2;
    double y1;
    double y2;
} efx_biquad_df1_t;

void efx_biquad_states_reset(
    efx_biquad_df1_t *_Nonnull states,
    int32_t count
);

/// Active-channel-only `Float64` Direct-Form I biquad cascade with `/ a0` division performed strictly last,
/// plus optional sample-accurate linear output trim ramp (`*io_current_gain`, `*io_ramp_remaining`).
void efx_biquad_cascade_process_f32(
    efx_biquad_df1_t *_Nonnull states,
    int32_t max_channels,
    int32_t stages,
    const efx_biquad_coeff_t *_Nonnull coeffs,
    float *const _Nonnull *_Nonnull channels,
    int32_t active_channels,
    int32_t frame_count,
    float *_Nonnull io_current_gain,
    float target_gain,
    int32_t *_Nonnull io_ramp_remaining
);

/// Dual-cascade Hermite (`3t^2 - 2t^3`) crossfade transition for `MultiChannelBiquadEngine` when `transitionSeconds > 0`.
void efx_biquad_crossfade_process_f32(
    efx_biquad_df1_t *_Nonnull active_states,
    efx_biquad_df1_t *_Nonnull next_states,
    int32_t max_channels,
    int32_t stages,
    const efx_biquad_coeff_t *_Nonnull active_coeffs,
    const efx_biquad_coeff_t *_Nonnull next_coeffs,
    float *const _Nonnull *_Nonnull channels,
    int32_t active_channels,
    int32_t frame_count,
    int32_t transition_total,
    int32_t *_Nonnull io_fade_remaining,
    float *_Nonnull io_current_gain,
    float target_gain,
    int32_t *_Nonnull io_ramp_remaining
);

/// Stage input conditioning filter bank:
/// - Section 0: 2nd-order Butterworth `8 Hz` DC-cut HPF when `dc_enabled` is true.
/// - Sections 1..2: 4th-order Linkwitz–Riley `120 Hz` LPF on channels marked in `lfe_mask`.
/// Processes strictly `0..<active_channels` and skips any channel with neither filter active.
void efx_stage_input_filter_process_f32(
    efx_biquad_df1_t *_Nonnull states,
    int32_t max_channels,
    const efx_biquad_coeff_t *_Nonnull dc_coeff,
    const efx_biquad_coeff_t *_Nonnull lfe_coeffs_2,
    bool dc_enabled,
    uint32_t lfe_mask,
    float *const _Nonnull *_Nonnull channels,
    int32_t active_channels,
    int32_t frame_count
);

// MARK: - Gain Ramp & Wet/Dry Mix Primitives

void efx_gain_ramp_f32(
    float *const _Nonnull *_Nonnull channels,
    int32_t active_channels,
    int32_t frame_count,
    float *_Nonnull io_current_gain,
    float target_gain,
    int32_t *_Nonnull io_ramp_remaining
);

void efx_wet_dry_mix_f32(
    float *const _Nonnull *_Nonnull dst_channels,
    const float *_Nonnull wet_planar,
    int32_t wet_channel_stride,
    int32_t active_channels,
    int32_t frame_count,
    float dry_gain,
    float wet_gain
);

// MARK: - Studio Soft-Knee Compressor Kernel

typedef struct {
    float threshold_db;
    float ratio;
    float knee_db;
    float rms_coeff;
    float attack_coeff;
    float release_coeff;
    float makeup_linear;
    float mix;
    bool hpf_enabled;
} efx_compressor_params_t;

typedef struct {
    float rms_power;
    float env_gr_db;
} efx_compressor_state_t;

float efx_block_rms_f32(
    float *const _Nonnull *_Nonnull channels,
    int32_t active_channels,
    int32_t frame_count
);

void efx_compressor_process_f32(
    efx_compressor_state_t *_Nonnull state,
    const efx_compressor_params_t *_Nonnull params,
    float *const _Nonnull *_Nonnull audio_channels,
    const float *const _Nonnull *_Nonnull sidechain_channels,
    int32_t active_channels,
    int32_t frame_count,
    float *_Nonnull out_max_gr_db
);

// MARK: - Modulation Kernels (`Chorus`, `Flanger`, `Phaser`)

typedef struct {
    double sample_rate;
    double rate_hz;
    double depth_ms;
    double center_delay_ms;
    double stereo_spread_rad;
    float feedback;
    float mix;
} efx_chorus_params_t;

void efx_chorus_delay_f32(
    float *_Nonnull delay_ring,
    int32_t ring_capacity_pow2,
    int32_t *_Nonnull io_write_idx,
    double *_Nonnull io_lfo_phase,
    const efx_chorus_params_t *_Nonnull params,
    float *const _Nonnull *_Nonnull audio_channels,
    float *_Nonnull wet_planar,
    int32_t wet_channel_stride,
    int32_t active_channels,
    int32_t frame_count
);

typedef struct {
    double sample_rate;
    double rate_hz;
    double depth_ms;
    double manual_ms;
    double stereo_spread_rad;
    float feedback;
    float mix;
} efx_flanger_params_t;

void efx_flanger_process_f32(
    float *_Nonnull delay_ring,
    int32_t ring_capacity_pow2,
    int32_t *_Nonnull io_write_idx,
    double *_Nonnull io_lfo_phase,
    const efx_flanger_params_t *_Nonnull params,
    float *const _Nonnull *_Nonnull audio_channels,
    int32_t active_channels,
    int32_t frame_count
);

#define EFX_PHASER_MAX_STAGES 8

typedef struct {
    double sample_rate;
    double rate_hz;
    double depth_octaves;
    double center_hz;
    double q;
    double stereo_spread_rad;
    double feedback;
    int32_t stages;
    float mix;
} efx_phaser_params_t;

void efx_phaser_process_f32(
    efx_biquad_df1_t *_Nonnull ap_states,
    double *_Nonnull feedback_state,
    int32_t max_channels,
    double *_Nonnull io_lfo_phase,
    const efx_phaser_params_t *_Nonnull params,
    float *const _Nonnull *_Nonnull audio_channels,
    int32_t active_channels,
    int32_t frame_count
);

// MARK: - Space Kernels (`StereoDelay`, `Reverb`)

typedef struct {
    double sample_rate;
    double time_l_ms;
    double time_r_ms;
    float feedback;
    float crossfeed;
    float mix;
} efx_delay_params_t;

void efx_stereo_delay_f32(
    float *_Nonnull delay_ring,
    int32_t ring_capacity_pow2,
    int32_t *_Nonnull io_write_idx,
    double *_Nonnull io_smooth_l,
    double *_Nonnull io_smooth_r,
    const efx_delay_params_t *_Nonnull params,
    float *const _Nonnull *_Nonnull audio_channels,
    float *_Nonnull wet_planar,
    int32_t wet_channel_stride,
    int32_t active_channels,
    int32_t frame_count
);

#define EFX_REVERB_COMBS_PER_SIDE 8
#define EFX_REVERB_APS_PER_SIDE   4
#define EFX_REVERB_TOTAL_COMBS    16
#define EFX_REVERB_TOTAL_APS      8

typedef struct {
    double sample_rate;
    int32_t pre_delay_samples;
    float damp_pole;
    float diffusion;
    float mix;
    float target_comb_lengths[EFX_REVERB_TOTAL_COMBS];
    float target_ap_lengths[EFX_REVERB_TOTAL_APS];
    float comb_feedback[EFX_REVERB_TOTAL_COMBS];
} efx_reverb_params_t;

typedef struct {
    int32_t pre_delay_write;
    int32_t comb_write_idx;
    int32_t ap_write_idx;
    bool lengths_initialized;
    float smooth_comb_lengths[EFX_REVERB_TOTAL_COMBS];
    float smooth_ap_lengths[EFX_REVERB_TOTAL_APS];
    float comb_filter_store[EFX_REVERB_TOTAL_COMBS];
} efx_reverb_state_t;

void efx_reverb_state_reset(efx_reverb_state_t *_Nonnull state);

void efx_reverb_tank_f32(
    efx_reverb_state_t *_Nonnull state,
    float *_Nonnull pre_delay_ring,
    int32_t pre_delay_cap_pow2,
    float *_Nonnull comb_rings,
    int32_t comb_cap_pow2,
    float *_Nonnull ap_rings,
    int32_t ap_cap_pow2,
    const efx_reverb_params_t *_Nonnull params,
    float *const _Nonnull *_Nonnull audio_channels,
    float *_Nonnull wet_planar,
    int32_t wet_channel_stride,
    int32_t active_channels,
    int32_t frame_count
);

#ifdef __cplusplus
}
#endif

#endif /* AUv3_EFFECTOR_KERNELS_H */
