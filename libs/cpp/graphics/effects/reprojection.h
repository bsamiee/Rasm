#pragma once

#include "graphics/effects/finishing.h"
#include "graphics/effects/lighting.h"
#include "graphics/effects/viewport_operations.h"
#include "graphics/shading/flow.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

namespace reprojection {

constexpr metal::sampler image_linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
constexpr metal::sampler image_nearest(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::nearest);

template <typename Depth>
struct Depth_field {
    Depth texture;
    shader_depth_range range;

    auto extent() const -> uint2 { return texture_extent(texture); }

    auto operator()(const float2 at) const -> float { return float4(texture.sample(image_nearest, at)).x; }

    auto covers(const float depth) const -> bool { return metal::isfinite(depth) && metal::abs(depth - range.clear) > FLT_EPSILON; }
};

template <typename Depth, typename Camera>
struct Relight_frame {
    float3 point;
    float2 pixel;
    Depth_field<Depth> depth;
    float shadow_bias;
    float facing;
    Camera camera;

    [[gnu::always_inline]] auto shadowed(const float3 direction, const float trail) const -> bool {
        const uint2 size = depth.extent();
        const auto blocked = [&](const uint step) __attribute__((always_inline)) {
            const float fraction = float(step) / 8.0F;
            const auto [pixel_at, projected_depth] = camera.project(size, point + direction * (trail * fraction * fraction));
            const auto behind = [&](const float sampled, const float projected) {
                const float separation = (projected - sampled) * depth.range.direction;
                return depth.covers(sampled) && separation > shadow_bias && separation < depth.range.discontinuity;
            };
            return camera.covers(projected_depth) && viewport::inside(pixel_at, size) && metal::length_squared(pixel_at - pixel) > 1.0F && behind(depth(pixel_at), projected_depth);
        };
        return trail > 0.0F && (blocked(1U) || blocked(2U) || blocked(3U) || blocked(4U) || blocked(5U) || blocked(6U) || blocked(7U) || blocked(8U));
    }

    [[gnu::always_inline]] auto lit(const Surface_lobes& surface, const shader_relight_source light) const -> float3 {
        const float range = light.location.w;
        const bool positioned = range > 0.0F;
        const float3 towards = positioned ? light.location.xyz - point : light.location.xyz;
        const float square = metal::length_squared(towards);
        const float distance = metal::sqrt(square);
        const float3 direction = towards / metal::max(distance, FLT_MIN);
        const float window = metal::saturate(1.0F - square / (range * range));
        const float reach = positioned ? window * window / metal::max(1.0F, square) : 1.0F;
        const float trail = positioned ? metal::min(distance, light.shadow_distance) : light.shadow_distance;
        const float3 lobe = reach > 0.0F ? lit_lobe(surface, float4(direction, light.angular_radius)) : float3(0.0F);
        const float rim = metal::mix(1.0F, (1.0F - facing) * (1.0F - facing), light.rim);
        return metal::any(lobe > 0.0F) && !shadowed(direction, trail) ? reach * rim * light.radiance * lobe : float3(0.0F);
    }
};

template <typename Depth, typename Camera, typename Normal, typename Albedo, typename Light>
static inline auto relight(
    const float4 original, const Depth_field<Depth> depth, const Camera camera, const shader_relight record, const uint2 id, const Normal normal_at, const Albedo albedo_at, const Light light_at)
    -> float4 {
    const float2 at = viewport::sample_position(id);
    const float center = depth(at);
    const auto illuminated = [&] {
        const auto neighbor = [&](const float2 step) {
            const float value = depth(at + step);
            return float2(value, depth.covers(value) ? metal::abs(value - center) : INFINITY);
        };
        const float2 x(1.0F, 0.0F);
        const float2 west = neighbor(-x);
        const float2 east = neighbor(x);
        const float2 north = neighbor(-x.yx);
        const float2 south = neighbor(x.yx);
        const float2 nearest = float2(metal::min(west.y, east.y), metal::min(north.y, south.y));
        const auto shaded = [&] {
            const uint2 size = depth.extent();
            const auto point_at = [&](const float2 step, const float value) { return camera.point(size, at + step, value); };
            const float3 point = point_at(float2(0.0F), center);
            const float3 facing_view = -record.depth.direction * camera.direction(size, at);
            const auto derived = [&] {
                const float3 across = west.y < east.y ? point - point_at(-x, west.x) : point_at(x, east.x) - point;
                const float3 down = north.y < south.y ? point - point_at(-x.yx, north.x) : point_at(x.yx, south.x) - point;
                return metal::cross(down, across);
            };
            const float3 axis = safe_normalize(normal_at(derived));
            const float3 normal = metal::dot(axis, facing_view) < 0.0F ? -axis : axis;
            const float3 base = albedo_at();
            const Surface_lobes surface =
                surface_lobes({normal, viewport::across(normal), metal::saturate(base), facing_view, record.roughness, 0.0F, 0.0F, 0.0F, 1.0F, 0.0F, float4(0.0F, 1.0F, 1.0F, 0.0F)});
            const Relight_frame<Depth, Camera> frame{point, at, depth, record.shadow_bias, metal::saturate(metal::dot(normal, facing_view)), camera};
            const auto gathered = [&](const auto& self, const uint index, const float4 sum) -> float4 {
                return index < record.lights ? self(self, index + 1U, sum + float4(frame.lit(surface, light_at(index)), 0.0F)) : sum;
            };
            const float jump = metal::max(metal::max(west.y, east.y), metal::max(north.y, south.y));
            const float edge = 1.0F - metal::smoothstep(0.5F * record.depth.discontinuity, record.depth.discontinuity, jump);
            return original + edge * original.a * gathered(gathered, 0U, float4(0.0F));
        };
        return metal::all(nearest < record.depth.discontinuity) ? shaded() : original;
    };
    return original.a > 0.0F && depth.covers(center) ? illuminated() : original;
}

template <typename Depth, typename Motion, typename Project>
static inline auto camera_velocity(const Depth_field<Depth> depth, const Motion record, const uint2 id, const Project projected) -> float4 {
    return shading::flow_camera_velocity(depth, record, id, projected);
}

static inline auto tile_position(const uint2 id, const uint at, const uint side) -> uint2 { return shading::flow_tile_position(id, at, side); }

template <typename Motion>
static inline auto camera_maximum(const metal::texture2d<float, metal::access::read> velocity, const Motion record, const uint2 id, const uint lane, const uint lanes) -> float4 {
    return shading::flow_camera_maximum(velocity, record, id, lane, lanes);
}

template <typename Depth>
static inline auto camera_peak(const Depth_field<Depth> depth, const uint2 id, const uint side, const float4 chosen) -> float4 {
    return shading::flow_camera_peak(depth, id, side, chosen);
}

template <typename Depth, typename Motion>
static inline auto camera_blur(const metal::texture2d<float> source,
    const metal::texture2d<float, metal::access::read> velocity,
    const metal::texture2d<float, metal::access::read> maximum,
    const Depth_field<Depth> depth,
    const Motion record,
    const uint2 id) -> float4 {
    return shading::flow_camera_blur(source, velocity, maximum, depth, record, id);
}

}
