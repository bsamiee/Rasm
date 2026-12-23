#pragma once

#include "../../shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Guided_moments {
    packed_float3 luminance;
    uint32_t rows;
    uint32_t external_guide;
} Guided_moments;

typedef struct Guided_average {
    uint32_t radius;
    uint32_t rows;
    uint32_t column;
    float tolerance;
} Guided_average;

typedef struct Guided_reconstruction {
    packed_float3 luminance;
    uint32_t rows;
} Guided_reconstruction;

typedef struct Dark_channel {
    packed_float3 air;
    int32_t stride;
} Dark_channel;

typedef struct Depth_haze {
    packed_float3 air;
    float density;
} Depth_haze;

typedef struct Remove_haze {
    packed_float3 air;
    float strength;
    float minimum_transmission;
} Remove_haze;

typedef struct Detail_pyramid {
    packed_float3 luminance;
    float edge;
    float shadows;
    float highlights;
    uint32_t levels;
} Detail_pyramid;

typedef struct Detail_level {
    metal_table_texture picture;
    float gain;
} Detail_level;

static_assert(sizeof(Guided_moments) == 20U && alignof(Guided_moments) == 4U);
static_assert(sizeof(Guided_average) == 16U && alignof(Guided_average) == 4U);
static_assert(sizeof(Guided_reconstruction) == 16U && alignof(Guided_reconstruction) == 4U);
static_assert(sizeof(Dark_channel) == 16U && alignof(Dark_channel) == 4U);
static_assert(sizeof(Depth_haze) == 16U && alignof(Depth_haze) == 4U);
static_assert(sizeof(Remove_haze) == 20U && alignof(Remove_haze) == 4U);
static_assert(sizeof(Detail_pyramid) == 28U && alignof(Detail_pyramid) == 4U);
static_assert(sizeof(Detail_level) == 16U && alignof(Detail_level) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace enhancement {

constexpr metal::sampler pixel_sampler(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);

// --- [FOOTPRINTS]

template <typename Value, typename Step>
static inline auto footprint_axis(const uint pixel, const uint length, const uint2 sizes, const Value initial, const Step step) -> Value {
    struct Interval {
        uint2 texels;
        uint through;
        Value sum;
    };

    const uint2 lower = pixel * sizes;
    const uint2 first = lower / length;
    const uint2 boundaries = (lower + sizes - 1U) / length - first;
    const uint segments = 1U + (sizes.x == sizes.y ? boundaries.x : boundaries.x + boundaries.y);
    const uint span = sizes.x * sizes.y;
    const float unit = 1.0F / float(span);
    return fold(
        0U,
        segments,
        1U,
        Interval{first, 0U, initial},
        [&](const uint, const Interval held) {
            const uint2 ends = ((held.texels + 1U) * length - lower) * sizes.yx;
            const uint next = metal::min(span, metal::min(ends.x, ends.y));
            return Interval{held.texels + uint2(ends <= next), next, step(held.sum, held.texels, float(next - held.through) * unit)};
        },
        [=](const Interval held) { return held.through < span; })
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

static inline auto guide_level(const float4 color, const packed_float3 coefficients) -> float { return metal::dot(float3(coefficients), unpremultiply_translucent(color).rgb); }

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
    const auto mean = metal::all(source == extent && guidance == extent) ? moments(position, position) : footprint(position, extent, source, guidance, metal::float3x4(0.0F), accumulate);
    const auto write = [&](const auto... band) { (output.write(float4(mean[2].x, mean[0][band], mean[1][band], mean[2].y), position + uint2(0U, band * rows)), ...); };
    channels == 1U ? write(0U) : write(0U, 1U, 2U, 3U);
}

static inline auto guided_average(const metal::texture2d<float> input, const uint2 at, const uint rows, const uint radius, const float2 step, const float tolerance) -> float4 {
    const float row = float(at.y / rows * rows);
    const float2 first(0.5F, row + 0.5F);
    const float2 last(float(input.get_width()) - 0.5F, row + float(rows) - 0.5F);
    const float2 center = float2(at) + 0.5F;
    const auto tap = [&](const float offset) __attribute__((always_inline)) { return input.sample(pixel_sampler, metal::fma(step, float2(offset), center)); };
    const uint before = metal::min(radius, uint(metal::dot(center - first, step)));
    const uint after = metal::min(radius, uint(metal::dot(last - center, step)));
    const uint span = before + after + 1U;
    const auto averaged = [&] {
        const uint leading = radius - before;
        const uint trailing = radius - after + span % 2U;
        const float start = -float(before);
        const float4 left = leading > 0U ? float(leading) * tap(start) : float4(0.0F);
        const float4 right = trailing > 0U ? float(trailing) * tap(float(after)) : float4(0.0F);
        const float4 sum = fold(0U, span / 2U, 1U, left + right, [&](const uint pair, const float4 held) { return held + 2.0F * tap(start + 0.5F + 2.0F * float(pair)); });
        return sum / (2.0F * float(radius) + 1.0F);
    };
    const float4 mean = span > 1U ? averaged() : input.read(at);
    const auto fitted = [&] {
        const float variance = metal::max(0.0F, metal::fma(-mean.x, mean.x, mean.w));
        const float slope = metal::fma(-mean.x, mean.y, mean.z) / (variance + tolerance);
        return float4(slope, metal::fma(-slope, mean.x, mean.y), 0.0F, 0.0F);
    };
    return tolerance > 0.0F ? fitted() : mean;
}

template <typename Luminance>
static inline auto guided_reconstruction(const metal::texture2d<float> fitted,
    const metal::texture2d<float, metal::access::read> guide,
    const uint2 position,
    const uint2 extent,
    const uint rows,
    const uint channels,
    const Luminance luminance) -> float4 {
    const float2 uv = (float2(position) + 0.5F) / float2(extent);
    const uint2 guide_extent = texture_extent(guide);
    const float level = luminance(metal::all(guide_extent == extent) ? guide.read(position) : bilinear(guide, uv * float2(guide_extent), metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp));
    const float2 low = uv * float2(fitted.get_width(), rows);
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

// --- [DEHAZING]

template <typename Level>
[[gnu::always_inline]] static inline auto darkest(const int stride, const Level level) -> float {
    const auto row = [&](const int y) { return metal::min3(level(int2(-stride, y)), level(int2(0, y)), level(int2(stride, y))); };
    return stride == 0 ? level(int2(0)) : metal::min3(row(-stride), row(0), row(stride));
}

static inline auto dark_channel(const float4 color, const float3 air) -> float {
    const float3 relative = unpremultiply_translucent(color).rgb / metal::max(air, FLT_MIN);
    return color.a > 0.0F ? metal::saturate(metal::min3(relative.r, relative.g, relative.b)) : 1.0F;
}

static inline auto depth_haze(const float distance, const float density) -> float { return surface_depth(distance) ? optical_coverage(distance * density) : 0.0F; }

static inline auto dehazed(const float4 source, const float haze, const float3 air, const float strength, const float minimum_transmission) -> float4 {
    const float veil = metal::max(strength * metal::saturate(haze), 0.0F);
    const auto recovered = [&] {
        const float gain = metal::min(veil, 1.0F - minimum_transmission) / metal::max(1.0F - veil, minimum_transmission);
        const float3 clear = metal::fma(source.rgb - translucency(source.a) * air, float3(gain), source.rgb);
        return float4(metal::max(clear, metal::min(0.0F, source.rgb)), source.a);
    };
    return source.a > 0.0F && veil > 0.0F && minimum_transmission < 1.0F ? recovered() : source;
}

// --- [PYRAMIDS]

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
        return sign * footprint(position, target, dimensions, dimensions, float4(average ? 0.0F : -INFINITY), [&](const float4 sum, const uint2 at, const uint2, const float weight) {
            return combined(sum, source.read(at) * (average ? weight : sign));
        });
    };
    return metal::all(dimensions == target) ? source.read(position) : metal::all(dimensions == 2U * target) ? halved() : area();
}

template <typename Tone>
static inline auto detail_band(const float delta, const float local, const float gain, const Tone tone) -> float {
    const float edge = 1.0F - metal::smoothstep(tone.edge * 0.5F, tone.edge, metal::abs(delta));
    const float weight = metal::mix(tone.shadows, tone.highlights, metal::smoothstep(0.05F, 0.95F, local));
    return delta * (gain - 1.0F) * edge * weight;
}

static inline auto detailed(const float4 original, const float change) -> float4 {
    const float3 rgb = metal::fma(float3(change), float3(translucency(original.a)), original.rgb);
    return float4(metal::max(rgb, metal::min(0.0F, original.rgb)), original.a);
}

}
#endif
