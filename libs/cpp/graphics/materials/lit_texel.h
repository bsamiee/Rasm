#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/surfaces/lit_surface.h"
#include "graphics/shading/textures.h"
#include "lighting.h"
#include "texel.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Seen_texel {
    material_texel texel;
    float2 place;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

static inline auto row_at(const device material_part& part, const float2 place, const uint row) -> float4 {
    constexpr metal::sampler tiled(metal::filter::linear, metal::address::repeat);
    const uint slice = material_row_slice(part.varying, row);
    return (part.varying >> row & 1UL) != 0UL ? part.rows.sample(tiled, place / float2(part.extent), slice, metal::level(0.0F)) : reinterpret_cast<const device float4*>(&part.uniform_texel)[row];
}

static inline auto filter_slope_covariance(const device material_part& part, const float2 place, const uint row, const float2 mean) -> float3 {
    constexpr metal::sampler tiled(metal::filter::linear, metal::address::repeat);
    const auto gathered = [&] {
        const uint slice = material_row_slice(part.varying, row);
        const float2 uv = place / float2(part.extent);
        const float2 t = metal::fract(uv * float2(texture_extent(part.rows)) - 0.5F);
        const float4 weight = float4(1.0F - t.x, t.xx, 1.0F - t.x) * float4(t.yy, 1.0F - t.yy);
        const float4 x = part.rows.gather(tiled, uv, slice, int2(0), metal::component::y) - mean.x;
        const float4 y = part.rows.gather(tiled, uv, slice, int2(0), metal::component::z) - mean.y;
        const float xx = metal::dot(weight, x * x);
        const float yy = metal::dot(weight, y * y);
        return float3(xx + yy, xx - yy, 2.0F * metal::dot(weight, x * y));
    };
    return (part.varying >> row & 1UL) != 0UL ? gathered() : float3(0.0F);
}

template <uint... Row>
static inline auto texel_at(const device material_part& part, const float2 place, metal::integer_sequence<uint, Row...>) -> material_texel {
    const metal::array<float4, material_texel_rows> rows{{row_at(part, place, Row)...}};
    const auto& texel = reinterpret_cast<const thread material_texel&>(rows);
    const float3 base = filter_slope_covariance(part, place, material_property_slope / 4U, texel.slope);
    const float3 coat = filter_slope_covariance(part, place, material_property_coat_slope / 4U, texel.coat_slope);
    const float4 covariance = row_at(part, place, material_property_slope_covariance / 4U);
    return with<&material_texel::slope_variance, &material_texel::coat_slope_variance, &material_texel::slope_covariance, &material_texel::coat_slope_covariance>(
        texel, texel.slope_variance + base.x, texel.coat_slope_variance + coat.x, covariance.xy + base.yz, covariance.zw + coat.yz);
}

template <uint... Row>
[[gnu::always_inline]] static inline auto texel_seen(
    const device material_part& part, const shading::Tangent_plane plane, const float3 toward, const float2 place, const metal::integer_sequence<uint, Row...> rows) -> Seen_texel {
    constexpr float smallest_shift = 0.25F;
    const material_texel top = texel_at(part, place, rows);
    const float depth = metal::fdim(top.coat_height, top.height);
    const auto slide = [&] {
        const float3 normal = plane.geometric_normal();
        const float3 inside = shading::refracted(toward, plane.tilted(float2(top.coat_slope)), top.surface.coat_ior);
        return inside * plane.dual_basis(normal) * (-top.surface.coat.a / metal::max(metal::dot(inside, normal), shading::Mirror_lobe::narrowest));
    };
    const bool covered = part.varying != 0U && top.surface.coat.a > 0.0F && depth > 0.0F && metal::dot(plane.outward, toward) > 0.0F;
    const float2 shift = covered ? slide() : float2(0.0F);
    const auto beneath = [&]() -> Seen_texel {
        const float height = row_at(part, place + shift * depth, material_property_height / 4U)[material_property_height % 4U];
        const float2 met = place + shift * metal::fdim(top.coat_height, height);
        const material_texel body = texel_at(part, met, rows);
        const auto surface = with<&metal_surface_properties::coat,
            &metal_surface_properties::coat_roughness,
            &metal_surface_properties::coat_ior,
            &metal_surface_properties::coat_anisotropy,
            &metal_surface_properties::coat_darkening,
            &metal_surface_properties::coat_thickness,
            &metal_surface_properties::fuzz,
            &metal_surface_properties::fuzz_roughness,
            &metal_surface_properties::opacity>(body.surface,
            top.surface.coat,
            top.surface.coat_roughness,
            top.surface.coat_ior,
            top.surface.coat_anisotropy,
            top.surface.coat_darkening,
            top.surface.coat_thickness,
            top.surface.fuzz,
            top.surface.fuzz_roughness,
            top.surface.opacity);
        return {
            with<&material_texel::surface, &material_texel::coat_height, &material_texel::coat_slope, &material_texel::coat_slope_variance, &material_texel::coat_slope_covariance>(
                body, surface, top.coat_height, top.coat_slope, top.coat_slope_variance, top.coat_slope_covariance),
            met
        };
    };
    const bool moves = covered && metal::any(metal::abs(shift * depth) * float2(texture_extent(part.rows)) > smallest_shift * float2(part.extent));
    return moves ? beneath() : Seen_texel{top, place};
}

// --- [SURFACES]

[[gnu::always_inline]] static inline auto lit_surface(
    const thread material_texel& texel, const shading::Tangent_plane plane, const float3 toward, const float2 place = float2(0.0F), const metal::float2x2 footprint = metal::float2x2(0.0F))
    -> shading::Lit_surface {
    const auto& held = texel.surface;
    const float depth = metal::fdim(texel.coat_height, texel.height);
    const float pooled = held.coat_thickness > 0.0F && depth > 0.0F ? depth / held.coat_thickness : 1.0F;
    const auto surface = with<&metal_surface_properties::coat>(held, float4(metal::powr(held.coat.rgb, float3(pooled)), held.coat.a));
    const shading::Surface_relief relief{
        .base = {float2(texel.slope), texel.slope_variance, float2(texel.slope_covariance)},
        .coat = {float2(texel.coat_slope), texel.coat_slope_variance, float2(texel.coat_slope_covariance)},
        .spread_slope = float2(texel.spread_slope),
        .sky = float3(texel.sky),
        .visibility = texel.visibility,
    };
    return shading::Lit_surface::facing(surface, relief, plane, toward, {place, footprint, texel.glint_density, texel.glint_roughness});
}

#endif
