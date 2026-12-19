#pragma once

#include <metal_stdlib>

#include "graphics/effects/lighting.h"
#include "graphics/effects/materials/patterns.h"
#include "graphics/shading/brdf.h"
#include "graphics/shading/color.h"
#include "materials/scattering.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Illuminated_field {
    shader_surface_finish finish;
    const device uchar* payload;

    auto studio() const -> const device shader_finish_studio& { return *reinterpret_cast<const device shader_finish_studio*>(payload); }

    auto lights() const -> const device shader_finish_light* { return reinterpret_cast<const device shader_finish_light*>(step_after<shader_finish_studio>(payload)); }

    auto material(const bool lit = true) const -> Material_field { return {finish, lit ? reinterpret_cast<const device uchar*>(lights() + studio().lights) : payload}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Pattern>
static inline auto analytic_height(const Pattern) -> bool {
    return false;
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

static inline auto finish_color(const Surface_material sample, const Surface_relief relief, const Illuminated_field field, const float2 orientation) -> float3 {
    const shader_surface_finish finish = field.finish;
    const float2 moment = orientation * (finish.anisotropy * sample.anisotropy_weight);
    const auto size = metal::length(moment);
    const float2 axis = metal::select(float2(moment.y, size - moment.x), float2(size + moment.x, moment.y), moment.x >= 0.0F);
    const float3 tangent = relief.frame * float3(safe_normalize(axis), 0.0F);
    const auto frame = [&](const float3 normal) {
        return metal::length_squared(metal::cross(normal, tangent)) > FLT_EPSILON ? openpbr::openpbr_make_basis(normal, tangent, 1.0F) : openpbr::openpbr_make_basis(normal);
    };
    const float aspect = 1.0F - 0.9F * metal::saturate(size);
    const float alpha = sample.roughness * sample.roughness;
    const float2 width = metal::min(alpha * alpha * float2(1.0F / aspect, aspect), 1.0F);
    const float root = metal::sqrt(metal::saturate(finish.dielectric_f0));
    const float index = safe_div(1.0F + root, 1.0F - root, FLT_MAX);
    const device auto& studio = field.studio();
    auto inputs = openpbr::openpbr_make_default_resolved_inputs();
    inputs.base_color = sample.color.rgb;
    inputs.base_metalness = sample.metalness;
    inputs.base_diffuse_roughness = finish.diffuse_roughness;
    inputs.specular_ior = finish.film.strength > 0.0F ? finish.film.substrate_index : index;
    inputs.specular_roughness = metal::sqrt(metal::sqrt(0.5F * (width.x + width.y)));
    inputs.specular_roughness_anisotropy = 1.0F - metal::sqrt(safe_div(width.y, width.x, 1.0F));
    inputs.coat_weight = sample.coat_weight;
    inputs.coat_roughness = sample.coat_roughness;
    inputs.coat_ior = finish.coat_ior;
    inputs.coat_darkening = finish.coat_darkening;
    inputs.fuzz_weight = sample.sheen;
    inputs.thin_film_weight = finish.film.strength;
    inputs.thin_film_ior = finish.film.refractive_index;
    inputs.thin_film_thickness = finish.film.thickness;
    inputs.geometry_basis = frame(relief.substrate);
    inputs.geometry_coat_basis = frame(relief.coat);
    const auto lobes = openpbr::openpbr_prepare(inputs, float3(1.0F), openpbr::OpenPBR_BaseRgbWavelengths_nm, 1.0F, studio.view.xyz);
    return studio_radiance(studio, lobes, field.lights());
}

template <typename Pattern>
static inline auto pattern_color(const Pattern pattern, const Surface_material surface, const Surface_relief relief, const Illuminated_field field, const metal::float3x3 axes) -> float3 {
    return finish_color(surface, relief, field, material_orientation(pattern, surface.orientation, axes));
}

template <typename Illuminate>
static inline auto mixture_color(const float2 coverage, const Illuminate illuminate) -> float3 {
    const auto term = [&](const uint i) { return coverage[i] > 0.0F ? coverage[i] * illuminate(i) : float3(0.0F); };
    return safe_div(term(0U) + term(1U), float3(coverage.x + coverage.y));
}

static inline auto pattern_color(const Metal_flake pattern, const Surface_material surface, const Surface_relief relief, const Illuminated_field field, const metal::float3x3 axes) -> float3 {
    const float coverage = surface.features.x;
    const float4 particle = metal::mix(pattern.record.dark, pattern.record.light, surface.features.z);
    const float4 binder_color = pattern.record.binder;
    return mixture_color(float2((1.0F - coverage) * binder_color.a, coverage * particle.a), [&](const uint i) {
        const auto binder = [&] {
            const auto sample = field.material().built(binder_color, 0.0F, field.finish.roughness);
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

static inline auto pattern_color(const Fabric pattern, const Surface_material surface, const Surface_relief relief, const Illuminated_field field, const metal::float3x3 axes) -> float3 {
    const float2 areas = surface.features.yz;
    const float2 visible = areas * float2(pattern.record.warp.a, pattern.record.weft.a);
    const float3 undyed = metal::mix(pattern.record.weft.rgb, pattern.record.warp.rgb, safe_div(visible.x, visible.x + visible.y));
    const float3 dye = safe_div(surface.color.rgb, undyed, float3(1.0F));
    const float2 twist = surface.orientation - float2(safe_div(areas.y - areas.x, areas.x + areas.y), 0.0F);
    const auto yarn = [&](const uint i) {
        const bool vertical = i == 0U;
        const float4 color = vertical ? pattern.record.warp : pattern.record.weft;
        const float2 tangent = safe_normalize(float2(vertical ? -1.0F : 1.0F, 0.0F) + twist);
        const auto sample = field.material().built(float4(color.rgb * dye, color.a), surface.height, surface.roughness, surface.features, tangent, surface.anisotropy_weight);
        return finish_color(sample, relief, field, chart_moment(tangent, axes));
    };
    return mixture_color(visible, yarn);
}

static inline auto pattern_color(const Thin_film pattern, const Surface_material surface, const Surface_relief, const Illuminated_field field, const metal::float3x3) -> float3 {
    const shader_finish_film film = field.finish.film;
    return film_color(surface.color.rgb, pattern.record.cosine, {surface.features.x, film.refractive_index, film.substrate_index, film.strength});
}
