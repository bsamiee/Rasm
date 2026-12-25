#pragma once

#include "primitives.h"
#ifdef __METAL_VERSION__
#include "color.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct metal_surface_properties {
    simd_float4 base;
    simd_float4 specular;
    simd_float4 transmission;
    simd_float4 scattering;
    simd_float4 subsurface;
    simd_float4 subsurface_radius;
    simd_float4 coat;
    simd_float4 fuzz;
    simd_float4 emission;
    float metalness;
    float diffuse_roughness;
    float roughness;
    float anisotropy;
    float ior;
    float dispersion;
    float transmission_depth;
    float thickness;
    float coat_roughness;
    float coat_ior;
    float coat_anisotropy;
    float coat_darkening;
    simd_float2 coat_rotation;
    float fuzz_roughness;
    float film_weight;
    float film_thickness;
    float film_ior;
    float opacity;
    uint32_t thin_walled;
} metal_surface_properties;

static_assert(sizeof(metal_surface_properties) == 224U && alignof(metal_surface_properties) == 16U);
static_assert(__builtin_offsetof(metal_surface_properties, metalness) == 144U && __builtin_offsetof(metal_surface_properties, coat_rotation) == 192U);
static_assert(__builtin_offsetof(metal_surface_properties, thin_walled) == 220U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

static inline auto weighted_tint(const float4 first, const float4 second, const float share) -> float4 {
    const float4 mixed = metal::mix(premultiply(first), premultiply(second), share);
    return mixed.a > 0.0F ? unpremultiply(mixed) : metal::mix(first, second, share);
}

static inline auto phase_mixed(const metal_surface_properties first, const metal_surface_properties second, const float share) -> metal_surface_properties {
    const auto tint = [&](const float4 a, const float4 b) { return weighted_tint(a, b, share); };
    const auto blend = [&](const auto a, const auto b) { return metal::mix(a, b, share); };
    const auto slopes = [&](const float a, const float b) {
        const float2 squared = float2(a, b) * float2(a, b);
        return metal::sqrt(metal::sqrt(metal::mix(squared.x * squared.x, squared.y * squared.y, share)));
    };
    const auto within = [&](const float a, const float b, const float weight_a, const float weight_b) {
        const float2 weights = float2((1.0F - share) * weight_a, share * weight_b);
        return safe_div(metal::dot(weights, float2(a, b)), weights.x + weights.y, metal::mix(a, b, share));
    };
    return {
        .base = tint(first.base, second.base),
        .specular = tint(first.specular, second.specular),
        .transmission = tint(first.transmission, second.transmission),
        .scattering = blend(first.scattering, second.scattering),
        .subsurface = tint(first.subsurface, second.subsurface),
        .subsurface_radius = blend(first.subsurface_radius, second.subsurface_radius),
        .coat = tint(first.coat, second.coat),
        .fuzz = tint(first.fuzz, second.fuzz),
        .emission = tint(first.emission, second.emission),
        .metalness = blend(first.metalness, second.metalness),
        .diffuse_roughness = blend(first.diffuse_roughness, second.diffuse_roughness),
        .roughness = slopes(first.roughness, second.roughness),
        .anisotropy = blend(first.anisotropy, second.anisotropy),
        .ior = blend(first.ior, second.ior),
        .dispersion = within(first.dispersion, second.dispersion, first.transmission.a, second.transmission.a),
        .transmission_depth = within(first.transmission_depth, second.transmission_depth, first.transmission.a, second.transmission.a),
        .thickness = blend(first.thickness, second.thickness),
        .coat_roughness = within(first.coat_roughness, second.coat_roughness, first.coat.a, second.coat.a),
        .coat_ior = within(first.coat_ior, second.coat_ior, first.coat.a, second.coat.a),
        .coat_anisotropy = within(first.coat_anisotropy, second.coat_anisotropy, first.coat.a, second.coat.a),
        .coat_darkening = within(first.coat_darkening, second.coat_darkening, first.coat.a, second.coat.a),
        .coat_rotation = blend(first.coat_rotation, second.coat_rotation),
        .fuzz_roughness = within(first.fuzz_roughness, second.fuzz_roughness, first.fuzz.a, second.fuzz.a),
        .film_weight = blend(first.film_weight, second.film_weight),
        .film_thickness = within(first.film_thickness, second.film_thickness, first.film_weight, second.film_weight),
        .film_ior = within(first.film_ior, second.film_ior, first.film_weight, second.film_weight),
        .opacity = blend(first.opacity, second.opacity),
        .thin_walled = share < 0.5F ? first.thin_walled : second.thin_walled,
    };
}

#endif
