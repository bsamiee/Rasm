#pragma once

#include "../../shading/optics.h"
#include "../../shading/primitives.h"

#ifdef __METAL_VERSION__
#include "../../shading/color.h"
#include "../../shading/hash.h"
#include "../../shading/lines.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Deband {
    float radius;
    float threshold;
    float dither;
} Deband;

typedef struct Antialias {
    packed_float3 luminance;
    float threshold;
    uint32_t search;
    uint32_t encoded;
} Antialias;

typedef struct Gain_encode {
    packed_float3 minimum;
    packed_float3 maximum;
    packed_float3 gamma;
    packed_float3 standard_offset;
    packed_float3 alternate_offset;
    packed_float3 luminance;
} Gain_encode;

typedef struct Gain_decode {
    packed_float3 minimum;
    packed_float3 maximum;
    packed_float3 gamma;
    packed_float3 standard_offset;
    packed_float3 alternate_offset;
    float weight;
    uint32_t channels;
} Gain_decode;

typedef struct Light_leak {
    packed_float3 color;
    metal_light_leak_parameters light;
} Light_leak;

typedef struct Engraving {
    packed_float2 angles;
    float spacing;
    float bend;
    uint32_t relief;
} Engraving;

static_assert(sizeof(Deband) == 12U && alignof(Deband) == 4U);
static_assert(sizeof(Antialias) == 24U && alignof(Antialias) == 4U);
static_assert(sizeof(Gain_encode) == 72U && alignof(Gain_encode) == 4U);
static_assert(sizeof(Gain_decode) == 68U && alignof(Gain_decode) == 4U);
static_assert(sizeof(Light_leak) == 44U && alignof(Light_leak) == 4U);
static_assert(sizeof(Engraving) == 20U && alignof(Engraving) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto gain_channels(const float3 gain, const uint32_t channels) -> float3 { return channels == 1U ? float3(gain.r) : gain; }

template <typename Tap>
static inline auto engraving_relief(const float2 point, const constant Engraving& settings, const Tap tap) -> float2 {
    const auto relief = [&] {
        const float4 sample = tap(point);
        const auto gradient = [&] {
            const float height = sample.r / translucency(sample.a);
            const auto height_at = [&](const float2 at) {
                const float4 neighbor = tap(at);
                return metal::mix(height, neighbor.r / translucency(neighbor.a), metal::saturate(neighbor.a));
            };
            return 0.5F * metal::saturate(sample.a) * central_difference(height_at, point, 1.0F);
        };
        const auto normal = [&] { return metal::fma(sample.rg, float2(2.0F), float2(-metal::saturate(sample.a))); };
        return sample.a > 0.0F ? settings.relief == 1U ? gradient() : normal() : float2(0.0F);
    };
    return settings.bend != 0.0F && settings.relief != 0U ? relief() : float2(0.0F);
}

namespace finishing {

template <typename Map, typename Signal>
static inline auto gain_encoded(const float4 standard, const float4 alternate, const Map map, const Signal signal) -> float4 {
    const auto exposure = [&](const float4 color, const float3 offset) {
        const float3 rgb = color.a > 0.0F ? unpremultiply_translucent(color).rgb : float3(0.0F);
        return metal::log2(metal::max(signal(rgb) + offset, FLT_MIN));
    };
    const float3 log_gain = exposure(alternate, map.alternate_offset) - exposure(standard, map.standard_offset);
    const float3 minimum = map.minimum;
    const float3 maximum = map.maximum;
    return float4(metal::powr(metal::saturate(safe_div(log_gain - minimum, maximum - minimum)), float3(map.gamma)), 1.0F);
}

template <typename Map>
static inline auto gain_applied(const float4 standard, const float3 gain, const Map record) -> float4 {
    const auto applied = [&] {
        const float3 log_gain = metal::mix(float3(record.minimum), float3(record.maximum), metal::powr(metal::saturate(gain), 1.0F / float3(record.gamma)));
        const float3 offset = metal::mix(float3(record.standard_offset), float3(record.alternate_offset), record.weight);
        const float coverage = translucency(standard.a);
        const float3 light = metal::fma(standard.rgb + coverage * float3(record.standard_offset), metal::exp2(record.weight * log_gain), -coverage * offset);
        return float4(light, standard.a);
    };
    return record.weight != 0.0F && standard.a > 0.0F ? applied() : standard;
}

static inline auto light_leak(const float2 uv, const float aspect, const metal_light_leak_parameters record) -> float {
    const float2 turn = bearing(record.angle);
    const float2 point = ((uv - 0.5F) * float2(aspect, 1.0F)) * rotation(turn);
    const float2 support = metal::abs(turn) * float2(aspect, 1.0F) * 0.5F;
    const float from_edge = (point.x + support.x + support.y) / metal::max(2.0F * (support.x + support.y), FLT_MIN);
    const auto lobe = [&](const uint index) {
        const float3 style = unit_draws(pcg(uint3(record.seed, index, 0U)));
        const float oscillation = record.drift * metal::fast::sin(record.time * metal::mix(0.2F, 0.6F, style.z) + style.x * math_tau);
        const float2 delta(record.falloff * from_edge * metal::mix(3.0F, 9.0F, style.y), record.spread * (point.y - (style.x - 0.5F) - oscillation) * metal::mix(0.8F, 3.0F, style.z));
        return metal::fast::exp(-metal::length_squared(delta)) * metal::mix(0.25F, 0.75F, style.x);
    };
    const auto add = [&](const uint index, const float held) { return held + lobe(index); };
    return record.exposure > 0.0F ? fold(0U, record.lobes, 1U, 0.0F, add) * record.exposure : 0.0F;
}

template <typename Tap, typename Record>
static inline auto deband(const Tap tap, const float2 position, const int2 pixel, const Record record) -> float4 {
    constexpr uint quadrants = 4U;
    const float4 center = tap(position);
    const bool smooth = record.radius > 0.0F && record.threshold > 0.0F;
    const auto restored = [&] {
        const float coverage = translucency(center.a);
        const float3 base = center.rgb / coverage;
        const auto averaged = [&] {
            const float4 sum = fold(
                0U,
                quadrants,
                1U,
                float4(0.0F, 0.0F, 0.0F, 1.0F),
                [&](const uint index, const float4 held) {
                    const float2 draw = unit_draws(int4(pixel, int(index), 0), 0U).xy;
                    const float2 offset = metal::mix(0.5F, 1.0F, draw.y) * record.radius * bearing((math_tau / float(quadrants)) * (float(index) + draw.x));
                    const float4 neighbor = tap(position + offset);
                    const float3 delta = unpremultiply_translucent(neighbor).rgb - base;
                    const float3 difference = metal::abs(delta);
                    const float contrast = metal::max(metal::max3(difference.r, difference.g, difference.b), metal::abs(neighbor.a - center.a));
                    const float share = 1.0F - smootherstep(0.0F, record.threshold, contrast);
                    return neighbor.a > 0.0F && share > 0.0F ? float4(held.rgb + delta, metal::min(held.w, share)) : float4(0.0F);
                },
                [](const float4 held) { return held.w > 0.0F; });
            return metal::fma(sum.rgb, float3(sum.w / float(quadrants)), base);
        };
        const float grain = float(dither_8bit_offset(float2(pixel))) * record.dither;
        const float3 held = smooth ? averaged() : base;
        return float4(metal::clamp(held + grain, metal::min(held, 0.0F), metal::max(held, 1.0F)) * coverage, center.a);
    };
    return center.a > 0.0F && (smooth || record.dither != 0.0F) ? restored() : center;
}

template <typename Tap, typename Protection, typename Perceptual, typename Record>
static inline auto edge_antialias(const Tap tap, const Protection protection, const Perceptual perceptual, const float2 point, const float pixel, const Record record) -> float4 {
    const auto signals = [&](const float4 color) __attribute__((always_inline)) {
        const float coverage = translucency(color.a);
        return float2(perceptual(color.rgb / coverage) * coverage, color.a);
    };
    const float4 center = tap(point);
    const float2 middle = signals(center);
    const float2 x(pixel, 0.0F);
    const float2 y = x.yx;
    const float4 neighbors[4] = {tap(point - x), tap(point + x), tap(point - y), tap(point + y)};
    const metal::float2x4 around = metal::transpose(metal::float4x2(signals(neighbors[0]), signals(neighbors[1]), signals(neighbors[2]), signals(neighbors[3])));
    const float4 luminance = metal::abs(around[0] - middle.x);
    const float4 opacity = metal::abs(around[1] - middle.y);
    const auto peak = [](const float4 value) { return metal::max(metal::max(value.x, value.y), metal::max(value.z, value.w)); };
    const bool alpha = peak(opacity) > peak(luminance);
    const float4 contrast = alpha ? opacity : luminance;
    const float mid = alpha ? middle.y : middle.x;
    const auto level = [&](const float4 color) __attribute__((always_inline)) { return alpha ? color.a : signals(color).x; };
    const bool horizontal = metal::max(contrast.x, contrast.y) > metal::max(contrast.z, contrast.w);
    const float2 axis = horizontal ? x : y;
    const float2 pair = horizontal ? contrast.xy : contrast.zw;
    const bool before = pair.x > pair.y;
    const float2 across = before ? -axis : axis;
    const float2 along = axis.yx;
    const float normal_contrast = metal::max(pair.x, pair.y);
    const float exposed = normal_contrast > record.threshold ? 1.0F - metal::saturate(protection(point)) : 0.0F;
    const auto blend = [&] {
        const uint neighbor = (horizontal ? 0U : 2U) + (before ? 0U : 1U);
        const float other = (alpha ? around[1] : around[0])[neighbor];
        const float midpoint = 0.5F * (mid + other);
        const float polarity = metal::sign(mid - other);
        struct Edge_end {
            float distance;
            float contrast;
            float crossing;
            bool found;
        };
        const float limit = 0.5F * normal_contrast;
        const auto trace = [&](const float2 direction) {
            return fold(
                0U,
                metal::max(record.search, 1U),
                1U,
                Edge_end{0.0F, normal_contrast, 0.0F, false},
                [&](const uint index, const Edge_end held) {
                    const float step = float(index + 1U);
                    const float2 sample = point + step * direction;
                    const float2 border(level(tap(sample)), level(tap(sample + across)));
                    const float change = (border.x - border.y) * polarity;
                    const auto crossed = [&] {
                        const float fraction = metal::saturate(safe_div(held.contrast - limit, held.contrast - change, 1.0F));
                        const float amount = metal::saturate((midpoint - 0.5F * (border.x + border.y)) * polarity / limit);
                        return Edge_end{held.distance + fraction, change, amount, true};
                    };
                    return change < limit ? crossed() : Edge_end{step, change, 0.0F, false};
                },
                [](const Edge_end end) { return !end.found; });
        };
        const Edge_end left = trace(-along);
        const Edge_end right = trace(along);
        const Edge_end nearest = left.distance < right.distance ? left : right;
        const float coverage = nearest.crossing * metal::saturate(0.5F - safe_div(nearest.distance, left.distance + right.distance, 0.5F));
        const float mask = coverage > 0.0F ? metal::min(exposed, 1.0F - metal::saturate(protection(point + across))) : 0.0F;
        return metal::mix(center, neighbors[neighbor], coverage * mask);
    };
    return exposed > 0.0F ? blend() : center;
}

template <typename Record>
static inline auto line_engraving(const float4 color, const float2 point, const float2 relief, const float pixel, const float4 ink, const float4 paper, const Record record) -> float4 {
    const float2 bend = relief * record.bend;
    const float shade = 1.0F - metal::saturate(straight_luma(color));
    const auto family = [&](const float angle, const float density) {
        const float2 normal = bearing(angle);
        const float phase = metal::dot(normal, point + bend) / record.spacing;
        const float span = metal::dot(metal::abs(normal), float2(pixel / record.spacing));
        return shading::strip_coverage(phase, span, density);
    };
    const float first = family(record.angles.x, metal::smoothstep(0.0F, 0.92F, shade) * 0.85F);
    const float second = family(record.angles.y, metal::smoothstep(0.4F, 1.0F, shade) * 0.75F);
    return metal::mix(paper, ink, 1.0F - (1.0F - first) * (1.0F - second)) * color.a;
}

}
#endif
