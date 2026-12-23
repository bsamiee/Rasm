#include "graphics/effects/finishing.h"
#include "graphics/effects/viewport_operations.h"
#include "graphics/imaging/finish/reprojection.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Clip_projection {
    shader_view_camera camera;

    auto point(const uint2 size, const float2 at, const float depth) const -> float3 { return viewport::unproject(camera, size, float3(at, depth)); }

    auto ray(const uint2 size, const float2 at) const -> float3 { return viewport::view_ray(camera, size, at).direction; }

    auto project(const uint2 size, const float3 world) const -> Projected {
        const float4 projected = viewport::project(camera, size, world);
        return {projected.xy, present(projected.z, projected.w > 0.0F)};
    }

    static auto covers(const float depth) -> bool { return depth > 0.0F && depth < 1.0F; }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Depth>
[[kernel]] void depth_relight(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    Depth texture [[texture(2)]],
    metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    metal::texture2d<float, metal::access::read> albedo [[texture(4)]],
    const constant shader_view_camera& view [[buffer(0)]],
    const constant shader_relight& record [[buffer(1)]],
    const constant shader_relight_source* const lights [[buffer(2)]],
    const uint2 id [[thread_position_in_grid]]) {
    const float4 original = source.read(id);
    const auto normal_at = [&](const auto derived, const float3) { return metal::is_null_texture(normals) ? derived() : normals.read(id).xyz; };
    const auto albedo_at = [&] { return metal::is_null_texture(albedo) ? unpremultiply(original).rgb / metal::max(record.prior_illumination, FLT_MIN) : unpremultiply(albedo.read(id)).rgb; };
    output.write(reprojection::relight(
                     original, reprojection::Depth_field<Depth>{texture, record.depth}, Clip_projection{view}, record, id, normal_at, albedo_at, [&](const uint index) { return lights[index]; }),
        id);
}

INSTANTIATE_KERNEL("depth_relight", depth_relight, metal::texture2d<float>);
INSTANTIATE_KERNEL("native_depth_relight", depth_relight, metal::depth2d<float>);

template <typename Depth>
[[kernel]] void camera_velocity(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    Depth texture [[texture(1)]],
    const constant shader_view_camera& view [[buffer(0)]],
    const constant shader_camera_blur& record [[buffer(1)]],
    const uint2 id [[thread_position_in_grid]]) {
    const auto projected = [&](const uint2 size, const float2 at, const float depth) -> float2 {
        const float4 previous = record.previous * float4(Clip_projection{view}.point(size, at, depth), 1.0F);
        return previous.w > 0.0F && present(previous) ? shading::ndc_to_pixel(previous.xy / previous.w, float2(size)) : float2(NAN);
    };
    output.write(shading::flow_camera_velocity(reprojection::Depth_field<Depth>{texture, record.depth}, record, id, projected), id);
}

INSTANTIATE_KERNEL("camera_velocity", camera_velocity, metal::texture2d<float>);
INSTANTIATE_KERNEL("native_camera_velocity", camera_velocity, metal::depth2d<float>);

template <typename Depth>
[[kernel]] void camera_motion_maximum(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> velocity [[texture(1)]],
    Depth texture [[texture(2)]],
    const constant shader_camera_blur& record [[buffer(0)]],
    const uint2 id [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint lanes [[threads_per_simdgroup]]) {
    const float4 held = shading::flow_camera_maximum(velocity, record, id, lane, lanes);
    const float speed = metal::length_squared(held.xy);
    const uint winner = metal::simd_min(speed == metal::simd_max(speed) ? lane : UINT_MAX);
    const float4 chosen = metal::simd_shuffle(held, ushort(winner));
    each(0U, uint(metal::simd_is_first()), 1U, [&](const uint) { output.write(shading::flow_camera_peak(reprojection::Depth_field<Depth>{texture, record.depth}, id, record.tile, chosen), id); });
}

INSTANTIATE_KERNEL("camera_motion_maximum", camera_motion_maximum, metal::texture2d<float>);
INSTANTIATE_KERNEL("native_camera_motion_maximum", camera_motion_maximum, metal::depth2d<float>);

template <typename Depth>
[[kernel]] void camera_motion_blur(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> velocity [[texture(2)]],
    metal::texture2d<float, metal::access::read> maximum [[texture(3)]],
    Depth texture [[texture(4)]],
    const constant shader_camera_blur& record [[buffer(0)]],
    const uint2 id [[thread_position_in_grid]]) {
    output.write(shading::flow_camera_blur(source, velocity, maximum, reprojection::Depth_field<Depth>{texture, record.depth}, record, id), id);
}

INSTANTIATE_KERNEL("camera_motion_blur", camera_motion_blur, metal::texture2d<float>);
INSTANTIATE_KERNEL("native_camera_motion_blur", camera_motion_blur, metal::depth2d<float>);
