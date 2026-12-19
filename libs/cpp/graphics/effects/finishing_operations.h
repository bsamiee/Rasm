#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/primitives.h"

namespace finishing {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GAIN_MAP]

template <typename Map, typename Signal>
static inline auto gain_encoded(const float4 standard, const float4 alternate, const Map map, const Signal signal) -> float4 {
    const auto exposure = [&](const float4 color, const float3 offset) {
        const float3 rgb = unpremultiply(color).rgb;
        return metal::log2(metal::max(signal(rgb) + offset, FLT_MIN));
    };
    const float3 log_gain = exposure(alternate, map.alternate_offset) - exposure(standard, map.standard_offset);
    const float3 minimum = map.minimum;
    const float3 maximum = map.maximum;
    return float4(metal::powr(metal::saturate((log_gain - minimum) / metal::max(maximum - minimum, FLT_MIN)), float3(map.gamma)), 1.0F);
}

template <typename Map>
static inline auto gain_applied(const float4 standard, const float3 gain, const Map record) -> float4 {
    const float3 log_gain = metal::mix(float3(record.minimum), float3(record.maximum), metal::powr(metal::saturate(gain), 1.0F / float3(record.gamma)));
    const float3 offset = metal::mix(float3(record.standard_offset), float3(record.alternate_offset), record.weight);
    const float3 light = (unpremultiply(standard).rgb + float3(record.standard_offset)) * metal::exp2(record.weight * log_gain) - offset;
    return premultiply(float4(light, standard.a));
}

// --- [LIGHT_LEAK]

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

// --- [DEBAND]

template <typename Tap, typename Deband>
static inline auto deband(const Tap tap, const float2 position, const int2 pixel, const Deband record) -> float4 {
    const float4 center = tap(position);
    const float3 base = unpremultiply(center).rgb;
    const auto probe = [&](const uint index) {
        const float2 draw = unit_draws(int4(pixel, int(index), 0), 0U).xy;
        const float2 offset = metal::mix(0.5F, 1.0F, draw.y) * record.radius * bearing(0.5F * M_PI_F * (float(index) + draw.x));
        const float4 neighbor = tap(position + offset);
        const float3 light = unpremultiply(neighbor).rgb;
        const float3 difference = metal::abs(light - base);
        const bool compatible = metal::abs(neighbor.a - center.a) <= 1e-4F && metal::max3(difference.r, difference.g, difference.b) <= record.threshold;
        return float4(light, float(compatible));
    };
    const auto averaged = [&] {
        const float4 sum = probe(0U) + probe(1U) + probe(2U) + probe(3U);
        return sum.w == 4.0F ? 0.25F * sum.rgb : base;
    };
    const float grain = float(dither_8bit_offset(float2(pixel))) * record.dither;
    const float3 held = record.radius > 0.0F ? averaged() : base;
    const float3 perturbed = metal::clamp(held + grain, metal::min(held, 0.0F), metal::max(held, 1.0F));
    return premultiply(float4(perturbed, center.a));
}

// --- [EDGE_ANTIALIAS]

template <typename Tap, typename Protection, typename Perceptual, typename Antialias>
static inline auto edge_antialias(const Tap tap, const Protection protection, const Perceptual perceptual, const float2 point, const float pixel, const Antialias record) -> float4 {
    const auto signals = [&](const float4 color) __attribute__((always_inline)) {
        const float3 rgb = unpremultiply(color).rgb;
        return float2(perceptual(rgb) * color.a, color.a);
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
        const float4 neighbor = horizontal ? (before ? neighbors[0] : neighbors[1]) : (before ? neighbors[2] : neighbors[3]);
        const float other = level(neighbor);
        const float midpoint = 0.5F * (mid + other);
        const float polarity = metal::sign(mid - other);
        const auto trace = [&](const float2 direction) {
            return fold(
                0U,
                metal::max(record.search, 1U),
                1U,
                float2(0.0F, -1.0F),
                [&](const uint index, const float2) {
                    const float step = float(index + 1U);
                    const float2 sample = point + step * direction;
                    const float2 border(level(tap(sample)), level(tap(sample + across)));
                    const bool end = (border.x - border.y) * polarity < 0.5F * normal_contrast;
                    return float2(step, end ? float((border.x + border.y) * 0.5F > midpoint) : -1.0F);
                },
                [](const float2 hit) { return hit.y < 0.0F; });
        };
        const float2 left = trace(-along);
        const float2 right = trace(along);
        const float2 nearest = left.x < right.x ? left : right;
        const float coverage = metal::saturate(0.5F - nearest.x / (left.x + right.x));
        const bool crosses = nearest.y >= 0.0F && (nearest.y > 0.0F) != (mid > midpoint);
        const float mask = metal::min(exposed, 1.0F - metal::saturate(protection(point + across)));
        return metal::mix(center, neighbor, coverage * float(crosses) * mask);
    };
    return exposed > 0.0F ? blend() : center;
}

// --- [LINE_ENGRAVING]

template <typename Engraving>
static inline auto line_engraving(const float4 color, const float2 point, const float2 relief, const float pixel, const float4 ink, const float4 paper, const Engraving record) -> float4 {
    const float2 bend = relief * record.bend;
    const float shade = 1.0F - metal::saturate(straight_luma(color));
    const auto family = [&](const float angle, const float density) {
        const float phase = metal::dot(bearing(angle), point + bend) / record.spacing;
        const float distance = metal::abs(metal::fract(phase + 0.5F) - 0.5F) * record.spacing;
        const float coverage = field_stroke(distance, density * record.spacing, pixel);
        return metal::mix(coverage, density, metal::smoothstep(0.25F, 1.0F, pixel / record.spacing));
    };
    const float first = family(record.angles.x, metal::smoothstep(0.0F, 0.92F, shade) * 0.85F);
    const float second = family(record.angles.y, metal::smoothstep(0.4F, 1.0F, shade) * 0.75F);
    return metal::mix(paper, ink, 1.0F - (1.0F - first) * (1.0F - second)) * color.a;
}

}

#endif
