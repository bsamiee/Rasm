#pragma once

#include <metal_stdlib>

#include "graphics/effects/lighting.h"
#include "graphics/effects/materials/patterns.h"
#include "graphics/shading/color.h"
#include "materials/scattering.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Pattern>
static inline auto analytic_height(const Pattern) -> bool {
    return metal::is_same_v<Pattern, Fabric> || metal::is_same_v<Pattern, Paper> || metal::is_same_v<Pattern, Metal_flake>;
}

template <typename Pattern, typename Sample>
static inline auto material_differentials(const Pattern pattern, const Surface_location at, const Surface_material surface, const Sample sampled) -> metal::float2x2 {
    const auto analytic = [&] {
        const float2 derivative = at.differential(surface.height_gradient);
        return metal::float2x2(derivative, metal::is_same_v<Pattern, Metal_flake> ? sampled()[1] : derivative);
    };
    return analytic_height(pattern) ? analytic() : sampled();
}

static inline auto layered_material(const float4 source, const float3 color, const float coverage, const float opacity) -> float4 {
    return source.a * metal::mix(float4(source.rgb, 1.0F), premultiply(float4(color, coverage)), opacity);
}

template <typename Pattern>
static inline auto sampled_material(const Pattern pattern, const Material_field field, const Surface_location at, const float4 source) -> Surface_material {
    return pattern(field, at, source);
}

static inline auto sampled_material(const Fabric pattern, const Material_field field, const Surface_location at, const float4) -> Fabric::Yarns { return pattern.evaluate(field, at); }

static inline auto sampled_material(const Ceramic pattern, const Material_field field, const Surface_location at, const float4) -> Ceramic::Layers { return pattern.sampled(field, at); }

static inline auto surface_of(const Surface_material sample) -> Surface_material { return sample; }

template <typename Sample>
static inline auto surface_of(const Sample sample) -> Surface_material {
    return sample.surface;
}

template <typename First, typename Second>
static inline auto mixture_color(const float2 coverage, const First first, const Second second) -> float3 {
    const auto term = [](const float share, const auto illuminate) { return share > 0.0F ? share * illuminate() : float3(0.0F); };
    return safe_div(term(coverage.x, first) + term(coverage.y, second), float3(coverage.x + coverage.y));
}

template <typename Pattern>
static inline auto pattern_color(const Pattern pattern, const Surface_material surface, const Surface_relief relief, const Illuminated_field field, const Surface_location at, const Surface_location)
    -> float3 {
    return finish_color(surface, relief, field, material_orientation(pattern, surface.surface.anisotropy, surface_chart(at)));
}

static inline auto pattern_color(
    const Metal_flake pattern, const Surface_material surface, const Surface_relief relief, const Illuminated_field field, const Surface_location at, const Surface_location) -> float3 {
    const float coverage = surface.features.x;
    const float4 particle = unpremultiply(metal::mix(premultiply(pattern.record.dark), premultiply(pattern.record.light), surface.features.z));
    const auto axes = surface_chart(at);
    const float4 binder_color = pattern.record.binder;
    const auto binder = [&] {
        const auto sample = field.material().built(binder_color, 0.0F, field.finish.surface.roughness).alloyed(0.0F);
        return finish_color(sample, {relief.frame, relief.frame[2], relief.coat}, field, chart_moment(sample.surface.anisotropy, axes));
    };
    const auto flake = [&] {
        const float roughness = variance_roughness(pattern.record.flake_roughness, safe_div(surface.features.w, coverage));
        const auto sample = field.material().built(particle, surface.heights.x, roughness).marked(surface.features).oriented(surface.orientation).conducting(1.0F);
        return finish_color(sample, relief, field, chart_moment(sample.surface.anisotropy, axes));
    };
    return mixture_color(float2((1.0F - coverage) * binder_color.a, coverage * particle.a), binder, flake);
}

static inline auto pattern_color(const Ceramic, const Ceramic::Layers layers, const Surface_relief relief, const Illuminated_field field, const Surface_location, const Surface_location) -> float3 {
    const float applied = metal::saturate(field.finish.surface.coat.a);
    const float4 glaze = applied * layers.glazed;
    const float4 exposed = layers.exposed + (1.0F - applied) * layers.glazed;
    const auto shade = [&](const float4 pigment, const float covered) {
        auto material = layers.surface;
        material.surface.base.rgb = unpremultiply(pigment).rgb;
        material.surface.coat.a = covered;
        return finish_color(material, relief, field, float2(0.0F));
    };
    return mixture_color(float2(exposed.a, glaze.a), [&] { return shade(exposed, 0.0F); }, [&] { return shade(glaze, 1.0F); });
}

static inline auto pattern_color(
    const Fabric pattern, const Fabric::Yarns yarns, const Surface_relief relief, const Illuminated_field field, const Surface_location at, const Surface_location geometry) -> float3 {
    const metal::float2x4 tints(pattern.record.warp, pattern.record.weft);
    const auto axes = surface_chart(at);
    const auto fiber = [&](const int yarn) {
        return [&, yarn] {
            const float2 rise = field.finish.relief_strength * at.differential(float3(yarns.slope[yarn], 0.0F));
            const auto shape = surface_relief(geometry, relief.frame, metal::float2x2(rise, rise));
            const auto sample = field.material().built(tints[yarn] * float4(float3(yarns.dye[yarn]), 1.0F), yarns.surface.heights.x, yarns.roughness[yarn]);
            return finish_color(sample, shape, field, metal::length(sample.surface.anisotropy) * chart_moment(yarns.orientation[yarn], axes));
        };
    };
    return mixture_color(yarns.areas * float2(tints[0].a, tints[1].a), fiber(0), fiber(1));
}

static inline auto pattern_color(const Thin_film pattern, const Surface_material surface, const Surface_relief, const Illuminated_field, const Surface_location, const Surface_location) -> float3 {
    const auto [thickness, refractive_index, substrate_index, strength] = surface.features;
    return film_color(surface.surface.base.rgb, pattern.record.cosine, {thickness, refractive_index, substrate_index, strength});
}
