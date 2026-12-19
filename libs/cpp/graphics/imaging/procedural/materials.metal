#include "graphics/effects/material_field.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/instantiation.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Pattern>
static inline auto source_mask(const device Pattern&) -> bool {
    return false;
}

static inline auto source_mask(const device Lit& pattern) -> bool { return pattern.record.sourced != 0U; }

static inline auto source_mask(const device Thin_film& pattern) -> bool { return pattern.record.sourced != 0U; }

static inline auto source_mask(const device Liquid_metal& pattern) -> bool { return pattern.record.masked != 0U; }

static inline auto chart_moment(const float2 axis, const Surface_location at) -> float2 {
    const auto frame = surface_axes(at);
    const float2 u = frame[0].xy;
    const float2 v = -frame[1].xy;
    const float strength = metal::fast::length(axis);
    const metal::float2x2 moment(float2(strength + axis.x, axis.y), float2(axis.y, strength - axis.x));
    const float2 across = moment * u;
    const float2 up = moment * v;
    return 0.5F * float2(metal::dot(u, across) - metal::dot(v, up), 2.0F * metal::dot(v, across));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

template <typename Pattern>
[[kernel]] void bake(metal::texture2d<float, metal::access::write> base [[texture(0)]],
    metal::texture2d<float, metal::access::write> properties [[texture(1)]],
    metal::texture2d<float, metal::access::write> direction [[texture(2)]],
    metal::texture2d<float, metal::access::write> features [[texture(3)]],
    metal::texture2d<float, metal::access::read> positions [[texture(4)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(5)]],
    metal::texture2d<float, metal::access::read> source [[texture(6)]],
    const device Pattern& pattern [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const Material_field field{pattern.record.finish, material_payload(pattern)};
    const auto place =
        metal::is_null_texture(positions) ? material_plane(field.finish.origin.xyz, field.finish.scale, pixel, float4(0.0F, 0.0F, 0.0F, 1.0F)) : traced(positions, charts, pixel, field.finish);
    const bool covered = place.coverage > 0.0F;
    const float4 under = metal::is_null_texture(source) ? place.source : source.read(pixel);
    const auto surface = covered ? pattern(field, place.at, under) : Surface_material{};
    base.write(float4(surface.color.rgb, surface.color.a * field.finish.opacity * (source_mask(pattern) ? under.a : 1.0F)), pixel);
    properties.write(float4(surface.height, surface.roughness, surface.metalness, metal::max(place.coverage, 0.0F)), pixel);
    const float2 orientation = metal::is_null_texture(positions) ? surface.orientation * float2(1.0F, -1.0F) : chart_moment(surface.orientation, place.at);
    direction.write(float4(orientation, surface.anisotropy_weight * field.finish.anisotropy, surface.sheen), pixel);
    features.write(surface.features, pixel);
}

INSTANTIATE_KERNEL("bake_paper", bake, Paper);
INSTANTIATE_KERNEL("bake_timber", bake, Timber);
INSTANTIATE_KERNEL("bake_stone", bake, Stone);
INSTANTIATE_KERNEL("bake_concrete", bake, Concrete);
INSTANTIATE_KERNEL("bake_masonry_running", bake, Masonry<Bond::running>);
INSTANTIATE_KERNEL("bake_masonry_flemish", bake, Masonry<Bond::flemish>);
INSTANTIATE_KERNEL("bake_masonry_herringbone", bake, Masonry<Bond::herringbone>);
INSTANTIATE_KERNEL("bake_masonry_patterned", bake, Masonry<Bond::patterned>);
INSTANTIATE_KERNEL("bake_fabric", bake, Fabric);
INSTANTIATE_KERNEL("bake_liquid_metal", bake, Liquid_metal);
INSTANTIATE_KERNEL("bake_metal_flake", bake, Metal_flake);
INSTANTIATE_KERNEL("bake_ceramic", bake, Ceramic);
INSTANTIATE_KERNEL("bake_terrazzo", bake, Terrazzo);
INSTANTIATE_KERNEL("bake_machined_linear", bake, Machined<Machining::linear>);
INSTANTIATE_KERNEL("bake_machined_circular", bake, Machined<Machining::circular>);
INSTANTIATE_KERNEL("bake_machined_crossed", bake, Machined<Machining::crossed>);
INSTANTIATE_KERNEL("bake_lit", bake, Lit);
INSTANTIATE_KERNEL("bake_thin_film", bake, Thin_film);
