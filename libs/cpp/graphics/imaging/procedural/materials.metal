#include "graphics/effects/materials/concrete.h"
#include "graphics/effects/materials/fibers.h"
#include "graphics/effects/materials/masonry.h"
#include "graphics/effects/materials/metals.h"
#include "graphics/effects/materials/stone.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/instantiation.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

template <typename Pattern>
[[kernel]] void bake(metal::texture2d<float, metal::access::write> base [[texture(0)]],
    metal::texture2d<float, metal::access::write> properties [[texture(1)]],
    metal::texture2d<float, metal::access::write> direction [[texture(2)]],
    metal::texture2d<float, metal::access::write> features [[texture(3)]],
    metal::texture2d<float, metal::access::read> positions [[texture(4)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(5)]],
    metal::texture2d<float, metal::access::read> source [[texture(6)]],
    metal::texture2d<float, metal::access::write> coating [[texture(7)]],
    const device Pattern& pattern [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const Material_field field{pattern.record.finish, material_payload(pattern)};
    const bool projected = !metal::is_null_texture(positions);
    const auto place = projected ? traced(positions, charts, pixel, field.finish) : material_plane(field.finish.origin.xyz, field.finish.scale, pixel, float4(0.0F, 0.0F, 0.0F, 1.0F));
    const bool covered = place.coverage > 0.0F;
    const float4 under = metal::is_null_texture(source) ? place.source : source.read(pixel);
    const auto surface = covered ? pattern(field, place.at, under) : Surface_material{};
    base.write(float4(surface.color.rgb, surface.color.a * field.finish.opacity * material_source_coverage(pattern, under)), pixel);
    properties.write(float4(surface.height, surface.roughness, surface.metalness, metal::max(place.coverage, 0.0F)), pixel);
    const float2 orientation = projected ? material_orientation(pattern, surface.orientation, surface_axes(place.at)) : surface.orientation;
    direction.write(float4(orientation * float2(1.0F, -1.0F), surface.anisotropy_weight * field.finish.anisotropy, surface.sheen), pixel);
    features.write(surface.features, pixel);
    each(0U, uint(!metal::is_null_texture(coating)), 1U, [&](const uint) {
        coating.write(float4(surface.coat_weight, surface.coat_roughness, surface.coat_height, field.finish.dielectric_f0), pixel);
    });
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
