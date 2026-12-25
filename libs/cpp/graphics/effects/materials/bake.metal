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
    metal::texture2d<float, metal::access::write> specular [[texture(9)]],
    metal::texture2d<float, metal::access::write> refraction [[texture(10)]],
    metal::texture2d<float, metal::access::write> transmission [[texture(11)]],
    metal::texture2d<float, metal::access::write> scattering [[texture(12)]],
    metal::texture2d<float, metal::access::write> subsurface [[texture(13)]],
    metal::texture2d<float, metal::access::write> subsurface_radius [[texture(14)]],
    metal::texture2d<float, metal::access::write> fuzz [[texture(15)]],
    metal::texture2d<float, metal::access::write> film [[texture(16)]],
    metal::texture2d<float, metal::access::write> emission [[texture(17)]],
    metal::texture2d<uint, metal::access::write> element [[texture(18)]],
    const device Pattern& pattern [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const bool projected = !metal::is_null_texture(positions);
    const auto finish = pattern.record.finish;
    const Material_field field{finish, step_after(pattern), projected ? safe_div(1.0F, finish.projected_scale) : 1.0F};
    const auto place = projected ? traced(positions, charts, pixel, finish) : material_plane(finish.origin.xyz, finish.scale, pixel);
    const bool covered = place.coverage > 0.0F;
    const float4 under = covered && !metal::is_null_texture(source) ? source.read(pixel) : place.source;
    const auto material = covered ? pattern(field, place.at, under) : Surface_material{};
    const auto surface = material.surface;
    const float2 heights = field.meters_per_unit * material.heights;
    const float2 orientation = projected && metal::any(material.orientation != 0.0F) ? material_orientation(pattern, material.orientation, surface_chart(place.at)) : material.orientation;
    base.write(float4(metal::mix(surface.base.rgb * surface.base.a, surface.conductor.rgb, surface.conductor.a), material.coverage * surface.opacity * material_source_coverage(pattern, under)), pixel);
    properties.write(float4(heights.x, surface.roughness, surface.conductor.a, place.coverage), pixel);
    direction.write(float4(orientation * float2(1.0F, -1.0F), metal::length(surface.anisotropy), surface.diffuse_roughness), pixel);
    features.write(material.features, pixel);
    const metal::array<metal::texture2d<float, metal::access::write>, 11> lobes{coating, coat_transmission, specular, refraction, transmission, scattering, subsurface, subsurface_radius, fuzz, film, emission};
    const metal::array<float4, lobes.size()> values{
        float4(surface.coat.a, surface.coat_roughness, heights.y, surface.coat_ior),
        float4(surface.coat.rgb, field.meters_per_unit * surface.coat_thickness),
        surface.specular,
        float4(surface.ior, surface.dispersion, surface.transmission_depth, surface.thickness),
        surface.transmission,
        surface.scattering,
        surface.subsurface,
        surface.subsurface_radius,
        surface.fuzz,
        float4(surface.film_thickness, surface.film_ior, surface.film_weight, surface.fuzz_roughness),
        surface.emission
    };
    each(0U, uint(lobes.size()), 1U, [&](const uint index) { return metal::is_null_texture(lobes[index]) ? void() : lobes[index].write(values[index], pixel); });
    metal::is_null_texture(element) ? void() : element.write(uint4(material.element), pixel);
}

#define INSTANTIATE_BAKE(name, pattern) INSTANTIATE_KERNEL("bake_" name, bake, pattern)

INSTANTIATE_PATTERNS(INSTANTIATE_BAKE);
