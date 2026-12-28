#include <metal_raytracing>
#include <metal_stdlib>

#include "exposure.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void viewport_exposed(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::write> total [[texture(1)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    const metal::texture2d<float, metal::access::read> before [[texture(4)]],
    const metal::texture2d<float, metal::access::read> depths [[texture(5)]],
    const metal::texture2d<uint, metal::access::read> identities [[texture(6)]],
    const constant viewport_exposure& settings [[buffer(0)]],
    const metal::raytracing::instance_acceleration_structure scene [[buffer(1)]],
    constant viewport_sun* const suns [[buffer(2)]]) {
    const uint2 pixel = grid_position();
    const viewport::View view = viewport::View::from(settings.camera);
    const viewport::Surface surface = viewport::Surfaces{positions, normals, identities, depths, settings.camera.depth}.at(pixel, view);
    const float3 origin = shading::lifted(surface.position, surface.normal, settings.lift);
    const auto visible = [&](const float3 direction) {
        constexpr auto triangles = metal::raytracing::geometry_type::triangle;
        metal::raytracing::intersector<metal::raytracing::instancing> query;
        query.assume_geometry_type(settings.mask <= UCHAR_MAX ? triangles : triangles | metal::raytracing::geometry_type::curve);
        query.force_opacity(metal::raytracing::forced_opacity::opaque);
        query.accept_any_intersection(true);
        return float(query.intersect(metal::raytracing::ray(origin, direction, 0.0F, settings.reach), scene, settings.mask & UCHAR_MAX).type == metal::raytracing::intersection_type::none);
    };
    const float2 held = read_or(before, pixel, float4(0.0F)).rg;
    const float2 sum = surface.coverage > 0.0F ? viewport::exposed(settings, suns, surface, pixel, held, visible) : held;
    total.write(float4(sum, 0.0F, 1.0F), pixel);
    output.write(surface.coverage > 0.0F ? float4(viewport::exposure_number(settings.reading, sum), surface.coverage, 0.0F, 1.0F) : float4(0.0F), pixel);
}
