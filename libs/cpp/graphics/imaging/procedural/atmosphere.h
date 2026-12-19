#pragma once

#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "../../shading/primitives.h"
#include "../../shading/projections.h"
#include "../../shading/stars.h"
#include "../../shading/varying.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Fog_layer {
    metal_varying_parameters density;
    metal_projection_parameters lens;
    metal_noise_source_parameters noise;
    metal_packed_float3x2 frame;
    metal_seed_parameters seed;
    float start;
    float extinction;
    float cutoff;
    float variation;
    float falloff;
    packed_float3 up;
    packed_float3 sun;
    float glow;
    float forward;
} Fog_layer;

typedef struct Starfield_layer {
    metal_star_parameters stars;
    metal_noise_source_parameters nebula;
    metal_packed_float3x2 frame;
    metal_packed_float3x2 within;
    uint32_t star_colors;
    float nebula_density;
    float nebula_gain;
    float dust;
    float dimming;
    float jitter;
    metal_noise_source_parameters dust_noise;
    metal_table_texture nebula_mask;
    metal_table_texture dust_mask;
    packed_float2 dust_band;
    packed_float3 extinction;
    float nebula_power;
    float nebula_alignment;
    float dust_alignment;
    packed_float2 variation;
    float spike_rotation;
    float spike_width;
} Starfield_layer;

static_assert(sizeof(Fog_layer) == 296U && alignof(Fog_layer) == 8U);
static_assert(__builtin_offsetof(Fog_layer, density) == 0U && __builtin_offsetof(Fog_layer, lens) == 16U);
static_assert(__builtin_offsetof(Fog_layer, variation) == 256U && __builtin_offsetof(Fog_layer, falloff) == 260U);
static_assert(sizeof(Starfield_layer) == 496U && alignof(Starfield_layer) == 8U);

#ifdef __METAL_VERSION__

#include "../../shading/fields.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto fog_path(const Fog_layer fog, const Ray sight, const float distance) -> float {
    const float length = distance - fog.start;
    const float slope = fog.falloff * metal::dot(float3(fog.up), sight.direction);
    const auto integrated = [&] {
        const float slope_magnitude = metal::abs(slope);
        const float change = slope_magnitude > 0.0F ? slope_magnitude * length : 0.0F;
        const float area = change < metal::sqrt(FLT_EPSILON) ? length * (1.0F - 0.5F * change) : optical_coverage(change) / slope_magnitude;
        const float lowest = fog.falloff * metal::dot(float3(fog.up), sight.origin) + slope * (slope < 0.0F ? distance : fog.start);
        return fog.extinction * metal::precise::exp(-lowest) * area;
    };
    return metal::isinf(length) && slope <= 0.0F ? INFINITY : integrated();
}

static inline auto fog_light(const Fog_layer fog, const float3 direction) -> float {
    const float cosine = metal::clamp(metal::dot(direction, float3(fog.sun)), -1.0F, 1.0F);
    const float asymmetry = metal::abs(fog.forward);
    const float margin = 1.0F - asymmetry;
    const float axis = margin * margin + 2.0F * asymmetry * (1.0F - metal::copysign(1.0F, fog.forward) * cosine);
    return 1.0F + fog.glow * margin * (1.0F + asymmetry) / (axis * metal::sqrt(axis));
}
#endif
