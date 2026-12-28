#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"
#include "terrain.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

struct Written_surface {
    metal::texture2d<float, metal::access::write> positions;
    metal::texture2d<float, metal::access::write> normals;
    metal::texture2d<uint, metal::access::write> identities;

    auto operator()(const viewport::Surface surface, const uint2 pixel) const thread->void {
        const bool held = surface.coverage > 0.0F;
        const simd_uint2 name = viewport_identity_packed(surface.identity);
        positions.write(held ? float4(surface.position, surface.coverage) : float4(0.0F), pixel);
        write_bound(normals, held ? float4(surface.normal, 0.0F) : float4(0.0F), pixel);
        write_bound(identities, held ? uint4(name, 0U, 0U) : uint4(0U), pixel);
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void viewport_terrain_ceiling(const metal::texture2d<float, metal::access::write> output [[texture(0)]], const metal::texture2d<float, metal::access::read> heights [[texture(1)]]) {
    const uint2 pixel = grid_position();
    output.write(float4(viewport::Height_cell::read(heights, pixel).bounds().y), pixel);
}

[[kernel]] void viewport_terrain_mapped(const metal::texture2d<float, metal::access::write> positions [[texture(0)]],
    const metal::texture2d<float, metal::access::write> normals [[texture(1)]],
    const metal::texture2d<uint, metal::access::write> identities [[texture(2)]],
    const metal::texture2d<float, metal::access::read> heights [[texture(3)]],
    const constant viewport_terrain& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const viewport::Terrain terrain{settings, heights, {}};
    const float2 point = shading::sample_position(pixel) * float2(terrain.extent()) / float2(positions.get_width(), positions.get_height());
    Written_surface{positions, normals, identities}(terrain.surface(point, terrain.ground.plane.normal()), pixel);
}

[[kernel]] void viewport_terrain_drawn(const metal::texture2d<float, metal::access::write> positions [[texture(0)]],
    const metal::texture2d<float, metal::access::write> normals [[texture(1)]],
    const metal::texture2d<uint, metal::access::write> identities [[texture(2)]],
    const metal::texture2d<float, metal::access::read> heights [[texture(3)]],
    const metal::texture2d<float, metal::access::read> ceilings [[texture(4)]],
    const constant viewport_terrain& settings [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const viewport::Terrain terrain{settings, heights, ceilings};
    const Ray ray = world_ray(terrain.ground.camera, shading::sample_position(pixel));
    const float3 met = metal::any(ray.direction != 0.0F) ? terrain.crossing(ray.origin, ray.direction, INFINITY) : float3(NAN);
    const auto surface = [&] { return terrain.surface(met.yz, -ray.direction); };
    const viewport::Surface none{float3(0.0F), float3(0.0F), float3(0.0F), float3(0.0F), float3(0.0F), 0.0F, viewport_identity{}};
    Written_surface{positions, normals, identities}(present(met) ? surface() : none, pixel);
}

[[kernel]] void viewport_terrain_exposed(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::write> total [[texture(1)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    const metal::texture2d<uint, metal::access::read> identities [[texture(4)]],
    const metal::texture2d<float, metal::access::read> depths [[texture(5)]],
    const metal::texture2d<float, metal::access::read> before [[texture(6)]],
    const metal::texture2d<float, metal::access::read> heights [[texture(7)]],
    const metal::texture2d<float, metal::access::read> ceilings [[texture(8)]],
    const constant viewport_exposure& settings [[buffer(0)]],
    const constant viewport_terrain& ground [[buffer(1)]],
    constant viewport_sun* const suns [[buffer(2)]]) {
    const uint2 pixel = grid_position();
    const viewport::Terrain terrain{ground, heights, ceilings};
    const shading_camera_view camera = settings.camera;
    const viewport::Surface surface = viewport::Surfaces{positions, normals, identities, depths, camera.depth}.at(pixel, camera);
    const float3 origin = shading::lifted(surface.position, surface.normal, settings.lift);
    const auto visible = [&](const float3 direction) { return float(!present(terrain.crossing(origin, direction, settings.reach))); };
    const float2 sum = viewport::exposed(settings, suns, surface, pixel, before, visible);
    total.write(float4(sum, 0.0F, 1.0F), pixel);
    write_bound(output, viewport::exposure_texel(settings, sum, surface.coverage), pixel);
}
