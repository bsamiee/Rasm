#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "color.h"
#include "fields.h"
#include "hash.h"
#include "primitives.h"

namespace finishing {

using namespace metal;

// --- [MODELS] --------------------------------------------------------------------------

struct Gain_map {
    float3 minimum;
    float3 maximum;
    float3 gamma;
    float3 standard_offset;
    float3 alternate_offset;
};

struct Edge_antialias {
    float threshold;
    uint search;
    bool linear;
};

struct Engraving {
    float4 ink;
    float4 paper;
    float2 angles;
    float spacing;
    float bend;
};

struct Deband {
    float radius;
    float threshold;
    float dither;
    float pixel_width;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GAIN_MAP]

static inline auto gain_encoded(const float4 standard, const float4 alternate, const Gain_map map, const bool monochrome) -> float4 {
    const auto exposure = [&](const float4 color, const float3 offset) {
        const float3 rgb = unpremultiply(color).rgb;
        return max((monochrome ? float3(rec709_luma(rgb)) : rgb) + offset, FLT_MIN);
    };
    const float3 base = exposure(standard, map.standard_offset);
    const float3 boosted = exposure(alternate, map.alternate_offset);
    const float3 log_gain = log2(boosted) - log2(base);
    const float3 span = map.maximum - map.minimum;
    return float4(powr(saturate((log_gain - map.minimum) / max(span, FLT_MIN)), map.gamma), 1.0F);
}

static inline auto gain_applied(const float4 standard, const float3 gain, const Gain_map map, const float weight) -> float4 {
    const float3 log_gain = mix(map.minimum, map.maximum, powr(saturate(gain), 1.0F / map.gamma));
    const float3 original = unpremultiply(standard).rgb;
    const float3 offset = mix(map.standard_offset, map.alternate_offset, weight);
    const float3 adjusted = (original + map.standard_offset) * exp2(weight * log_gain) - offset;
    return float4(adjusted * standard.a, standard.a);
}

static inline auto gain_map(const constant float4* const words) -> Gain_map { return {words[0].xyz, words[1].xyz, words[2].xyz, words[3].xyz, words[4].xyz}; }

// --- [EDGE_ANTIALIAS]

template <typename Tap, typename Protection>
[[gnu::always_inline]] static inline auto edge_antialiased(const Tap tap, const Protection protection, const float2 pixel, const float footprint, const Edge_antialias options) -> float4 {
    const auto signals = [&](const float4 color) {
        const float3 rgb = unpremultiply(color).rgb;
        const float3 signal = options.linear ? display_encoded(rgb, 3U) : rgb;
        return float2(rec709_luma(signal) * color.a, color.a);
    };
    const float4 center = tap(pixel);
    const float2 middle = signals(center);
    const float2 x(footprint, 0.0F);
    const float2 y = x.yx;
    const float4 neighbors[4] = {tap(pixel - x), tap(pixel + x), tap(pixel - y), tap(pixel + y)};
    const float2 west = signals(neighbors[0]);
    const float2 east = signals(neighbors[1]);
    const float2 north = signals(neighbors[2]);
    const float2 south = signals(neighbors[3]);
    const float4 luminance = abs(float4(west.x, east.x, north.x, south.x) - middle.x);
    const float4 opacity = abs(float4(west.y, east.y, north.y, south.y) - middle.y);
    const auto peak = [](const float4 value) { return max(max(value.x, value.y), max(value.z, value.w)); };
    const bool alpha = peak(opacity) > peak(luminance);
    const float4 contrast = alpha ? opacity : luminance;
    const float mid = alpha ? middle.y : middle.x;
    const auto level = [&](const float4 color) { return alpha ? color.a : signals(color).x; };
    const float2 axis = max(contrast.x, contrast.y) > max(contrast.z, contrast.w) ? x : y;
    const bool horizontal = axis.x != 0.0F;
    const float2 pair = horizontal ? contrast.xy : contrast.zw;
    const float2 across = pair.x > pair.y ? -axis : axis;
    const float2 along = axis.yx;
    const float normal_contrast = max(pair.x, pair.y);
    const float exposed = normal_contrast > options.threshold ? 1.0F - saturate(protection(pixel)) : 0.0F;
    const auto blend = [&] {
        const float4 neighbor = horizontal ? (pair.x > pair.y ? neighbors[0] : neighbors[1]) : (pair.x > pair.y ? neighbors[2] : neighbors[3]);
        const float other = level(neighbor);
        const float midpoint = 0.5F * (mid + other);
        const float polarity = sign(mid - other);
        const auto trace = [&](const auto& self, const float2 direction, const uint step) __attribute__((always_inline)) -> float2 {
            const float2 sample = pixel + float(step) * direction;
            const float2 border(level(tap(sample)), level(tap(sample + across)));
            const bool end = (border.x - border.y) * polarity < 0.5F * normal_contrast;
            return end ? float2(float(step), float((border.x + border.y) * 0.5F - midpoint > 0.0F)) : step < options.search ? self(self, direction, step + 1U) : float2(float(step), -1.0F);
        };
        const float2 left = trace(trace, -along, 1U);
        const float2 right = trace(trace, along, 1U);
        const float2 nearest = left.x < right.x ? left : right;
        const float coverage = saturate(0.5F - nearest.x / (left.x + right.x));
        const bool crosses = nearest.y >= 0.0F && (nearest.y > 0.0F) != (mid > midpoint);
        const float mask = min(exposed, 1.0F - saturate(protection(pixel + across)));
        return mix(center, neighbor, coverage * float(crosses) * mask);
    };
    return exposed > 0.0F ? blend() : center;
}

// --- [ENGRAVING]

static inline auto engraving(const float4 settings, const float4 ink, const float4 paper) -> Engraving { return {ink, paper, settings.yz, settings.x, settings.w}; }

static inline auto engraved(const float4 input, const float2 at, const float2 relief, const float footprint, const Engraving style) -> float4 {
    const float shade = 1.0F - saturate(rec709_luma(unpremultiply(input).rgb));
    const auto family = [&](const float angle, const float density) {
        const float2 axis = bearing(angle);
        const float phase = dot(axis, at + relief * style.bend) / style.spacing;
        const float distance = abs(fract(phase + 0.5F) - 0.5F) * style.spacing;
        const float coverage = field_stroke(distance, density * style.spacing, footprint);
        return mix(coverage, density, smoothstep(0.25F, 1.0F, footprint / style.spacing));
    };
    const float first = family(style.angles.x, smoothstep(0.0F, 0.92F, shade) * 0.85F);
    const float second = family(style.angles.y, smoothstep(0.4F, 1.0F, shade) * 0.75F);
    return mix(style.paper, style.ink, 1.0F - (1.0F - first) * (1.0F - second)) * input.a;
}

// --- [DEBAND]

template <typename Tap>
[[gnu::always_inline]] static inline auto debanded(const Tap tap, const float2 at, const Deband options) -> float4 {
    const float4 center = tap(at);
    const float3 base = unpremultiply(center).rgb;
    const int2 pixel = int2(floor(at / options.pixel_width));
    const auto probe = [&](const auto index) __attribute__((always_inline)) {
        const float2 draw = unit_draws(int4(pixel, int(index), 0), 0U).xy;
        const float heading = 0.5F * M_PI_F * (float(index) + draw.x);
        const float distance = mix(0.5F, 1.0F, draw.y) * options.radius;
        const float4 neighbor = tap(at + distance * bearing(heading));
        const float3 light = unpremultiply(neighbor).rgb;
        const float3 difference = abs(light - base);
        const bool compatible = abs(neighbor.a - center.a) <= 1e-4F && max3(difference.r, difference.g, difference.b) <= options.threshold;
        return float4(light, float(compatible));
    };
    const float4 sum = probe(0U) + probe(1U) + probe(2U) + probe(3U);
    const float3 averaged = options.radius > 0.0F && sum.w == 4.0F ? 0.25F * sum.rgb : base;
    const float grain = float(dither_8bit_offset(float2(pixel))) * options.dither;
    const float3 perturbed = clamp(averaged + grain, min(averaged, 0.0F), max(averaged, 1.0F));
    return float4(perturbed * center.a, center.a);
}

// --- [LIGHT_LEAK]

static inline auto leaked(const float4 color, const float2 point, const float aspect, const float4 animation, const float4 tint, const uint seed) -> float4 {
    const float2 turn = bearing(animation.x);
    const float2 at = ((point - 0.5F) * float2(aspect, 1.0F)) * rotation(turn);
    const float2 support = abs(turn) * float2(aspect, 1.0F) * 0.5F;
    const float from_edge = (at.x + support.x + support.y) / max(2.0F * (support.x + support.y), FLT_MIN);
    const float time = animation.y;
    const auto lobe = [&](const auto index) {
        const float3 style = unit_draws(pcg(uint3(seed, index, 0U)));
        const float drift = 0.2F * sin(time * mix(0.2F, 0.6F, style.z) + style.x * math_tau);
        const float2 delta(from_edge * mix(3.0F, 9.0F, style.y), (at.y - (style.x - 0.5F) - drift) * mix(0.8F, 3.0F, style.z));
        return fast::exp(-length_squared(delta)) * mix(0.25F, 0.75F, style.x);
    };
    const float envelope = animation.w < 0.0F ? 1.0F : sinpi(saturate(animation.w));
    const float exposure = max(0.0F, lobe(0U) + lobe(1U) + lobe(2U));
    return float4(color.rgb + tint.rgb * (exposure * animation.z * envelope * color.a), color.a);
}

}

#endif
