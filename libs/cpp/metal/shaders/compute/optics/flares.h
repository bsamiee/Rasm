#pragma once

#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/iris.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/projections.h"
#include "metal/shaders/shared/shader_types.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Anchor_parameters {
    rasm_metal_camera_parameters camera;
    packed_float4 target;
    packed_float2 position;
    uint32_t projected;
} Anchor_parameters;

typedef struct Flare_layer {
    Anchor_parameters anchor;
    rasm_metal_noise_source_parameters streaks;
    rasm_metal_iris_parameters iris;
    rasm_metal_seed_parameters field;
    rasm_metal_seed_parameters draws;
    rasm_metal_packed_float3x2 frame;
    float hotspot_gain;
    float hotspot_size;
    float hotspot_band;
    float starburst_gain;
    float starburst_length;
    float starburst_density;
    float starburst_sharpness;
    float shimmer;
    float bar_gain;
    float bar_length;
    float bar_thickness;
    packed_float2 bar_turn;
    float ring_gain;
    float ring_radius;
    float ring_width;
    float ring_band;
    float ring_magnification;
    float ghost_gain;
    float ghost_size;
    float ghost_first;
    float ghost_last;
    float ghost_variation;
    float ghost_softness;
    int32_t ghost_count;
    float fringe;
} Flare_layer;

typedef struct Flare_occlusion {
    Anchor_parameters anchor;
    float radius;
} Flare_occlusion;

typedef struct Ray_occlusion {
    Anchor_parameters anchor;
} Ray_occlusion;

typedef struct Ray_march {
    Anchor_parameters anchor;
    rasm_metal_seed_parameters seed;
    float reach;
    float jitter;
    float gain;
} Ray_march;
