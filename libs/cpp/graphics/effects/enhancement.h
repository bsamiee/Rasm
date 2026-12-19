#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/color.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

namespace enhancement {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr metal::sampler pixel_sampler(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
constexpr metal::sampler mip_sampler(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::nearest);

// --- [OPERATIONS] ----------------------------------------------------------------------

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
    const float2 pixel = 1.0F / float2(extent);
    const float2 at = (float2(position) + 0.5F) * pixel;
    const auto tap = [&](const float2 uv) {
        const float4 source = input.sample(mip_sampler, uv);
        const float level = luminance(external ? guide.sample(mip_sampler, uv) : source);
        return metal::float3x4(source, source * level, float4(level, level * level, 0.0F, 0.0F));
    };
    const bool aligned = metal::all(texture_extent(input) == extent) && (!external || metal::all(texture_extent(guide) == extent));
    const auto row = [&](const float y) { return tap(at + 0.25F * pixel * float2(-1.0F, y)) + tap(at + 0.25F * pixel * float2(1.0F, y)); };
    const auto mean = aligned ? tap(at) : 0.25F * (row(-1.0F) + row(1.0F));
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
        const float alpha = metal::saturate(channel(3U));
        return alpha > 0.0F ? float4(channel(0U), channel(1U), channel(2U), alpha) : float4(0.0F);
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
    return source.a <= 0.0F ? float4(0.0F, 0.0F, 0.0F, source.a) : veil > 0.0F && minimum_transmission < 1.0F ? recovered() : source;
}

// --- [DETAIL_PYRAMID]

enum class Pyramid_reduction : uint { average, minimum, maximum };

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
        const uint2 low = position * dimensions;
        const uint2 high = low + dimensions;
        const uint2 first = low / target;
        const uint2 end = (high - 1U) / target + 1U;
        const auto overlap = [&](const uint2 at) { return metal::min((at + 1U) * target, high) - metal::max(at * target, low); };
        const float4 initial(average ? 0.0F : -INFINITY);
        const float4 sum = fold(first.y, end.y, 1U, initial, [&](const uint row, const float4 held) {
            return fold(first.x, end.x, 1U, held, [&](const uint column, const float4 line) {
                const uint2 at(column, row);
                const float2 weight = float2(overlap(at));
                return combined(line, source.read(at) * (average ? weight.x * weight.y : sign));
            });
        });
        return average ? sum / (float(dimensions.x) * float(dimensions.y)) : sign * sum;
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
