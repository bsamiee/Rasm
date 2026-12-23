#include <metal_stdlib>

#include "graphics/imaging/finish/reprojection.h"
#include "graphics/imaging/grid.h"

#pragma METAL fp math_mode(safe)

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Relight_source {
    float4 location;
    float3 radiance;
    float angular_radius;
    float shadow_distance;
    float rim;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto metric_depth(const metal::texture2d<float> texture, const float discontinuity) -> reprojection::Depth_field<metal::texture2d<float>, true> {
    return {texture, {discontinuity, INFINITY, 1.0F}};
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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
    const auto normal_at = [&](const auto derived, const float3) {
        const float3 unit = sampled_normal(normals, id, record.has_normals != 0U);
        return metal::any(unit != 0.0F) ? unit : derived();
    };
    const auto albedo_at = [&] {
        const float4 base = record.has_albedo != 0U ? albedo.read(id) : float4(0.0F);
        const float3 measured = unpremultiply_translucent(original).rgb;
        return base.a > 0.0F ? unpremultiply_translucent(base).rgb : safe_div(measured, float3(record.prior_illumination), measured);
    };
    const auto light_at = [&](const uint index) -> Relight_source {
        const float4 emission = lights.read(uint2(1U, index));
        const auto light = [&] {
            const float2 shape = lights.read(uint2(2U, index)).xy;
            return Relight_source{.location = lights.read(uint2(0U, index)), .radiance = emission.xyz, .angular_radius = emission.w, .shadow_distance = shape.x, .rim = shape.y};
        };
        return metal::any(emission.rgb > 0.0F) ? light() : Relight_source{};
    };
    output.write(reprojection::relight(original, metric_depth(depth, record.discontinuity), Metric_camera::from(record.camera), record, id, normal_at, albedo_at, light_at), id);
}

[[kernel]] void camera_velocity(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> depth [[texture(1)]],
    const constant Camera_velocity& record [[buffer(0)]],
    const constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 id = grid_position(origin);
    const auto field = metric_depth(depth, record.blur.discontinuity);
    const Metric_camera current = Metric_camera::from(record.current);
    const Metric_camera prior = Metric_camera::from(record.previous);
    const auto projected = [&](const uint2 size, const float2 at, const float center) {
        const auto surface = [&] {
            const Projected hit = prior.project(size, current.point(size, at, center));
            return present(hit.point, prior.covers(hit.depth));
        };
        return field.covers(center) ? surface() : prior.project_direction(current.ray(size, at));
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
