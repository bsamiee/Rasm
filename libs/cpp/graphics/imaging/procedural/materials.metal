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
    metal::texture2d<float, metal::access::write> coat_transmission [[texture(8)]],
    const device Pattern& pattern [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const Material_field field{pattern.record.finish, step_after(pattern)};
    const bool projected = !metal::is_null_texture(positions);
    const auto place = projected ? traced(positions, charts, pixel, field.finish) : material_plane(field.finish.origin.xyz, field.finish.scale, pixel, float4(0.0F, 0.0F, 0.0F, 1.0F));
    const bool covered = place.coverage > 0.0F;
    const float4 under = covered && !metal::is_null_texture(source) ? source.read(pixel) : place.source;
    const auto surface = covered ? pattern(field, place.at, under) : Surface_material{};
    const float3 meters = float3(surface.height, surface.coat_height, surface.coat_transmission.a) / (projected ? field.finish.projected_scale : 1.0F);
    const float2 orientation = projected && covered ? material_orientation(pattern, surface.orientation, surface_axes(place.at)) : surface.orientation;
    base.write(float4(surface.color.rgb, surface.color.a * field.finish.opacity * material_source_coverage(pattern, under)), pixel);
    properties.write(float4(meters.x, surface.roughness, surface.metalness, place.coverage), pixel);
    direction.write(float4(orientation * float2(1.0F, -1.0F), surface.anisotropy_weight * field.finish.anisotropy, surface.sheen), pixel);
    features.write(surface.features, pixel);
    const metal::array<metal::texture2d<float, metal::access::write>, 2> layers{coating, coat_transmission};
    const metal::array<float4, layers.size()> optics{float4(surface.coat_weight, surface.coat_roughness, meters.y, field.finish.dielectric_f0), float4(surface.coat_transmission.rgb, meters.z)};
    each(uint(metal::is_null_texture(coating)), uint(layers.size()) - uint(metal::is_null_texture(coat_transmission)), 1U, [&](const uint i) { layers[i].write(optics[i], pixel); });
}

#define INSTANTIATE_BAKE(name, pattern) INSTANTIATE_KERNEL("bake_" name, bake, pattern)

INSTANTIATE_PATTERNS(INSTANTIATE_BAKE);
