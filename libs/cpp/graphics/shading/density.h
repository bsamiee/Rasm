#pragma once

#include "primitives.h"

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef enum metal_pyramid_reduction_code : uint32_t {
    metal_pyramid_reduction_code_average,
    metal_pyramid_reduction_code_minimum,
    metal_pyramid_reduction_code_maximum
} metal_pyramid_reduction_code;

typedef struct metal_density_parameters {
    packed_float3 airlight;
    float strength;
    float minimum_transmission;
    float edge;
    float shadows;
    float highlights;
} metal_density_parameters;

static_assert(sizeof(metal_pyramid_reduction_code) == 4U && alignof(metal_pyramid_reduction_code) == 4U);
static_assert(sizeof(metal_density_parameters) == 32U && alignof(metal_density_parameters) == 4U);
static_assert(__builtin_offsetof(metal_density_parameters, airlight) == 0U && __builtin_offsetof(metal_density_parameters, strength) == 12U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "color.h"
#include "fields.h"
#include "sampling.h"

namespace shading {

constexpr metal::sampler density_pixel_sampler(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
constexpr metal::sampler density_mip_sampler(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::nearest);

template <typename Tap>
[[gnu::always_inline]] static inline auto guided_box_mean(const uint radius, const Tap tap) -> float4 {
    const float first = 0.5F - float(radius);
    const auto paired = [&](const auto& self, const float4 sum, const uint pair) -> float4 { return pair < radius ? self(self, sum + 2.0F * tap(first + 2.0F * float(pair)), pair + 1U) : sum; };
    return paired(paired, tap(float(radius)), 0U) / float(2U * radius + 1U);
}

template <typename Sample>
static inline auto guided_subpixel_mean(const float2 at, const float2 footprint, const Sample sample) -> float4 {
    const auto tap = [&](const float2 offset) { return sample(at + offset * footprint); };
    return 0.25F * (tap(float2(-1.0F, -1.0F)) + tap(float2(1.0F, -1.0F)) + tap(float2(-1.0F, 1.0F)) + tap(float2(1.0F, 1.0F)));
}

static inline auto guided_moments_sample(const float source, const float guide) -> float4 { return float4(guide, source, source * guide, guide * guide); }

static inline auto guided_regression(const float4 moments, const float tolerance) -> float4 {
    const float variance = metal::max(0.0F, moments.w - moments.x * moments.x);
    const float slope = (moments.z - moments.x * moments.y) / (variance + tolerance);
    return float4(slope, moments.y - slope * moments.x, 0.0F, 0.0F);
}

template <typename Channel>
static inline auto guided_color(const Channel channel) -> float4 {
    const float alpha = metal::saturate(channel(3U));
    return alpha > 0.0F ? float4(channel(0U), channel(1U), channel(2U), alpha) : float4(0.0F);
}

static inline auto guided_value(const float2 model, const float level) -> float { return metal::fma(model.x, level, model.y); }

template <typename Level>
[[gnu::always_inline]] static inline auto darkest_patch(const int stride, const Level level) -> float {
    const auto row = [&](const int y) { return metal::min3(level(int2(-stride, y)), level(int2(0, y)), level(int2(stride, y))); };
    return stride == 0 ? level(int2(0)) : metal::min3(row(-stride), row(0), row(stride));
}

static inline auto dark_channel_sample(const float4 color, const float3 air) -> float {
    const float3 relative = unpremultiply(color).rgb / metal::max(air, FLT_MIN);
    return color.a > 0.0F ? metal::min(1.0F, metal::min3(relative.r, relative.g, relative.b)) : 1.0F;
}

static inline auto depth_haze_veil(const float distance, const float density) -> float { return metal::isfinite(distance) && distance > 0.0F ? optical_coverage(distance * density) : 0.0F; }

static inline auto dehazed_color(const float4 source, const float haze, const float3 air, const float strength, const float minimum_transmission) -> float4 {
    const float3 rgb = unpremultiply(source).rgb;
    const float transmission = metal::clamp(1.0F - strength * metal::saturate(haze), minimum_transmission, 1.0F);
    const float3 clear = (rgb - air) / transmission + air;
    return float4(metal::max(clear, metal::min(0.0F, rgb)) * source.a, source.a);
}

static inline auto pyramid_reduced(const metal::texture2d<float, metal::access::read> source, const uint2 target, const uint2 position, const metal_pyramid_reduction_code reduction) -> float4 {
    const uint2 dimensions = texture_extent(source);
    const float2 scale = float2(dimensions) / float2(target);
    const float2 low = float2(position) * scale;
    const float2 high = low + scale;
    const uint2 first = uint2(low);
    const bool average = reduction == metal_pyramid_reduction_code_average;
    const float sign = reduction == metal_pyramid_reduction_code_minimum ? -1.0F : 1.0F;
    const auto tap = [&](const uint index) {
        const uint2 at = first + uint2(index % 3U, index / 3U);
        const float2 extent = metal::max(metal::min(float2(at) + 1.0F, high) - metal::max(float2(at), low), 0.0F);
        const float weight = metal::all(at < dimensions) ? extent.x * extent.y : 0.0F;
        return weight > 0.0F ? source.read(at) * (average ? weight : sign) : float4(average ? 0.0F : -INFINITY);
    };
    const auto combined = [&](const float4 a, const float4 b) { return average ? a + b : metal::max(a, b); };
    const float4 square = combined(combined(tap(0U), tap(1U)), combined(tap(3U), tap(4U)));
    const auto border = [&] { return combined(combined(tap(2U), tap(5U)), combined(tap(6U), combined(tap(7U), tap(8U)))); };
    const float4 reduced = metal::all(dimensions == 2U * target) ? square : combined(square, border());
    return average ? reduced / (scale.x * scale.y) : sign * reduced;
}

template <typename Tone>
static inline auto detail_band_delta(const float delta, const float local, const float gain, const Tone tone) -> float {
    constexpr float reference_steps = 7.0F;
    const float reference = metal::saturate(local) * reference_steps;
    const float edge = 1.0F - metal::smoothstep(tone.edge * 0.5F, tone.edge, metal::abs(delta));
    const auto weight = [&](const float index) { return metal::mix(tone.shadows, tone.highlights, metal::smoothstep(0.05F, 0.95F, index / reference_steps)); };
    const float weight_at = metal::mix(weight(metal::floor(reference)), weight(metal::ceil(reference)), metal::fract(reference));
    return delta * (gain - 1.0F) * edge * weight_at;
}

static inline auto detail_applied(const float4 original, const float change) -> float4 {
    const float3 rgb = original.rgb + change * original.a;
    return float4(metal::max(rgb, metal::min(0.0F, original.rgb)), original.a);
}

}

#endif
