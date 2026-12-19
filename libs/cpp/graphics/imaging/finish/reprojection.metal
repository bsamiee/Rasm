#include <metal_stdlib>

#include "graphics/effects/reprojection.h"
#include "graphics/imaging/finish/reprojection.h"
#include "graphics/imaging/grid.h"

#pragma METAL fp math_mode(safe)

// --- [MODELS] --------------------------------------------------------------------------

namespace {

inline auto metric_depth(const metal::texture2d<float> texture, const float discontinuity) -> reprojection::Depth_field<metal::texture2d<float>, true> {
    return {texture, {discontinuity, INFINITY, 1.0F}};
}

struct Metric_projection {
    metal_camera_parameters camera;

    auto point(const uint2, const float2 at, const float depth) const -> float3 { return world_point(camera, at, depth); }

    auto ray(const uint2, const float2 at) const -> float3 { return safe_normalize((transform(camera.view_to_world) * float4(direction(camera.lens, window_of(camera.lens), at), 0.0F)).xyz); }

    auto project(const uint2, const float3 world) const -> Projected { return camera_pixel(camera, float4(world, 1.0F)); }

    static auto covers(const float depth) -> bool { return depth > 0.0F; }
};

}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void depth_relight(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float> depth [[texture(2)]],
    metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    metal::texture2d<float, metal::access::read> albedo [[texture(4)]],
    metal::texture2d<float, metal::access::read> lights [[texture(5)]],
    const constant Depth_relight& record [[buffer(0)]],
    const constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 id = grid_position(origin);
    const float4 original = source.read(id);
    const auto normal_at = [&](const auto derived, const float3 facing) {
        const float3 unit = sampled_normal(normals, id, record.has_normals != 0U);
        return metal::length_squared(unit) > 0.0F && metal::abs(metal::dot(unit, facing)) > 0.02F ? unit : derived();
    };
    const auto albedo_at = [&] { return record.has_albedo != 0U ? unpremultiply(albedo.read(id)).rgb : unpremultiply(original).rgb / record.prior_illumination; };
    const auto light_at = [&](const uint index) -> shader_relight_source {
        const float4 emission = lights.read(uint2(1U, index));
        const float2 shape = lights.read(uint2(2U, index)).xy;
        return {.location = lights.read(uint2(0U, index)), .radiance = emission.xyz, .angular_radius = emission.w, .shadow_distance = shape.x, .rim = shape.y};
    };
    output.write(reprojection::relight(original, metric_depth(depth, record.discontinuity), Metric_projection{record.camera}, record, id, normal_at, albedo_at, light_at), id);
}

[[kernel]] void camera_velocity(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> depth [[texture(1)]],
    const constant Camera_velocity& record [[buffer(0)]],
    const constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 id = grid_position(origin);
    const auto field = metric_depth(depth, record.blur.discontinuity);
    const Metric_projection current{record.current};
    const auto projected = [&](const uint2 size, const float2 at, const float center) {
        const Projected previous = field.covers(center) ? camera_pixel(record.previous, float4(current.point(size, at, center), 1.0F)) : distant(record.previous, current.ray(size, at));
        return present(previous.point, previous.depth > 0.0F);
    };
    output.write(shading::flow_camera_velocity(field, record.blur, id, projected), id);
}

[[kernel]] void camera_motion_maximum(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> velocity [[texture(1)]],
    metal::texture2d<float> depth [[texture(2)]],
    const constant Camera_blur& blur [[buffer(0)]],
    const constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 id = grid_position(origin);
    output.write(shading::flow_camera_peak(metric_depth(depth, blur.discontinuity), id, blur.tile, shading::flow_camera_maximum(velocity, blur, id, 0U, 1U)), id);
}

[[kernel]] void camera_motion_blur(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> velocity [[texture(2)]],
    metal::texture2d<float, metal::access::read> maximum [[texture(3)]],
    metal::texture2d<float> depth [[texture(4)]],
    const constant Camera_blur& blur [[buffer(0)]],
    const constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 id = grid_position(origin);
    output.write(shading::flow_camera_blur(source, velocity, maximum, metric_depth(depth, blur.discontinuity), blur, id), id);
}
