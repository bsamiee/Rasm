#pragma once

#include <metal_stdlib>

#include "graphics/effects/lighting.h"
#include "graphics/effects/material_field.h"
#include "graphics/shading/color.h"
#include "materials/surface_words.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Illuminated_field {
    shader_surface_finish finish;
    const device uchar* payload;

    auto lights() const -> const device shader_finish_light* { return reinterpret_cast<const device shader_finish_light*>(payload); }

    auto material() const -> Material_field { return {finish, reinterpret_cast<const device uchar*>(lights() + finish.lights)}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto height_gradient(const Surface_location at, const metal::float3x3 axes, const float2 change) -> float2 {
    const float u = safe_div(change.x, metal::dot(at.dx, axes[0]));
    const float v = safe_div(metal::fma(-u, metal::dot(at.dy, axes[0]), change.y), metal::dot(at.dy, axes[1]));
    return float2(u, v);
}

static inline auto height_relief(const float2 gradient) -> float4 { return float4(safe_normalize(float3(-gradient, 1.0F)), metal::length_squared(gradient)); }

static inline auto layered_material(const float4 source, const float3 color, const float coverage, const float opacity) -> float4 {
    return source.a * metal::mix(float4(source.rgb, 1.0F), premultiply(float4(color, coverage)), opacity);
}

static inline auto studio_environment(
    const float3 bearing, const float2 roughness_level, const metal::float3x3 colors = metal::float3x3(float3(0.39F, 0.47F, 0.59F), float3(0.56F, 0.42F, 0.30F), float3(0.85F))) -> float3 {
    const float width = roughness_level.x * roughness_level.x;
    const float sky = 0.25F + 0.75F * metal::smoothstep(-0.75F, 0.75F, bearing.y);
    const float edge = metal::fast::exp(-metal::abs(bearing.y + 0.18F) / (0.12F + width));
    const float strip = metal::fast::exp(-metal::abs(bearing.x + 0.37F) / (0.11F + width)) * metal::smoothstep(-0.45F, 0.3F, bearing.y);
    return roughness_level.y * (colors * float3(sky, edge, strip));
}

static inline auto finish_color(const Surface_material sample, const float4 relief, const Illuminated_field field, const float2 orientation) -> float3 {
    const shader_surface_finish finish = field.finish;
    const float3 normal = relief.xyz;
    const float coherence = metal::fast::length(orientation);
    const float angle = coherence > 0.0F ? 0.5F * metal::precise::atan2(orientation.y, orientation.x) : 0.0F;
    const float3 across(bearing(angle), 0.0F);
    const float3 projected = across - normal * metal::dot(across, normal);
    const float3 fallback = metal::cross(normal, float3(0.0F, 1.0F, 0.0F));
    const float3 tangent = safe_normalize(metal::length_squared(projected) > 1e-6F ? projected : fallback);
    const float3 base = sample.color.rgb;
    const float3 view(0.0F, 0.0F, 1.0F);
    const float roughness = metal::saturate(metal::fast::sqrt(sample.roughness * sample.roughness + finish.roughness_from_slope * relief.w));
    const auto lobes = shading::make_brdf_lobes(normal,
        tangent,
        view,
        {.base_color = packed_float3(base),
            .roughness = roughness,
            .metalness = sample.metalness,
            .anisotropy = finish.anisotropy * sample.anisotropy_weight * coherence,
            .clear_coat = finish.clear_coat,
            .coat_roughness = finish.coat_roughness,
            .sheen = sample.sheen,
            .film_thickness = finish.film.thickness,
            .film_ior = finish.film.refractive_index,
            .substrate_ior = finish.film.substrate_index,
            .film_strength = finish.film.strength},
        finish.dielectric_f0);
    const float fresnel = fresnel_schlick(metal::saturate(metal::dot(view, normal)), finish.dielectric_f0);
    const float3 specular = metal::mix(float3(fresnel), base, sample.metalness);
    const metal::float3x3 colors(finish.sky.rgb * finish.sky.a, finish.horizon.rgb * finish.horizon.a, finish.strip.rgb * finish.strip.a);
    const float3 environment = studio_environment(metal::reflect(-view, normal), float2(roughness, finish.environment), colors);
    const float3 ambient = base * ((1.0F - sample.metalness) * finish.environment) + environment * specular;
    const device shader_finish_light* const lights = field.lights();
    const auto lit = [&](const auto& self, const float3 sum, const uint index) -> float3 {
        return index < finish.lights ? self(self, sum + shading::evaluate_brdf_lobe(lobes, lights[index].direction) * lights[index].color.rgb, index + 1U) : sum;
    };
    return lit(lit, ambient, 0U);
}

template <typename Pattern>
static inline auto pattern_color(const Pattern, const Surface_material surface, const float4 relief, const Illuminated_field field, const float2 orientation) -> float3 {
    return finish_color(surface, relief, field, orientation);
}

static inline auto pattern_color(const Thin_film pattern, const Surface_material surface, const float4, const Illuminated_field field, const float2) -> float3 {
    const shader_finish_film film = field.finish.film;
    return film_color(surface.color.rgb, pattern.record.cosine, {surface.features.x, film.refractive_index, film.substrate_index, film.strength});
}
