#pragma once

#include "../../shading/primitives.h"

#ifdef __METAL_VERSION__
#include "../../shading/color.h"
#include "../../shading/hash.h"
#include "../../shading/lines.h"
#include "../../shading/random/sequences.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { edge_search_limit = 255U, leak_lobe_limit = 255U };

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

typedef struct metal_light_leak_parameters {
    float angle;
    float time;
    float exposure;
    uint32_t seed;
    float falloff;
    float spread;
    float drift;
    uint32_t lobes;
} metal_light_leak_parameters;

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
static_assert(sizeof(metal_light_leak_parameters) == 32U && alignof(metal_light_leak_parameters) == 4U);
static_assert(sizeof(Light_leak) == 44U && alignof(Light_leak) == 4U);
static_assert(sizeof(Engraving) == 20U && alignof(Engraving) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto gain_channels(const float3 gain, const uint32_t channels) -> float3 { return channels == 1U ? float3(gain.r) : gain; }

template <typename Tap>
static inline auto engraving_relief(const float2 point, const Engraving settings, const Tap tap) -> float2 {
    const auto relief = [&] {
        const float4 sample = tap(point);
        const float share = metal::saturate(sample.a);
        const float height = sample.r / translucency(sample.a);
        const auto height_at = [&](const float2 at) {
            const float4 neighbor = tap(at);
            return metal::mix(height, neighbor.r / translucency(neighbor.a), metal::saturate(neighbor.a));
        };
        return settings.relief == 1U ? 0.5F * share * central_difference(height_at, point, 1.0F) : share > 0.0F ? 2.0F * sample.rg - share : float2(0.0F);
    };
    return settings.bend != 0.0F && settings.relief != 0U ? relief() : float2(0.0F);
}

namespace finishing {

template <typename Signal>
static inline auto gain_encoded(const float4 standard, const float4 alternate, const Gain_encode map, const Signal signal) -> float4 {
    const auto exposure = [&](const float4 color, const float3 offset) {
        const float3 rgb = color.a > 0.0F ? unpremultiply_translucent(color).rgb : float3(0.0F);
        return metal::log2(metal::max(signal(rgb) + offset, FLT_MIN));
    };
    const float3 log_gain = exposure(alternate, map.alternate_offset) - exposure(standard, map.standard_offset);
    const float3 minimum = map.minimum;
    return float4(metal::powr(metal::saturate(safe_div(log_gain - minimum, float3(map.maximum) - minimum)), float3(map.gamma)), 1.0F);
}

static inline auto gain_applied(const float4 standard, const float3 gain, const Gain_decode record) -> float4 {
    const auto applied = [&] {
        const float3 log_gain = metal::mix(float3(record.minimum), float3(record.maximum), metal::powr(metal::saturate(gain), 1.0F / float3(record.gamma)));
        const float3 offset = metal::mix(float3(record.standard_offset), float3(record.alternate_offset), record.weight);
        const float coverage = translucency(standard.a);
        return float4(metal::fma(standard.rgb + coverage * float3(record.standard_offset), metal::exp2(record.weight * log_gain), -coverage * offset), standard.a);
    };
    return record.weight > 0.0F && standard.a > 0.0F ? applied() : standard;
}

static inline auto light_leak(const float2 uv, const float aspect, const metal_light_leak_parameters record) -> float {
    constexpr float2 sway(0.2F, 0.6F);
    constexpr float2 steepness(3.0F, 9.0F);
    constexpr float2 narrowness(0.8F, 3.0F);
    constexpr float2 brightness(0.25F, 0.75F);
    const auto within = [](const float2 range, const float draw) { return metal::mix(range.x, range.y, draw); };
    const float2 turn = bearing(record.angle);
    const float2 point = ((uv - 0.5F) * float2(aspect, 1.0F)) * rotation(turn);
    const float support = 0.5F * metal::dot(metal::abs(turn), float2(aspect, 1.0F));
    const float from_edge = 0.5F + 0.5F * point.x / metal::max(support, FLT_MIN);
    const auto lobe = [&](const uint index, const float held) {
        const float3 style = unit_draws(pcg(uint3(record.seed, index, 0U)));
        const float oscillation = record.drift * metal::fast::sin(record.time * within(sway, style.z) + style.x * math_tau);
        const float2 delta(record.falloff * from_edge * within(steepness, style.y), record.spread * (point.y - (style.x - 0.5F) - oscillation) * within(narrowness, style.z));
        return held + metal::fast::exp(-metal::length_squared(delta)) * within(brightness, style.x);
    };
    return record.exposure > 0.0F ? fold(Steps<leak_lobe_limit>(record.lobes), 0.0F, lobe) * record.exposure : 0.0F;
}

template <typename Tap>
static inline auto deband(const Tap tap, const float2 position, const int2 pixel, const Deband record) -> float4 {
    const float4 center = tap(position);
    const bool smooth = record.radius > 0.0F && record.threshold > 0.0F;
    const auto restored = [&] {
        const float coverage = translucency(center.a);
        const float3 base = center.rgb / coverage;
        const Sample_sequence draws = sample_sequence(uint2(pixel), 0U, 0U);
        const Steps<uint(FLT_MANT_DIG)> octaves(metal::max(metal::ceil(metal::log2(record.radius)), 1.0F));
        const auto leveled = [&](const uint step, const float3 held) {
            const uint octave = octaves.count - 1U - step;
            const float2 draw = draws(0U, octave + 1U).square;
            const float2 offset = record.radius * metal::exp2(-draw.y - float(octave)) * bearing(0.5F * M_PI_F * draw.x);
            const float2 turned(-offset.y, offset.x);
            const float4 mean = 0.25F * (tap(position + offset) + tap(position - offset) + tap(position + turned) + tap(position - turned));
            const float3 color = mean.rgb / metal::max(mean.a, FLT_MIN);
            const float3 change = metal::abs(color - base);
            const float contrast = metal::max(metal::max3(change.r, change.g, change.b), metal::abs(mean.a - center.a));
            return metal::mix(held, color, 1.0F - smootherstep(0.0F, record.threshold, contrast));
        };
        const float3 level = smooth ? fold(octaves, base, leveled) : base;
        const float grain = record.dither != 0.0F ? record.dither * triangular_quantile(draws(0U).scalar()) / float(UCHAR_MAX) : 0.0F;
        return float4(metal::clamp(level + grain, metal::min(level, 0.0F), metal::max(level, 1.0F)) * coverage, center.a);
    };
    return center.a > 0.0F && (smooth || record.dither != 0.0F) ? restored() : center;
}

struct Light_mix {
    bool encoded;

    auto operator()(const float4 color, const float4 other, const float share) const -> float4 {
        const auto decoded = [](const float4 stored) { return map_unpremultiplied(stored, [](const float3 rgb) { return srgb_decoded(rgb); }); };
        const auto held = [&] { return map_unpremultiplied(metal::mix(decoded(color), decoded(other), share), [](const float3 rgb) { return srgb_encoded(rgb); }); };
        return encoded && share > 0.0F ? held() : metal::mix(color, other, share);
    }
};

template <typename Tap, typename Protection, typename Perceptual>
static inline auto edge_antialias(
    const Tap tap, const Protection protection, const Perceptual perceptual, const float2 point, const float pixel, const Antialias record, const Light_mix mixed = {false}) -> float4 {
    const auto signals = [&](const float4 color) __attribute__((always_inline)) {
        const float coverage = translucency(color.a);
        return float2(perceptual(color.rgb / coverage) * coverage, color.a);
    };
    const float2 x(pixel, 0.0F);
    const float2 y = x.yx;
    const float4 center = tap(point);
    const float4 left = tap(point - x);
    const float4 right = tap(point + x);
    const float4 up = tap(point - y);
    const float4 down = tap(point + y);
    const float2 middle = signals(center);
    const metal::float2x4 around = metal::transpose(metal::float4x2(signals(left), signals(right), signals(up), signals(down)));
    const metal::float2x4 change(metal::abs(around[0] - middle.x), metal::abs(around[1] - middle.y));
    const auto peak = [](const float4 value) { return metal::max(metal::max(value.x, value.y), metal::max(value.z, value.w)); };
    const bool opaque = peak(change[1]) <= peak(change[0]);
    const float4 contrast = opaque ? change[0] : change[1];
    const float4 levels = opaque ? around[0] : around[1];
    const float mid = opaque ? middle.x : middle.y;
    const bool2 first = contrast.xz > contrast.yw;
    const float2 sides = metal::max(contrast.xz, contrast.yw);
    const float2 beyond = metal::select(levels.yw, levels.xz, first);
    const float2 beside = first.x ? -x : x;
    const float2 above = first.y ? -y : y;
    const float4 side = first.x ? left : right;
    const float4 roof = first.y ? up : down;
    const bool upright = sides.x > sides.y;
    const float2 across = upright ? beside : above;
    const float strongest = metal::max(sides.x, sides.y);
    const float exposed = strongest > metal::max(record.threshold, 0.0F) ? 1.0F - metal::saturate(protection(point)) : 0.0F;
    const auto blended = [&] {
        const float span = 1.0F / ((upright ? beyond.x : beyond.y) - mid);
        const auto crossed = [&](const float2 at) {
            const float4 color = tap(at);
            return ((opaque ? signals(color).x : color.a) - mid) * span;
        };
        const Steps<edge_search_limit> search(metal::max(record.search, 1U));
        struct Edge_end {
            float distance;
            float shift;
        };
        const auto traced = [&](const float2 step, const auto shifted) {
            return fold(
                search,
                Edge_end{0.0F, 0.0F},
                [&](const uint index, const Edge_end held) {
                    const float shift = shifted(point + float(index + 1U) * step);
                    return Edge_end{held.distance + float(shift == 0.0F), shift};
                },
                [](const Edge_end end) { return end.shift == 0.0F; });
        };
        const auto straight = [&] {
            const auto followed = [&](const float2 along) {
                return traced(along, [&](const float2 at) {
                    const float2 pair(crossed(at), crossed(at + across));
                    const auto stepped = [&] { return crossed(at - across) > 0.5F && crossed(at - across - along) < 0.5F ? 0.0F : metal::saturate(pair.x + pair.y - 1.0F); };
                    return pair.y - pair.x < 0.5F ? 1.0F + stepped() : 0.0F;
                });
            };
            const Edge_end before = followed(-across.yx);
            const Edge_end after = followed(across.yx);
            const Edge_end nearest = before.distance < after.distance ? before : after;
            return metal::max(nearest.shift - 1.0F, 0.0F) * metal::saturate(0.5F - (nearest.distance + 0.5F) / (before.distance + after.distance + 1.0F));
        };
        const auto climbed = [&](const float2 forward, const float2 outward) {
            return traced(forward, [&](const float2 at) { return crossed(at) > 0.5F ? 0.5F : crossed(at + outward) < 0.5F ? -0.5F : 0.0F; });
        };
        const auto diagonal = [&] {
            const Edge_end before = climbed(beside - above, beside);
            const Edge_end after = climbed(above - beside, above);
            const float place = (before.distance + 0.5F) / (before.distance + after.distance + 1.0F);
            const float leg = metal::saturate(0.5F + metal::abs(1.0F - 2.0F * place) * (place < 0.5F ? before.shift : after.shift));
            return float2(0.5F * leg * leg, before.distance + after.distance);
        };
        const bool cornered = metal::min(sides.x, sides.y) > 0.5F * strongest && crossed(point + beside + above) > 0.5F && crossed(point - beside - above) < 0.5F;
        const float2 slanted = cornered ? diagonal() : float2(0.0F);
        const bool sloped = slanted.y >= 2.0F;
        const float share = sloped ? slanted.x : straight();
        const float mask = share > 0.0F ? metal::min(exposed, 1.0F - metal::saturate(protection(point + across))) : 0.0F;
        return mixed(center, sloped ? 0.5F * (side + roof) : upright ? side : roof, share * mask);
    };
    return exposed > 0.0F ? blended() : center;
}

static inline auto line_engraving(const float4 color, const float2 point, const float2 relief, const float pixel, const float4 ink, const float4 paper, const Engraving record) -> float4 {
    constexpr float3 hatched(0.0F, 0.92F, 0.85F);
    constexpr float3 crosshatched(0.4F, 1.0F, 0.75F);
    const float shade = 1.0F - metal::saturate(straight_luma(color));
    const auto uninked = [&](const float angle, const float3 tones) {
        const float2 normal = bearing(angle) / record.spacing;
        const float width = metal::smoothstep(tones.x, tones.y, shade) * tones.z;
        return 1.0F - shading::strip_coverage(metal::dot(normal, point + relief * record.bend), pixel * metal::dot(metal::abs(normal), float2(1.0F)), width);
    };
    return metal::mix(paper, ink, 1.0F - uninked(record.angles.x, hatched) * uninked(record.angles.y, crosshatched)) * color.a;
}

}
#endif
