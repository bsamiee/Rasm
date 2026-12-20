#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/color.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

namespace enhancement {

// --- [TYPES] ----------------------------------------------------------------------------

enum class Pyramid_reduction : uint { average, minimum, maximum };

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr metal::sampler pixel_sampler(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
constexpr metal::sampler mip_sampler(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::nearest);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FOOTPRINT]

template <typename Value, typename Step>
static inline auto footprint_axis(const uint pixel, const uint length, const uint2 sizes, const Value initial, const Step step) -> Value {
    struct Interval {
        uint2 texels;
        float through;
        Value sum;
    };

    const uint2 lower = pixel * sizes;
    const uint2 first = lower / length;
    const uint2 boundaries = (lower + sizes - 1U) / length - first;
    const uint segments = 1U + (sizes.x == sizes.y ? boundaries.x : boundaries.x + boundaries.y);
    return fold(
        0U,
        segments,
        1U,
        Interval{first, 0.0F, initial},
        [&](const uint, const Interval held) {
            const float2 ends = float2((held.texels + 1U) * length - lower) / float2(sizes);
            const float next = metal::min3(ends.x, ends.y, 1.0F);
            return Interval{held.texels + uint2(ends <= next), next, step(held.sum, held.texels, next - held.through)};
        },
        [](const Interval held) { return held.through < 1.0F; })
        .sum;
}

template <typename Value, typename Step>
static inline auto footprint(const uint2 position, const uint2 target, const uint2 source, const uint2 guide, const Value initial, const Step step) -> Value {
    return footprint_axis(position.y, target.y, uint2(source.y, guide.y), initial, [&](const Value held, const uint2 rows, const float height) {
        return footprint_axis(position.x, target.x, uint2(source.x, guide.x), held, [&](const Value sum, const uint2 columns, const float width) {
            return step(sum, uint2(columns.x, rows.x), uint2(columns.y, rows.y), width * height);
        });
    });
}

// --- [GUIDED_FILTER]

template <typename Luminance>
static inline auto guided_moments(const metal::texture2d<float, metal::access::write> output,
    const metal::texture2d<float> input,
    const metal::texture2d<float> guide,
    const uint2 position,
    const uint rows,
    const uint channels,
    const bool external,
    const Luminance luminance) -> void {
    const uint2 extent(output.get_width(), rows);
    const uint2 source = texture_extent(input);
    const uint2 guidance = external ? texture_extent(guide) : source;
    const auto moments = [&](const uint2 at, const uint2 guided) {
        const float4 pixel = input.read(at);
        const float level = luminance(external ? guide.read(guided) : pixel);
        return metal::float3x4(pixel, pixel * level, float4(level, level * level, 0.0F, 0.0F));
    };
    const auto accumulate = [&](const metal::float3x4 sum, const uint2 at, const uint2 guided, const float area) { return sum + moments(at, guided) * area; };
    const auto mean = metal::all(source == extent && guidance == extent) ? moments(position, position)
                                                                        : footprint(position, extent, source, guidance, metal::float3x4(0.0F), accumulate);
    const auto write = [&](const auto... band) { (output.write(float4(mean[2].x, mean[0][band], mean[1][band], mean[2].y), position + uint2(0U, band * rows)), ...); };
    channels == 1U ? write(0U) : write(0U, 1U, 2U, 3U);
}

static inline auto guided_average(const metal::texture2d<float> input, const uint2 at, const uint rows, const uint radius, const float2 step, const float tolerance) -> float4 {
    const float row = float(at.y / rows * rows);
    const float2 first(0.5F, row + 0.5F);
    const float2 last(float(input.get_width()) - 0.5F, row + float(rows) - 0.5F);
    const float2 center = float2(at) + 0.5F;
    const auto tap = [&](const float offset) __attribute__((always_inline)) { return input.sample(pixel_sampler, metal::clamp(center + step * offset, first, last)); };
    const float first_pair = 0.5F - float(radius);
    const float4 sum = fold(0U, radius, 1U, tap(float(radius)), [&](const uint pair, const float4 held) { return held + 2.0F * tap(first_pair + 2.0F * float(pair)); });
    const float4 mean = sum / float(2U * radius + 1U);
    const auto fitted = [&] {
        const float variance = metal::max(0.0F, metal::fma(-mean.x, mean.x, mean.w));
        const float slope = metal::fma(-mean.x, mean.y, mean.z) / (variance + tolerance);
        return float4(slope, metal::fma(-slope, mean.x, mean.y), 0.0F, 0.0F);
    };
    return tolerance > 0.0F ? fitted() : mean;
}

static inline auto guided_reconstruction(const metal::texture2d<float> fitted, const uint2 position, const uint2 extent, const uint rows, const uint channels, const float level) -> float4 {
    const float2 low = (float2(position) + 0.5F) / float2(extent) * float2(fitted.get_width(), rows);
    const float row = metal::clamp(low.y, 0.5F, float(rows) - 0.5F);
    const auto channel = [&](const uint band) {
        const float2 model = fitted.sample(pixel_sampler, float2(low.x, row + float(band * rows))).xy;
        return metal::fma(model.x, level, model.y);
    };
    const auto color = [&] {
        const float alpha = channel(3U);
        const float share = 1.0F / metal::max(alpha, 1.0F);
        return alpha > 0.0F ? float4(float3(channel(0U), channel(1U), channel(2U)) * share, metal::min(alpha, 1.0F)) : float4(0.0F);
    };
    return channels == 1U ? float4(channel(0U), 0.0F, 0.0F, 1.0F) : color();
}

// --- [DEHAZE]

template <typename Level>
[[gnu::always_inline]] static inline auto darkest(const int stride, const Level level) -> float {
    const auto row = [&](const int y) { return metal::min3(level(int2(-stride, y)), level(int2(0, y)), level(int2(stride, y))); };
    return stride == 0 ? level(int2(0)) : metal::min3(row(-stride), row(0), row(stride));
}

static inline auto dark_channel(const float4 color, const float3 air) -> float {
    const float3 relative = color.rgb / metal::max(air, FLT_MIN);
    return color.a > 0.0F ? metal::saturate(metal::min3(relative.r, relative.g, relative.b) / color.a) : 1.0F;
}

static inline auto depth_haze(const float distance, const float density) -> float { return surface_depth(distance) ? optical_coverage(distance * density) : 0.0F; }

static inline auto dehazed(const float4 source, const float haze, const float3 air, const float strength, const float minimum_transmission) -> float4 {
    const float veil = metal::max(strength * metal::saturate(haze), 0.0F);
    const auto recovered = [&] {
        const float gain = metal::min(veil, 1.0F - minimum_transmission) / metal::max(1.0F - veil, minimum_transmission);
        const float3 clear = metal::fma(source.rgb - source.a * air, float3(gain), source.rgb);
        return float4(metal::max(clear, metal::min(0.0F, source.rgb)), source.a);
    };
    return source.a > 0.0F && veil > 0.0F && minimum_transmission < 1.0F ? recovered() : source;
}

// --- [DETAIL_PYRAMID]

static inline auto pyramid_reduced(const metal::texture2d<float, metal::access::read> source, const uint2 target, const uint2 position, const Pyramid_reduction reduction) -> float4 {
    const uint2 dimensions = texture_extent(source);
    const bool average = reduction == Pyramid_reduction::average;
    const float sign = reduction == Pyramid_reduction::minimum ? -1.0F : 1.0F;
    const auto combined = [&](const float4 a, const float4 b) { return average ? a + b : metal::max(a, b); };
    const auto halved = [&] {
        const auto tap = [&](const uint x, const uint y) { return sign * source.read(2U * position + uint2(x, y)); };
        return (average ? 0.25F : sign) * combined(combined(tap(0U, 0U), tap(1U, 0U)), combined(tap(0U, 1U), tap(1U, 1U)));
    };
    const auto area = [&] {
        return sign * footprint(position, target, dimensions, dimensions, float4(average ? 0.0F : -INFINITY),
            [&](const float4 sum, const uint2 at, const uint2, const float weight) { return combined(sum, source.read(at) * (average ? weight : sign)); });
    };
    return metal::all(dimensions == target) ? source.read(position) : metal::all(dimensions == 2U * target) ? halved() : area();
}

template <typename Tone>
static inline auto detail_band(const float delta, const float local, const float gain, const Tone tone) -> float {
    constexpr float reference_steps = 7.0F;
    const float reference = metal::saturate(local) * reference_steps;
    const float edge = 1.0F - metal::smoothstep(tone.edge * 0.5F, tone.edge, metal::abs(delta));
    const auto weight = [&](const float index) { return metal::mix(tone.shadows, tone.highlights, metal::smoothstep(0.05F, 0.95F, index / reference_steps)); };
    const float weight_at = metal::mix(weight(metal::floor(reference)), weight(metal::ceil(reference)), metal::fract(reference));
    return delta * (gain - 1.0F) * edge * weight_at;
}

static inline auto detailed(const float4 original, const float change) -> float4 {
    const float3 rgb = original.rgb + change * original.a;
    return float4(metal::max(rgb, metal::min(0.0F, original.rgb)), original.a);
}

}

#endif
