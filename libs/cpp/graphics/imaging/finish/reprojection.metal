#include "graphics/effects/reprojection.h"
#include "graphics/imaging/finish/reprojection.h"

// --- [MODELS] --------------------------------------------------------------------------

namespace {

struct Metric_projection {
    metal_camera_parameters camera;

    auto point(const uint2, const float2 at, const float depth) const -> float3 { return world_point(camera, at, depth); }

    auto direction(const uint2, const float2 at) const -> float3 { return (transform(camera.view_to_world) * float4(::direction(camera.lens, window_of(camera.lens), at), 0.0F)).xyz; }

    auto project(const uint2, const float3 world) const -> Projected { return camera_pixel(camera, float4(world, 1.0F)); }

    static auto covers(const float depth) -> bool { return depth > 0.0F && metal::isfinite(depth); }
};

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void depth_relight(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float> texture [[texture(2)]],
    metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    metal::texture2d<float, metal::access::read> albedo [[texture(4)]],
    metal::texture2d<float, metal::access::read> lights [[texture(5)]],
    const constant Depth_relight& record [[buffer(0)]],
    const constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 position [[thread_position_in_grid]]) {
    const uint2 id = grid_position(position, origin);
    const float4 original = source.read(id);
    const auto normal_at = [&](const auto derived) { return record.has_normals != 0U ? normals.read(id).xyz : derived(); };
    const auto albedo_at = [&] { return record.has_albedo != 0U ? unpremultiply(albedo.read(id)).rgb : unpremultiply(original).rgb / record.lighting.prior_illumination; };
    const auto light_at = [&](const uint index) {
        const float4 location = lights.read(uint2(0U, index));
        const float4 emission = lights.read(uint2(1U, index));
        const float2 shape = lights.read(uint2(2U, index)).xy;
        return shader_relight_source{location, emission.xyz, emission.w, shape.x, shape.y};
    };
    const reprojection::Depth_field<metal::texture2d<float>> depth{texture, record.lighting.depth};
    output.write(reprojection::relight(original, depth, Metric_projection{record.camera}, record.lighting, id, normal_at, albedo_at, light_at), id);
}

[[kernel]] void camera_velocity(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> texture [[texture(1)]],
    const constant Camera_velocity& record [[buffer(0)]],
    const constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 position [[thread_position_in_grid]]) {
    const uint2 id = grid_position(position, origin);
    const auto projected = [&](const uint2, const float2 at, const float depth) -> float2 { return camera_pixel(record.previous, float4(world_point(record.current, at, depth), 1.0F)).point; };
    output.write(reprojection::camera_velocity(reprojection::Depth_field<metal::texture2d<float>>{texture, record.blur.depth}, record.blur, id, projected), id);
}

[[kernel]] void camera_motion_maximum(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> velocity [[texture(1)]],
    metal::texture2d<float> texture [[texture(2)]],
    const constant Camera_motion_maximum& record [[buffer(0)]],
    const constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 position [[thread_position_in_grid]]) {
    const uint2 id = grid_position(position, origin);
    const float4 chosen = reprojection::camera_maximum(velocity, record.blur, id, 0U, 1U);
    output.write(reprojection::camera_peak(reprojection::Depth_field<metal::texture2d<float>>{texture, record.blur.depth}, id, record.blur.tile, chosen), id);
}

[[kernel]] void camera_motion_blur(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> velocity [[texture(2)]],
    metal::texture2d<float, metal::access::read> maximum [[texture(3)]],
    metal::texture2d<float> texture [[texture(4)]],
    const constant Camera_motion_blur& record [[buffer(0)]],
    const constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 position [[thread_position_in_grid]]) {
    const uint2 id = grid_position(position, origin);
    output.write(reprojection::camera_blur(source, velocity, maximum, reprojection::Depth_field<metal::texture2d<float>>{texture, record.blur.depth}, record.blur, id), id);
}
