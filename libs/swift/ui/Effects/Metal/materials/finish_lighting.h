#pragma once

#include <metal_stdlib>

#include "graphics/effects/lighting.h"
#include "graphics/effects/materials/patterns.h"
#include "graphics/shading/brdf.h"
#include "graphics/shading/color.h"
#include "materials/scattering.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Pattern>
static inline auto analytic_height(const Pattern) -> bool {
    return metal::is_same_v<Pattern, Fabric> || metal::is_same_v<Pattern, Paper>;
}

template <typename Pattern, typename Sample>
static inline auto material_differentials(const Pattern pattern, const Surface_location at, const Surface_material surface, const Sample sampled) -> metal::float2x2 {
    const auto analytic = [&] {
        const float2 derivative = at.differential(surface.height_gradient.xyz);
        return metal::float2x2(derivative, derivative);
    };
    return analytic_height(pattern) ? analytic() : sampled();
}

template <typename Sample>
static inline auto material_differentials(const Metal_flake, const Surface_location at, const Surface_material surface, const Sample sampled) -> metal::float2x2 {
    return metal::float2x2(at.differential(surface.height_gradient.xyz), sampled()[1]);
}

static inline auto layered_material(const float4 source, const float3 color, const float coverage, const float opacity) -> float4 {
    return source.a * metal::mix(float4(source.rgb, 1.0F), premultiply(float4(color, coverage)), opacity);
}

template <typename Pattern>
static inline auto sampled_material(const Pattern pattern, const Material_field field, const Surface_location at, const float4 source) -> Surface_material {
    return pattern(field, at, source);
}

static inline auto sampled_material(const Fabric pattern, const Material_field field, const Surface_location at, const float4) -> Fabric::Yarns { return pattern.evaluate(field, at); }

static inline auto surface_of(const Surface_material sample) -> Surface_material { return sample; }

static inline auto surface_of(const Fabric::Yarns yarns) -> Surface_material { return yarns.surface; }

template <typename Pattern>
static inline auto pattern_color(const Pattern pattern, const Surface_material surface, const Surface_relief relief, const Illuminated_field field, const Surface_location at, const Surface_location)
    -> float3 {
    return finish_color(surface, relief, field, material_orientation(pattern, surface.orientation, surface_axes(at)));
}

template <typename Illuminate>
static inline auto mixture_color(const float2 coverage, const Illuminate illuminate) -> float3 {
    const auto term = [&](const uint i) { return coverage[i] > 0.0F ? coverage[i] * illuminate(i) : float3(0.0F); };
    return safe_div(term(0U) + term(1U), float3(coverage.x + coverage.y));
}

static inline auto pattern_color(
    const Metal_flake pattern, const Surface_material surface, const Surface_relief relief, const Illuminated_field field, const Surface_location at, const Surface_location) -> float3 {
    const float coverage = surface.features.x;
    const float4 particle = unpremultiply(metal::mix(premultiply(pattern.record.dark), premultiply(pattern.record.light), surface.features.z));
    const auto axes = surface_axes(at);
    const float4 binder_color = pattern.record.binder;
    return mixture_color(float2((1.0F - coverage) * binder_color.a, coverage * particle.a), [&](const uint i) {
        const auto binder = [&] {
            auto sample = field.material().built(binder_color, 0.0F, field.finish.roughness);
            sample.metalness = 0.0F;
            return finish_color(sample, {relief.frame, relief.frame[2], relief.coat}, field, chart_moment(sample.orientation, axes));
        };
        const auto flake = [&] {
            const float variance = safe_div(surface.features.w, coverage);
            const float roughness = variance_roughness(pattern.record.flake_roughness, variance);
            const auto sample = field.material().built(particle, surface.height, roughness, surface.features, surface.orientation, surface.anisotropy_weight, 1.0F);
            return finish_color(sample, relief, field, chart_moment(sample.orientation, axes));
        };
        return i == 0U ? binder() : flake();
    });
}

static inline auto pattern_color(
    const Fabric pattern, const Fabric::Yarns yarns, const Surface_relief relief, const Illuminated_field field, const Surface_location at, const Surface_location geometry) -> float3 {
    const metal::array<float4, 2> fibers{pattern.record.warp, pattern.record.weft};
    const auto axes = surface_axes(at);
    return mixture_color(yarns.areas * float2(fibers[0].a, fibers[1].a), [&](const uint i) {
        const float4 color = fibers[i] * float4(float3(yarns.dye[i]), 1.0F);
        const float2 rise = field.finish.relief_strength * at.differential(float3(yarns.slope[int(i)], 0.0F));
        const auto shape = surface_relief(geometry, relief.frame, metal::float2x2(rise, rise));
        const auto fiber = field.material().built(color, yarns.surface.height, yarns.roughness[i]);
        return finish_color(fiber, shape, field, chart_moment(yarns.orientation[int(i)], axes));
    });
}

static inline auto pattern_color(const Thin_film pattern, const Surface_material surface, const Surface_relief, const Illuminated_field field, const Surface_location, const Surface_location)
    -> float3 {
    const shader_finish_film film = field.finish.film;
    return film_color(surface.color.rgb, pattern.record.cosine, {surface.features.x, film.refractive_index, film.substrate_index, film.strength});
}
