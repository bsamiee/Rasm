#include "graphics/effects/materials/patterns.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/instantiation.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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
    const bool projected = !metal::is_null_texture(positions);
    const auto finish = pattern.record.finish;
    const Material_field field{finish, step_after(pattern), projected ? safe_div(1.0F, finish.projected_scale) : 1.0F};
    const auto place = projected ? traced(positions, charts, pixel, finish) : material_plane(finish.origin.xyz, finish.scale, pixel);
    const bool covered = place.coverage > 0.0F;
    const float4 under = covered && !metal::is_null_texture(source) ? source.read(pixel) : place.source;
    const auto surface = covered ? pattern(field, place.at, under) : Surface_material{};
    const float2 heights = field.meters_per_unit * surface.heights();
    const float2 orientation = projected && metal::any(surface.orientation != 0.0F) ? material_orientation(pattern, surface.orientation, surface_chart(place.at)) : surface.orientation;
    const float opacity = surface.color.a * finish.opacity * material_source_coverage(pattern, under);
    base.write(float4(surface.color.rgb, opacity), pixel);
    properties.write(float4(heights.x, surface.roughness, surface.metalness, place.coverage), pixel);
    direction.write(float4(orientation * float2(1.0F, -1.0F), surface.anisotropy_weight * finish.anisotropy, surface.sheen), pixel);
    features.write(surface.features, pixel);
    const metal::array<metal::texture2d<float, metal::access::write>, 2> outputs{coating, coat_transmission};
    const metal::array<float4, outputs.size()> optics{
        float4(surface.coat.weight, surface.coat.roughness, heights.y, finish.dielectric_f0), float4(surface.coat.transmittance, field.meters_per_unit * surface.coat.thickness)
    };
    each(uint(metal::is_null_texture(coating)), uint(outputs.size()) - uint(metal::is_null_texture(coat_transmission)), 1U, [&](const uint index) { outputs[index].write(optics[index], pixel); });
}

#define INSTANTIATE_BAKE(name, pattern) INSTANTIATE_KERNEL("bake_" name, bake, pattern)

INSTANTIATE_PATTERNS(INSTANTIATE_BAKE);
