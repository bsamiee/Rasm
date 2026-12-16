#pragma once

#include "../../shading/aperture.h"
#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"
#include "../../shading/projections.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Anchor_parameters {
    metal_camera_parameters camera;
    packed_float4 target;
    packed_float2 position;
    uint32_t projected;
} Anchor_parameters;

typedef struct Flare_ramp {
    uint32_t first;
    uint32_t count;
    float offset;
} Flare_ramp;

typedef struct Flare_spectra {
    Flare_ramp hotspot;
    Flare_ramp starburst;
    Flare_ramp bar;
    Flare_ramp ring;
    Flare_ramp ghosts;
} Flare_spectra;

typedef struct Flare_layer {
    Anchor_parameters anchor;
    metal_noise_source_parameters streaks;
    metal_iris_parameters iris;
    metal_seed_parameters field;
    metal_seed_parameters draws;
    metal_packed_float3x2 frame;
    Flare_spectra spectra;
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
    metal_seed_parameters seed;
    float reach;
    float jitter;
    float gain;
} Ray_march;

static_assert(sizeof(Anchor_parameters) == 180U && alignof(Anchor_parameters) == 4U);
static_assert(sizeof(Flare_ramp) == 12U && alignof(Flare_ramp) == 4U);
static_assert(sizeof(Flare_spectra) == 60U && alignof(Flare_spectra) == 4U);
static_assert(sizeof(Flare_layer) == 520U && alignof(Flare_layer) == 4U);
static_assert(sizeof(Flare_occlusion) == 184U && alignof(Flare_occlusion) == 4U);
static_assert(sizeof(Ray_occlusion) == 180U && alignof(Ray_occlusion) == 4U);
static_assert(sizeof(Ray_march) == 204U && alignof(Ray_march) == 4U);
static_assert(__builtin_offsetof(Anchor_parameters, target) == 152U && __builtin_offsetof(Anchor_parameters, projected) == 176U);
static_assert(__builtin_offsetof(Flare_layer, iris) == 284U && __builtin_offsetof(Flare_layer, spectra) == 356U);
static_assert(__builtin_offsetof(Flare_layer, hotspot_gain) == 416U && __builtin_offsetof(Flare_layer, fringe) == 516U);
static_assert(__builtin_offsetof(Ray_march, reach) == 192U && __builtin_offsetof(Ray_march, gain) == 200U);
