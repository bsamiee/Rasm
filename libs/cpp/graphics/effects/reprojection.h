#pragma once

#include "graphics/effects/finishing.h"
#include "graphics/effects/lighting.h"
#include "graphics/effects/viewport_operations.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace reprojection {

constexpr metal::sampler image_linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
constexpr metal::sampler image_nearest(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::nearest);

// --- [MODELS] --------------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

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
                if (index >= record.lights) {
                    return sum;
                }
                [[clang::musttail]] return self(self, index + 1U, sum + float4(frame.lit(surface, light_at(index)), 0.0F));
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
    const uint2 size = depth.extent();
    const float2 at = viewport::sample_position(id);
    const float center = depth(at);
    const auto motion = [&] {
        const float2 previous = projected(size, at, center);
        const float2 offset = record.shutter * (previous - at);
        return present(previous) ? float4(offset * metal::min(1.0F, record.reach / metal::max(metal::length(offset), FLT_MIN)), 1.0F, 0.0F) : float4(0.0F);
    };
    return depth.covers(center) ? motion() : float4(0.0F);
}

static inline auto tile_position(const uint2 id, const uint at, const uint side) -> uint2 { return id * side + uint2(at % side, at / side); }

template <typename Motion>
static inline auto camera_maximum(const metal::texture2d<float, metal::access::read> velocity, const Motion record, const uint2 id, const uint lane, const uint lanes) -> float4 {
    const uint2 extent = texture_extent(velocity);
    const uint count = record.tile * record.tile;
    const auto texel = [&](const uint step) { return tile_position(id, step, record.tile); };
    const auto fastest = [&](const auto& self, const float4 held, const uint step) -> float4 {
        if (step >= count) {
            return held;
        }
        const uint2 at = texel(step);
        const float4 candidate = metal::all(at < extent) ? float4(velocity.read(at).xyz, float(step)) : float4(0.0F);
        [[clang::musttail]] return self(self, metal::length_squared(candidate.xy) > metal::length_squared(held.xy) ? candidate : held, step + lanes);
    };
    return fastest(fastest, float4(0.0F), lane);
}

template <typename Depth>
static inline auto camera_peak(const Depth_field<Depth> depth, const uint2 id, const uint side, const float4 chosen) -> float4 {
    return float4(chosen.xy, depth(viewport::sample_position(tile_position(id, uint(chosen.w), side))), chosen.z);
}

template <typename Depth, typename Motion>
static inline auto camera_blur(const metal::texture2d<float> source,
    const metal::texture2d<float, metal::access::read> velocity,
    const metal::texture2d<float, metal::access::read> maximum,
    const Depth_field<Depth> depth,
    const Motion record,
    const uint2 id) -> float4 {
    const float3 center = velocity.read(id).xyz;
    const float2 at = viewport::sample_position(id);
    const float4 original = source.sample(image_nearest, at);
    const auto blurred = [&] {
        const float center_depth = depth(at);
        const int2 tile = int2(id / record.tile);
        const auto strongest_of = [&](const auto& self, const float2 held, const uint step) -> float2 {
            const float4 candidate = clamped(maximum, tile + int2(int(step % 3U) - 1, int(step / 3U) - 1));
            const bool visible = candidate.w > 0.0F && (candidate.z - center_depth) * record.depth.direction <= record.depth.discontinuity;
            const float2 selected = visible && metal::length_squared(candidate.xy) > metal::length_squared(held) ? candidate.xy : held;
            if (step == 8U) {
                return selected;
            }
            [[clang::musttail]] return self(self, selected, step + 1U);
        };
        const float2 strongest = strongest_of(strongest_of, center.xy, 0U);
        const float divergence = metal::saturate(metal::length(strongest - center.xy) / metal::max(metal::length(strongest), FLT_MIN));
        const float2 streak = metal::mix(strongest, center.xy, divergence * metal::smoothstep(0.25F, 1.5F, metal::length(center.xy)));
        const uint count = metal::min(record.taps, 1U + uint(metal::ceil(metal::length(streak))));
        const float jitter = ign_dither(float2(id));
        const uint2 extent = depth.extent();
        const auto tap = [&](const float2 p, const float t) {
            const float3 sampled = clamped(velocity, int2(metal::floor(p))).xyz;
            const float separation = (depth(p) - center_depth) * record.depth.direction;
            const float occlusion = 1.0F - metal::smoothstep(0.25F * record.depth.discontinuity, record.depth.discontinuity, metal::max(separation, 0.0F));
            const float supported = 1.0F - metal::smoothstep(0.5F, 1.5F, metal::length(p - at) - metal::length(sampled.xy) * 0.5F);
            const float coverage = separation < 0.0F ? supported : metal::max(supported, 1.0F - divergence);
            return sampled.z * occlusion * coverage * (1.0F - metal::abs(2.0F * t - 1.0F) * 0.5F);
        };
        const auto accumulated = [&](const auto& self, const float4 color, const float total, const uint step) -> float4 {
            const float t = (float(step) + jitter) / float(count);
            const float2 p = at + (t - 0.5F) * streak;
            const float weight = viewport::inside(p, extent) ? tap(p, t) : 0.0F;
            const float4 gathered = weight > 0.0F ? color + source.sample(image_linear, p) * weight : color;
            if (step + 1U >= count) {
                return gathered / (total + weight);
            }
            [[clang::musttail]] return self(self, gathered, total + weight, step + 1U);
        };
        return accumulated(accumulated, original, 1.0F, 0U);
    };
    return center.z > 0.0F && record.taps > 1U ? blurred() : original;
}

}
