#pragma once

#ifdef __METAL_VERSION__
#include "../shading/color.h"
#include "../shading/hash.h"
#include "../shading/perceptual.h"
#include "../shading/primitives.h"

namespace color_match {

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
constexpr constant float span = 1.25F;

static inline auto axis(const uint round, const uint seed) -> float3 {
    const float2 random = unit_draws(pcg(uint3(seed, round, 193U))).xy;
    const float height = 2.0F * random.x - 1.0F;
    return float3(metal::precise::sqrt((1.0F - height) * (1.0F + height)) * bearing(2.0F * M_PI_F * random.y), height);
}

static inline auto coordinate(const float projection) -> float { return metal::saturate(0.5F + 0.5F * (projection / span)); }

static inline auto bin_of(const float3 rgb, const float3 direction, const uint bins) -> uint { return metal::min(bins - 1U, uint(coordinate(metal::dot(rgb_to_oklab(rgb), direction)) * float(bins))); }

template <typename Lookup>
static inline auto sampled(const float2 uv, const metal::texture2d<float> source, const Lookup& lookup) -> float4 {
    const float4 straight = unpremultiply(source.sample(linear, uv));
    return float4(lookup(straight.rgb), straight.a);
}

static inline auto sample_point(const uint2 at, const uint2 extent, const uint seed) -> float2 { return (float2(at) + unit_draws(pcg(uint3(at, seed))).xy) / float2(extent); }

static inline auto weight(const float alpha) -> uint { return uint(metal::round(metal::saturate(alpha) * 255.0F)); }

template <typename Cumulative>
static inline auto correction(const uint id, const uint bins, const Cumulative& cumulative) -> float {
    const float2 totals = cumulative(bins - 1U);
    const float original = (float(id) + 0.5F) / float(bins);
    const auto quantile = [&] {
        const float held = (id > 0U ? cumulative(id - 1U).x : 0.0F) + cumulative(id).x;
        const float target = metal::saturate(0.5F * held / totals.x) * totals.y;
        const uint bin = partition_point(0U, bins - 1U, [&](const uint at) {
            const float rank = cumulative(at).y;
            return rank == 0.0F || rank < target;
        });
        const float before = bin > 0U ? cumulative(bin - 1U).y : 0.0F;
        const float through = cumulative(bin).y;
        const float fraction = through > before ? metal::saturate((target - before) / (through - before)) : 0.0F;
        return (float(bin) + fraction) / float(bins);
    };
    return metal::all(totals > 0.0F) ? 2.0F * span * (quantile() - original) : 0.0F;
}

static inline auto remapped(const float3 rgb, const float3 direction, const metal::texture2d<float> curve, const float adaptation) -> float3 {
    const float3 lab = rgb_to_oklab(rgb);
    const float correction = curve.sample(linear, float2(coordinate(metal::dot(lab, direction)), 0.5F)).r;
    return oklab_to_rgb(lab + adaptation * correction * direction);
}

template <typename Read>
static inline auto smoothed(const uint3 id, const int last, const Read& read) -> float3 {
    const float scale = 1.0F / float(last);
    const auto correction = [&](const int3 offset) {
        const uint3 node = uint3(metal::clamp(int3(id) + offset, 0, last));
        return read(node) - float3(node) * scale;
    };
    const auto pair = [&](const int3 step) { return correction(step) + correction(-step); };
    const float3 smooth = correction(int3(0)) * 0.5F + (pair(int3(1, 0, 0)) + pair(int3(0, 1, 0)) + pair(int3(0, 0, 1))) / 12.0F;
    return float3(id) * scale + smooth;
}

template <typename Lookup>
static inline auto applied(const float4 source, const float amount, const Lookup& lookup) -> float4 {
    const float3 domain = metal::saturate(unpremultiply(source).rgb);
    return float4(source.rgb + source.a * amount * (metal::saturate(lookup(domain)) - domain), source.a);
}

}
#endif
