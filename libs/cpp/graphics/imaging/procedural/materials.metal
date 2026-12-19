#include "graphics/effects/materials/patterns.h"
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
    const float2 orientation = projected ? material_orientation(pattern, surface.orientation, surface_axes(place.at)) : surface.orientation;
    const metal::array<metal::texture2d<float, metal::access::write>, 5> outputs{base, properties, direction, features, coating};
    const metal::array<float4, outputs.size()> planes{
        float4(surface.color.rgb, surface.color.a * field.finish.opacity * material_source_coverage(pattern, under)),
        float4(surface.height, surface.roughness, surface.metalness, metal::max(place.coverage, 0.0F)),
        float4(orientation * float2(1.0F, -1.0F), surface.anisotropy_weight * field.finish.anisotropy, surface.sheen),
        surface.features,
        float4(surface.coat_weight, surface.coat_roughness, surface.coat_height, field.finish.dielectric_f0)
    };
    each(0U, uint(outputs.size()) - uint(metal::is_null_texture(coating)), 1U, [&](const uint i) { outputs[i].write(planes[i], pixel); });
}

#define INSTANTIATE_BAKE(name, pattern) INSTANTIATE_KERNEL("bake_" name, bake, pattern)

INSTANTIATE_PATTERNS(INSTANTIATE_BAKE);
