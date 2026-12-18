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

static inline auto simd_fastest_velocity(const float4 candidate) -> float4 {
    const auto faster = [](const float4 left, const float4 right) { return metal::length_squared(right.xy) > metal::length_squared(left.xy) ? right : left; };
    const float4 s1 = faster(candidate, metal::simd_shuffle_xor(candidate, ushort(1U)));
    const float4 s2 = faster(s1, metal::simd_shuffle_xor(s1, ushort(2U)));
    const float4 s4 = faster(s2, metal::simd_shuffle_xor(s2, ushort(4U)));
    const float4 s8 = faster(s4, metal::simd_shuffle_xor(s4, ushort(8U)));
    return faster(s8, metal::simd_shuffle_xor(s8, ushort(16U)));
}

template <typename Depth, typename Motion, typename Project>
static inline auto flow_camera_velocity(const Depth depth, const Motion record, const uint2 id, const Project projected) -> float4 {
    const uint2 size = depth.extent();
    const float2 at = sample_position(id);
    const float center = depth(at);
    const auto motion = [&] {
        const float2 previous = projected(size, at, center);
        const float2 offset = record.shutter * (previous - at);
        return present(previous) ? float4(offset * metal::min(1.0F, record.reach / metal::max(metal::length(offset), FLT_MIN)), 1.0F, 0.0F) : float4(0.0F);
    };
    return depth.covers(center) ? motion() : float4(0.0F);
}

template <typename Motion>
static inline auto flow_camera_maximum(const metal::texture2d<float, metal::access::read> velocity, const Motion record, const uint2 id, const uint lane, const uint lanes) -> float4 {
    const uint2 extent = texture_extent(velocity);
    const uint count = record.tile * record.tile;
    const auto texel = [&](const uint step) { return flow_tile_position(id, step, record.tile); };
    const auto fastest = [&](const auto& self, const float4 held, const uint step) -> float4 {
        const auto faster = [&] {
            const uint2 at = texel(step);
            const float4 candidate = metal::all(at < extent) ? float4(velocity.read(at).xyz, float(step)) : float4(0.0F);
            return metal::length_squared(candidate.xy) > metal::length_squared(held.xy) ? candidate : held;
        };
        return step < count ? self(self, faster(), step + lanes) : held;
    };
    return fastest(fastest, float4(0.0F), lane);
}

template <typename Depth>
static inline auto flow_camera_peak(const Depth depth, const uint2 id, const uint side, const float4 chosen) -> float4 {
    return float4(chosen.xy, depth(sample_position(flow_tile_position(id, uint(chosen.w), side))), chosen.z);
}

template <typename Depth, typename Motion>
static inline auto flow_camera_blur(const metal::texture2d<float> source,
    const metal::texture2d<float, metal::access::read> velocity,
    const metal::texture2d<float, metal::access::read> maximum,
    const Depth depth,
    const Motion record,
    const uint2 id) -> float4 {
    const float3 center = velocity.read(id).xyz;
    const float2 at = sample_position(id);
    const float4 original = source.sample(flow_nearest, at);
    const auto blurred = [&] {
        const float center_depth = depth(at);
        const int2 tile = int2(id / record.tile);
        const auto strongest_of = [&](const auto& self, const float2 held, const uint step) -> float2 {
            const float4 candidate = clamped(maximum, tile + int2(int(step % 3U) - 1, int(step / 3U) - 1));
            const bool visible = candidate.w > 0.0F && (candidate.z - center_depth) * record.depth.direction <= record.depth.discontinuity;
            const float2 selected = visible && metal::length_squared(candidate.xy) > metal::length_squared(held) ? candidate.xy : held;
            return step < 8U ? self(self, selected, step + 1U) : selected;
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
            const float weight = inside_extent(p, extent) ? tap(p, t) : 0.0F;
            const float4 gathered = weight > 0.0F ? color + source.sample(flow_linear, p) * weight : color;
            return step + 1U < count ? self(self, gathered, total + weight, step + 1U) : gathered / (total + weight);
        };
        return accumulated(accumulated, original, 1.0F, 0U);
    };
    return center.z > 0.0F && record.taps > 1U ? blurred() : original;
}

}

#endif
