#include "graphics/effects/visibility.h"
#include "visibility.h"

#pragma METAL fp math_mode(safe)

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void positions(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> depth [[texture(1)]],
    const constant metal_camera_parameters& camera [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float distance = depth.read(p).r;
    const auto position = [&]() {
        const float3 point = world_point(camera, viewport::sample_position(p), distance);
        return metal::all(metal::isfinite(point)) ? float4(point, 1.0F) : float4(0.0F);
    };
    output.write(distance > 0.0F && metal::isfinite(distance) ? position() : float4(0.0F), p);
}

[[kernel]] void render_occlusion(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const constant Render_occlusion& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const metal_camera_parameters camera = settings.camera;
    const auto unproject = [&](const float2 pixel, const float depth) { return world_point(camera, pixel, depth); };
    const auto project = [&](const float3 point) { return camera_pixel(camera, float4(point, 1.0F)).point; };
    output.write(float4(viewport::ambient_occlusion(positions, normals, p, settings.style, settings.steps, settings.seed, unproject, project)), p);
}

[[kernel]] void occlusion(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> occlusion [[texture(1)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    const metal::texture2d<float, metal::access::read> source [[texture(4)]],
    const constant float4& filter [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 color = source.read(p);
    const float shade = viewport::filtered_occlusion(occlusion, positions, normals, p, filter);
    output.write(float4(color.rgb * (1.0F - shade), color.a), p);
}

[[kernel]] void render_shadow(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(1)]],
    const metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    const metal::texture2d<float, metal::access::read> source [[texture(3)]],
    const constant Render_shadow& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float4 color = source.read(p);
    const float4 world = positions.read(p);
    const float3 normal = viewport::unit(normals.read(p).xyz);
    const auto shade = [&]() {
        const metal_camera_parameters camera = settings.camera;
        const float4 tracing = settings.tracing;
        const float2 jitter = viewport::random_pixel(p, 0U);
        const auto project = [&](const float3 point) {
            const auto projected = camera_pixel(camera, float4(point, 1.0F));
            return float4(projected.point, projected.depth, projected.depth);
        };
        const auto depth = [&](const float3 point) { return camera_pixel(camera, float4(point, 1.0F)).depth; };
        const auto sum = [&](const auto& self, const uint index, const float held) -> float {
            const auto sample = [&]() {
                const float2 random = viewport::progressive_sample(index, jitter);
                const auto trace = [&](const float3 position, const float3 direction) {
                    return viewport::contact_occlusion(positions, viewport::lifted(position, normal, tracing.z), direction * tracing.x, tracing.y, 0.8F, settings.steps, random.y, project, depth);
                };
                return viewport::sun_occlusion(world.xyz, normal, settings.up.xyz, settings.sun, random, trace);
            };
            return index < settings.samples ? self(self, index + 1U, held + sample()) : held;
        };
        return float4(color.rgb * (1.0F - tracing.w * sum(sum, 0U, 0.0F) / float(settings.samples)), color.a);
    };
    output.write(world.w > 0.0F && metal::length_squared(normal) > 0.0F ? shade() : color, p);
}
