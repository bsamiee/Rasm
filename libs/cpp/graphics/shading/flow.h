#pragma once

#include "primitives.h"

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef struct metal_depth_range {
    float discontinuity;
    float clear_value;
    float direction;
    uint32_t reserved;
} metal_depth_range;

typedef struct metal_flow_parameters {
    float shutter;
    float reach;
    uint32_t taps;
    uint32_t tile;
} metal_flow_parameters;

static_assert(sizeof(metal_depth_range) == 16U && alignof(metal_depth_range) == 4U);
static_assert(__builtin_offsetof(metal_depth_range, discontinuity) == 0U && __builtin_offsetof(metal_depth_range, reserved) == 12U);
static_assert(sizeof(metal_flow_parameters) == 16U && alignof(metal_flow_parameters) == 4U);
static_assert(__builtin_offsetof(metal_flow_parameters, shutter) == 0U && __builtin_offsetof(metal_flow_parameters, tile) == 12U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "color.h"
#include "geometry.h"
#include "hash.h"
#include "projections.h"
#include "sampling.h"

namespace shading {

constexpr metal::sampler flow_linear(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
constexpr metal::sampler flow_nearest(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::nearest);

static inline auto flow_tile_position(const uint2 id, const uint at, const uint side) -> uint2 { return id * side + uint2(at % side, at / side); }

static inline auto ycocg_encode(const float3 rgb) -> float3 {
    const float co = rgb.r - rgb.b;
    const float temp = rgb.b + 0.5F * co;
    const float cg = rgb.g - temp;
    return float3(temp + 0.5F * cg, co, cg);
}

static inline auto ycocg_decode(const float3 ycocg) -> float3 {
    const float temp = ycocg.x - 0.5F * ycocg.z;
    const float g = ycocg.z + temp;
    const float b = temp - 0.5F * ycocg.y;
    return float3(b + ycocg.y, g, b);
}

static inline auto clamp_history_aabb(const float3 history, const float3 low, const float3 high) -> float3 {
    const float3 center = 0.5F * (low + high);
    const float3 extent = metal::max(0.5F * (high - low), float3(FLT_EPSILON));
    const float3 offset = history - center;
    const float3 unit = metal::abs(offset) / extent;
    const float reach = metal::max3(unit.x, unit.y, unit.z);
    return reach > 1.0F ? center + offset / reach : history;
}

template <typename Motion>
static inline auto flow_velocity(const float2 offset, const Motion record) -> float4 {
    const float scale = metal::max(metal::abs(offset.x), metal::abs(offset.y));
    const float2 direction = offset / metal::max(scale, FLT_MIN);
    return float4(direction * metal::min(scale * record.shutter, record.reach / metal::max(metal::length(direction), FLT_MIN)), 1.0F, 0.0F);
}

template <typename Depth, typename Motion, typename Project>
static inline auto flow_camera_velocity(const Depth depth, const Motion record, const uint2 id, const Project projected) -> float4 {
#pragma METAL fp math_mode(safe)
    const float2 at = sample_position(id);
    const float center = depth(at);
    const auto motion = [&] {
        const float2 previous = projected(depth.extent(), at, center);
        return present(previous) ? flow_velocity(previous - at, record) : float4(0.0F);
    };
    return depth.covers(center) || depth.metric() ? motion() : float4(0.0F);
}

template <typename Motion>
static inline auto flow_camera_maximum(const metal::texture2d<float, metal::access::read> velocity, const Motion record, const uint2 id, const uint lane, const uint lanes) -> float4 {
    const uint2 extent = texture_extent(velocity);
    return fold(lane, record.tile * record.tile, lanes, float4(0.0F), [&](const uint step, const float4 held) __attribute__((always_inline)) {
        const uint2 at = flow_tile_position(id, step, record.tile);
        const float4 candidate = metal::all(at < extent) ? float4(velocity.read(at).xyz, float(step)) : float4(0.0F);
        return metal::length_squared(candidate.xy) > metal::length_squared(held.xy) ? candidate : held;
    });
}

template <typename Depth>
static inline auto flow_camera_peak(const Depth depth, const uint2 id, const uint side, const float4 chosen) -> float4 {
    const float distance = depth(sample_position(flow_tile_position(id, uint(chosen.w), side)));
    return float4(chosen.xy, depth.metric() && !depth.covers(distance) ? INFINITY : distance, chosen.z);
}

template <typename Depth, typename Motion>
static inline auto flow_camera_blur(const metal::texture2d<float> source,
    const metal::texture2d<float, metal::access::read> velocity,
    const metal::texture2d<float, metal::access::read> maximum,
    const Depth depth,
    const Motion record,
    const uint2 id) -> float4 {
#pragma METAL fp math_mode(safe)
    const float3 center = velocity.read(id).xyz;
    const float2 at = sample_position(id);
    const float4 original = source.sample(flow_nearest, at);
    const auto blurred = [&] {
        const auto observed = [&](const float2 point) {
            const float distance = depth(point);
            return depth.metric() && !depth.covers(distance) ? INFINITY : distance;
        };
        const float center_depth = observed(at);
        const auto tolerance = [&](const float other) {
            const float near = metal::min(center_depth, other);
            return depth.metric() && metal::isfinite(near) ? metal::max(depth.range.discontinuity, 0.08F * near) : depth.range.discontinuity;
        };
        const auto separation = [&](const float other) { return depth.metric() && !metal::isfinite(center_depth) && !metal::isfinite(other) ? 0.0F : (other - center_depth) * depth.range.direction; };
        const int2 tile = int2(id / record.tile);
        constexpr uint diameter = 3U;
        const float2 strongest = fold(0U, diameter * diameter, 1U, center.xy, [&](const uint index, const float2 held) {
            const int2 relative = int2(index % diameter, index / diameter) - int2(diameter / 2U);
            const float4 candidate = clamped(maximum, tile + relative);
            const bool visible = candidate.w > 0.0F && separation(candidate.z) <= tolerance(candidate.z);
            return visible && metal::length_squared(candidate.xy) > metal::length_squared(held) ? candidate.xy : held;
        });
        const float divergence = metal::saturate(metal::length(strongest - center.xy) / metal::max(metal::length(strongest), FLT_MIN));
        const float2 streak = metal::mix(strongest, center.xy, divergence * metal::smoothstep(0.25F, 1.5F, metal::length(center.xy)));
        const float length = metal::length(streak);
        const float desired = depth.metric() ? metal::max(8.0F, 2.0F * metal::ceil(length)) : 1.0F + metal::ceil(length);
        const uint count = desired < float(record.taps) ? uint(desired) : record.taps;
        const float jitter = depth.metric() ? unit_draws(int4(int2(id), 0, 0), 0x4D6F7469U).x : ign_dither(float2(id));
        const uint2 extent = depth.extent();
        const auto tap = [&](const float2 p, const float t) {
            const float3 sampled = clamped(velocity, int2(metal::floor(p))).xyz;
            const float other = observed(p);
            const float gap = separation(other);
            const float limit = tolerance(other);
            const float occlusion = 1.0F - metal::smoothstep(0.25F * limit, limit, metal::max(gap, 0.0F));
            const float supported = 1.0F - metal::smoothstep(0.5F, 1.5F, metal::abs(t - 0.5F) * length - metal::length(sampled.xy) * 0.5F);
            const float coverage = gap < 0.0F ? supported : metal::max(supported, 1.0F - divergence);
            return sampled.z * occlusion * coverage * (1.0F - metal::abs(2.0F * t - 1.0F) * (depth.metric() ? 0.35F : 0.5F));
        };
        const float center_weight = depth.metric() ? 1.0F / metal::max(length, 1.0F) : 1.0F;
        const auto accumulated = [&] {
            const auto sum = fold(0U, count, 1U, metal::float2x4(original * center_weight, float4(center_weight)), [&](const uint step, const metal::float2x4 held) {
                const float t = (float(step) + jitter) / float(count);
                const float2 p = at + (t - 0.5F) * streak;
                const float weight = inside_extent(p, extent) ? tap(p, t) : 0.0F;
                return weight > 0.0F ? metal::float2x4(held[0] + source.sample(flow_linear, p) * weight, held[1] + weight) : held;
            });
            return sum[0] / sum[1].x;
        };
        return !depth.metric() || length > 0.25F ? accumulated() : original;
    };
    return center.z > 0.0F && record.taps > 1U ? blurred() : original;
}

}

#endif
