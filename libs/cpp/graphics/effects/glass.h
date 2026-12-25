#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../shading/optics.h"
#include "coverage.h"

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_liquid_mass_units = 1U << 9U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct __attribute__((aligned(16))) shader_glass_lighting {
    simd_float2 edge;
    float roughness;
    uint32_t count;
} shader_glass_lighting;

// --- [SURFACES]

typedef struct shader_clear_glass {
    simd_float4 radii;
    shader_glass_lighting lighting;
    simd_float4 transmission;
    metal_optical_material material;
    uint32_t continuous;
    float feather;
    float bend;
    float dispersion;
    float frost;
    float rim;
    float index;
    float specular;
    float dome;
    float rim_pull;
    float rim_depth;
} shader_clear_glass;

typedef struct shader_liquid_lens {
    shader_glass_lighting lighting;
    simd_float4 transmission;
    simd_float2 center;
    simd_float2 band;
    metal_optical_material material;
    uint32_t continuous;
    float radius;
    float thickness;
    float index;
    float dispersion;
    float fresnel;
    float dome;
} shader_liquid_lens;

typedef struct shader_glass_bevel {
    simd_float4 direction;
    simd_float2 strength;
    float radius;
    float width;
} shader_glass_bevel;

typedef struct shader_glass_relief {
    shader_coverage field;
    float depth;
    float smoothness;
    float bearing;
    float index;
    float dispersion;
    uint32_t from_alpha;
} shader_glass_relief;

typedef enum shader_rib_profile : uint32_t { shader_rib_profile_round = 0U, shader_rib_profile_parabolic = 1U, shader_rib_profile_flat = 2U } shader_rib_profile;

typedef struct shader_fluted_glass {
    shader_glass_lighting lighting;
    simd_float2 across;
    simd_float2 contrast;
    simd_float2 reflectance;
    shader_rib_profile profile;
    float pitch;
    float depth;
    float diffusion;
    float phase;
    float rim;
    float index;
    float legibility;
    float opacity;
    float cross_blur;
    float valley;
    float shoulder;
} shader_fluted_glass;

static_assert(sizeof(shader_clear_glass) == 96U && alignof(shader_clear_glass) == 16U);
static_assert(sizeof(shader_liquid_lens) == 80U && alignof(shader_liquid_lens) == 16U);
static_assert(sizeof(shader_glass_bevel) == 32U && alignof(shader_glass_bevel) == 16U);
static_assert(sizeof(shader_glass_relief) == 80U && alignof(shader_glass_relief) == 16U);
static_assert(sizeof(shader_fluted_glass) == 96U && alignof(shader_fluted_glass) == 16U);

// --- [LIQUIDS]

typedef struct shader_organic_glass {
    shader_glass_lighting lighting;
    simd_float2 center;
    float footprint;
    float corner;
    float smoothness;
    float droplet;
    float shadow;
    float refraction;
} shader_organic_glass;

typedef struct shader_liquid_drops {
    shader_glass_lighting lighting;
    shader_varying density;
    simd_float2 phase;
    uint32_t count;
    uint32_t seed;
    float radius;
    float orbit;
    float smoothness;
} shader_liquid_drops;

typedef struct shader_glass_drops {
    shader_scatter drops;
    shader_glass_lighting lighting;
    float depth;
    float index;
    float softness;
    float rim;
} shader_glass_drops;

typedef struct shader_jelly {
    shader_glass_lighting lighting;
    simd_float2 phase;
    float frequency;
    float swell;
    float thickness;
    float squash;
    float absorption;
    float edge;
    float footprint;
    float index;
    float dispersion;
    metal_optical_material material;
} shader_jelly;

typedef struct shader_caustics {
    simd_float4 across;
    simd_float4 down;
    simd_float4 phase;
    simd_float4 distance;
    float focusing;
    float turbulence;
    float dispersion;
    uint32_t seed;
} shader_caustics;

static_assert(sizeof(shader_organic_glass) == 48U && alignof(shader_organic_glass) == 16U);
static_assert(sizeof(shader_liquid_drops) == 112U && alignof(shader_liquid_drops) == 16U);
static_assert(sizeof(shader_glass_drops) == 304U && alignof(shader_glass_drops) == 16U);
static_assert(sizeof(shader_jelly) == 64U && alignof(shader_jelly) == 16U);
static_assert(sizeof(shader_caustics) == 80U && alignof(shader_caustics) == 16U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto rib_mean(const shader_rib_profile profile, const float shoulder) -> float {
    switch (profile) {
    case shader_rib_profile_round:
        return 0.5F;
    case shader_rib_profile_parabolic:
        return 2.0F / 3.0F;
    case shader_rib_profile_flat:
        return 1.0F - 0.5F * shoulder;
    }
}

static inline auto rib_footprint(const float phase, const float footprint, const shader_rib_profile profile, const float shoulder) -> float2 {
    const float span = metal::abs(footprint);
    const auto round = [&] {
        const float angle = M_PI_F * span;
        const float squared = angle * angle;
        const float loss = squared <= 1.0F / 16.0F ? squared * metal::fma(-squared, 1.0F / 120.0F, 1.0F / 6.0F) : 1.0F - metal::sinpi(span) / angle;
        const float window = 1.0F - loss;
        const float ridge = metal::sinpi(phase);
        return float2(M_PI_F * metal::sinpi(2.0F * phase) * window, metal::fma(ridge * ridge, window, 0.5F * loss));
    };
    const auto integrated = [&] {
        const float width = 0.5F * shoulder;
        const auto interval = [&](const float start, const float length) {
            const auto shoulders = [&] {
                const auto edge = [&](const float inset) {
                    const float share = length > 0.0F ? metal::saturate((width - inset) / length) : float(inset < width);
                    const float size = share * length / width;
                    const float middle = metal::saturate(inset / width + 0.5F * size);
                    const float square = size * size;
                    const float height = metal::smoothstep(0.0F, 1.0F, middle) + 0.25F * (1.0F - 2.0F * middle) * square;
                    return share * float2((6.0F * middle * (1.0F - middle) - 0.5F * square) / width, 1.0F - height);
                };
                const float2 rise = edge(start);
                const float2 fall = edge(metal::max(1.0F - start - length, 0.0F));
                return float2(rise.x - fall.x, 1.0F - rise.y - fall.y);
            };
            const float middle = start + 0.5F * length;
            return profile == shader_rib_profile_parabolic ? 4.0F * float2(1.0F - 2.0F * middle, middle * (1.0F - middle) - length * length / 12.0F) : width > 0.0F ? shoulders() : float2(0.0F, 1.0F);
        };
        const float2 filtered = periodic_box_average(phase, span, float2(0.0F, rib_mean(profile, shoulder)), float2(-1.0F, 1.0F), interval);
        return float2(filtered.x, metal::saturate(filtered.y));
    };
    return profile == shader_rib_profile_round ? round() : integrated();
}
#endif
