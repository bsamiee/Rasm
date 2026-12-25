#pragma once

#ifdef __METAL_VERSION__
#include "../../shading/color.h"
#include "../../shading/hash.h"
#include "../../shading/perceptual.h"
#include "../../shading/primitives.h"
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Transport_parameters {
    simd_uint2 samples;
    uint32_t bins;
    uint32_t round;
    uint32_t seed;
    float adaptation;
} Transport_parameters;

static_assert(sizeof(Transport_parameters) == 24U && alignof(Transport_parameters) == 8U);

#ifdef __METAL_VERSION__
namespace transport {

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
constexpr constant float span = 1.25F;

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto axis(const uint round, const uint seed) -> float3 {
    const float2 random = unit_draws(pcg(uint3(seed, round, 193U))).xy;
    const float height = 2.0F * random.x - 1.0F;
    return float3(metal::precise::sqrt((1.0F - height) * (1.0F + height)) * bearing(math_tau * random.y), height);
}

static inline auto sample_point(const uint2 at, const uint2 extent, const uint seed) -> float2 { return (float2(at) + unit_draws(pcg(uint3(at, seed))).xy) / float2(extent); }

template <typename Lookup>
static inline auto sampled(const float2 uv, const metal::texture2d<float> source, const Lookup& lookup) -> float4 {
    const float4 straight = unpremultiply(source.sample(linear, uv));
    return straight.a > 0.0F ? float4(lookup(straight.rgb), straight.a) : float4(0.0F);
}

static inline auto weight(const float alpha) -> uint { return uint(metal::round(metal::saturate(alpha) * 255.0F)); }

static inline auto coordinate(const float projection) -> float { return metal::saturate(0.5F + 0.5F * (projection / span)); }

static inline auto bin_of(const float3 rgb, const float3 direction, const uint bins) -> uint { return metal::min(bins - 1U, uint(coordinate(metal::dot(rgb_to_oklab(rgb), direction)) * float(bins))); }

template <typename Cumulative>
static inline auto correction(const uint id, const uint bins, const Cumulative& cumulative) -> float {
    const float2 totals = cumulative(bins - 1U);
    const float original = (float(id) + 0.5F) / float(bins);
    const auto quantile = [&] {
        const float previous = id > 0U ? cumulative(id - 1U).x : 0.0F;
        const float rank = 0.5F * (previous + cumulative(id).x);
        const float target = metal::min(rank * (totals.y / totals.x), totals.y);
        const uint bin = partition_point(0U, bins - 1U, [&](const uint at) { return cumulative(at).y < target; });
        const float through = cumulative(bin).y;
        const auto interpolated = [&] {
            const float before = bin > 0U ? cumulative(bin - 1U).y : 0.0F;
            return (float(bin) + (target - before) / (through - before)) / float(bins);
        };
        const auto gap = [&] {
            const uint end = partition_point(bin + 1U, bins, [&](const uint at) { return cumulative(at).y <= target; });
            return metal::clamp(original, target > 0.0F ? float(bin + 1U) / float(bins) : 0.0F, float(end) / float(bins));
        };
        return through > target ? interpolated() : gap();
    };
    return metal::all(totals > 0.0F) ? 2.0F * span * (quantile() - original) : 0.0F;
}

static inline auto remapped(const float3 rgb, const float3 direction, const metal::texture2d<float> curve, const float adaptation) -> float3 {
    const auto shifted = [&] {
        const float3 lab = rgb_to_oklab(rgb);
        const float correction = curve.sample(linear, float2(coordinate(metal::dot(lab, direction)), 0.5F)).r * adaptation;
        return correction != 0.0F ? oklab_to_rgb(lab + correction * direction) : rgb;
    };
    return adaptation != 0.0F ? shifted() : rgb;
}

template <typename Read>
static inline auto smoothed(const uint3 id, const int last, const Read& read) -> float3 {
    const float3 center = read(id);
    const auto filtered = [&] {
        const int3 point = int3(id);
        const auto history = [&](const int3 offset) {
            const int3 node = point + offset;
            return metal::all(node >= 0 && node <= last) ? read(uint3(node)) - center : float3(0.0F);
        };
        const auto pair = [&](const int3 step) { return history(step) + history(-step); };
        const float3 excess = (float3(point == 0) - float3(point == last)) / float(last);
        return center + (pair(int3(1, 0, 0)) + pair(int3(0, 1, 0)) + pair(int3(0, 0, 1)) - excess) / 12.0F;
    };
    return last > 0 ? filtered() : center;
}

static inline auto looked_up(const metal::texture3d<float> table, const float3 color) -> float3 {
    const float side = float(table.get_width());
    return table.sample(linear, (metal::saturate(color) * (side - 1.0F) + 0.5F) / side).rgb;
}

}
#endif
