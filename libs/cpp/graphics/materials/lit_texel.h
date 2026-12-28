#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/surfaces/lit_surface.h"
#include "graphics/shading/textures.h"
#include "paths.h"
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

static inline auto flakes_at(const device material_part& part, const float2 place, const float area) -> shading::Flakes {
    const float4 fine = row_at(part, place, material_property_glint_density / 4U);
    const float4 coarse = row_at(part, place, material_property_coarse_glint_density / 4U);
    return shading::Flakes{float2(fine.x, coarse.x), float2(fine.y, coarse.y), coarse.z}.thinned(area);
}

template <uint... Property>
static constexpr auto rows_of(const metal::integer_sequence<uint, Property...>) -> ulong {
    return (... | (1UL << (Property / 4U)));
}

constexpr constant ulong top_rows = rows_of(metal::integer_sequence<uint,
    material_property_coat,
    material_property_coat_roughness,
    material_property_coat_darkening,
    material_property_fuzz,
    material_property_fuzz_lean,
    material_property_coat_height>{});

template <uint... Row>
static inline auto texel_at(const device material_part& part, const float2 body, const float2 top, metal::integer_sequence<uint, Row...>) -> material_texel {
    const metal::array<float4, material_texel_rows> rows{{row_at(part, (top_rows >> Row & 1UL) != 0UL ? top : body, Row)...}};
    const auto& texel = reinterpret_cast<const thread material_texel&>(rows);
    const float3 base = filter_slope_covariance(part, body, material_property_slope / 4U, texel.slope);
    const float3 coat = filter_slope_covariance(part, top, material_property_coat_slope / 4U, texel.coat_slope);
    const auto covariance = [&](const float2 place) { return row_at(part, place, material_property_slope_covariance / 4U); };
    return with<&material_texel::slope_variance, &material_texel::coat_slope_variance, &material_texel::slope_covariance, &material_texel::coat_slope_covariance>(
        texel, texel.slope_variance + base.x, texel.coat_slope_variance + coat.x, covariance(body).xy + base.yz, covariance(top).zw + coat.yz);
}

[[gnu::always_inline]] static inline auto body_place(const device material_part& part, const shading::Tangent_plane plane, const float3 toward, const float2 place) -> float2 {
    const auto row = [&](const float2 at, const uint property) { return row_at(part, at, property / 4U); };
    const auto value = [&](const float2 at, const uint property) { return row(at, property)[property % 4U]; };
    const float covered = part.varying != 0UL && metal::any(toward != 0.0F) ? row(place, material_property_coat).a : 0.0F;
    const auto refracted = [&] {
        const float4 top = row(place, material_property_coat_height);
        const float2 shift = covered * plane.turned(toward).shift(top.yz, toward, value(place, material_property_coat_ior));
        const auto beneath = [&](const float2 at) { return metal::fdim(top.x, value(at, material_property_height)); };
        return place + shift * beneath(place + shift * beneath(place));
    };
    const auto shown = [&] {
        return !plane.is_behind(toward)
               || shading::is_opaque(row(place, material_property_transmission).a, row(place, material_property_conductor).a, value(place, material_property_geometry_thin_walled));
    };
    return covered > 0.0F && shown() ? refracted() : place;
}

template <uint... Row>
[[gnu::always_inline]] static inline auto texel_seen(
    const device material_part& part, const shading::Tangent_plane plane, const float3 toward, const float2 place, const metal::integer_sequence<uint, Row...> rows) -> Seen_texel {
    const float2 body = body_place(part, plane, toward, place);
    const material_texel seen = texel_at(part, body, place, rows);
    const auto parted = [&] {
        return with<&material_texel::wall, &material_texel::piece_depth>(
            seen, packed_float4(row_at(part, place, material_property_wall / 4U)), row_at(part, place, material_property_piece_depth / 4U)[material_property_piece_depth % 4U]);
    };
    return {seen.surface.transmission.a * seen.surface.thickness > 0.0F ? parted() : seen, body};
}

// --- [SURFACES]

[[gnu::always_inline]] static inline auto lit_surface(
    const thread material_texel& texel, const shading::Tangent_plane plane, const float3 toward, const float2 place = float2(0.0F), const metal::float2x2 footprint = metal::float2x2(0.0F))
    -> shading::Lit_surface {
    const shading::Surface_relief relief{
        .base = {float2(texel.slope), texel.slope_variance, float2(texel.slope_covariance)},
        .coat = {float2(texel.coat_slope), texel.coat_slope_variance, float2(texel.coat_slope_covariance)},
        .spread_slope = float2(texel.spread_slope),
        .sky = float3(texel.sky),
        .visibility = texel.visibility,
        .coat_depth = metal::fdim(texel.coat_height, texel.height),
        .wall = float4(texel.wall),
        .wall_depth = texel.piece_depth,
    };
    return shading::Lit_surface::facing(texel.surface, relief, plane, toward, {place, footprint, flakes_of(texel)});
}

#endif
