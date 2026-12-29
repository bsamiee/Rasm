#pragma once

#include "data/parameters/vectors.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum shading_figure : uint32_t { shading_figure_box, shading_figure_disc, shading_figure_cross, shading_figure_ring } shading_figure;

typedef enum shading_distortion_case : uint32_t {
    shading_distortion_case_distorted,
    shading_distortion_case_undistorted,
    shading_distortion_case_round_trip,
    shading_distortion_case_inverse_round_trip
} shading_distortion_case;

typedef enum shading_projection_case : uint32_t { shading_projection_case_traced, shading_projection_case_placed } shading_projection_case;

typedef enum shading_sample_case : uint32_t { shading_sample_case_straight, shading_sample_case_associated } shading_sample_case;

typedef enum shading_association_case : uint32_t { shading_association_case_unpremultiplied, shading_association_case_premultiplied, shading_association_case_associated } shading_association_case;

typedef enum shading_hash_case : uint32_t {
    shading_hash_case_three_words,
    shading_hash_case_four_words,
    shading_hash_case_plane,
    shading_hash_case_volume,
    shading_hash_case_four_axes
} shading_hash_case;

typedef enum shading_spectral_case : uint32_t { shading_spectral_case_indices, shading_spectral_case_colored, shading_spectral_case_neutral } shading_spectral_case;

typedef struct shading_figure_input {
    float extent;
    float band;
    shading_figure kind;
} shading_figure_input;

typedef struct shading_sample_input {
    packed_float2 point;
    shading_texture_filter sampling;
    shading_texture_wrap wrap;
    int32_t reach;
} shading_sample_input;

typedef struct shading_mix_input {
    packed_float4 from;
    packed_float4 to;
    float amount;
} shading_mix_input;

typedef struct shading_noise_input {
    field_noise noise;
    packed_float4 point;
    float footprint;
} shading_noise_input;

typedef struct shading_segment_input {
    float extinction;
    float slope;
    float length;
    uint32_t samples;
} shading_segment_input;

typedef struct shading_slab_input {
    float asymmetry;
    float thickness;
    float cosine;
} shading_slab_input;

typedef struct shading_lamp_input {
    shading_lamp lamp;
    shading_fluorescence body;
    packed_float3 radiance;
} shading_lamp_input;

typedef struct shading_shown_input {
    shading_lamp_colors light;
    float bands[shading_spectral_bands];
} shading_shown_input;

static_assert(sizeof(shading_figure_input) == 12 && alignof(shading_figure_input) == 4);
static_assert(sizeof(shading_sample_input) == 20 && alignof(shading_sample_input) == 4);
static_assert(sizeof(shading_mix_input) == 36 && alignof(shading_mix_input) == 4);
static_assert(sizeof(shading_noise_input) == 216 && alignof(shading_noise_input) == 4);
static_assert(sizeof(shading_segment_input) == 16 && sizeof(shading_slab_input) == 12);
static_assert(sizeof(shading_lamp_input) == 116 && sizeof(shading_shown_input) == 116);
