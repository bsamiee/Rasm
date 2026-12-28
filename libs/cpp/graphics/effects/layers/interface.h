#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "regions.h"

#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct effect_scrim {
    float dark MEANING("Luminance up to which the text over it keeps its contrast");
    float light MEANING("Luminance from which the text over it keeps its contrast");
    float pole PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the scrim draws the content toward, 0 for black and 1 for white");
    float limit PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Greatest opacity of the scrim");
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Luminance past either end over which the scrim comes in") USUAL(0.0F, 0.1F);
    float spread PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Standard deviation of the content that counts as what lies behind a letter") USUAL(0.0F, 12.0F);
    float own PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the measure taken from the pixel itself");
    float history PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the measure taken from the earlier luminance in the picture");
    uint32_t measured PARAMETER(parameter_unit_one, 0U, 1U, "1 to read the luminance from the picture beside the layer, now in red and earlier in green");
} effect_scrim;

typedef struct effect_loupe {
    effect_layer_region region;
    simd_float4 grid MEANING("Color of the lines between pixels, its opacity in the last lane");
    simd_float4 mark MEANING("Color of the lines around the marked pixel");
    packed_float2 center MEANING("Point of the layer the loupe looks at");
    packed_float2 anchor MEANING("Point of the layer it shows there");
    packed_float2 marked MEANING("Pixels from the one looked at to the marked one");
    packed_float2 onset MEANING("Zoom at which the grid appears, and at which it is whole");
    float zoom PARAMETER(parameter_unit_one, 1.0F, INFINITY, "Times a pixel grows") USUAL(1.0F, 32.0F);
    uint32_t reserved[3];
} effect_loupe;

typedef struct effect_level {
    effect_layer_region region;
    simd_float4 top MEANING("Color at the surface");
    simd_float4 bottom MEANING("Color at the foot");
    simd_float4 rim MEANING("Color of the line along the surface");
    packed_float2 waves MEANING("Waves of the longer and the shorter kind across the region");
    packed_float2 phase MEANING("Turns by which each has moved on");
    packed_float2 back_phase MEANING("Turns by which each has moved on behind");
    packed_float2 back MEANING("Height and opacity of the surface behind, as shares of the one in front");
    float value PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the height that is full");
    float tilt PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Points the right side stands above the left") USUAL(-20.0F, 20.0F);
    float amplitude PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Height of the waves") USUAL(0.0F, 12.0F);
    float meniscus PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points the liquid climbs a wall") USUAL(0.0F, 8.0F);
    float noise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Turns by which noise shifts the waves");
    float crest PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the rim's light that enters the liquid under a crest");
    uint32_t seed;
    uint32_t reserved;
} effect_level;

static_assert(sizeof(effect_scrim) == 36U && alignof(effect_scrim) == 4U);
static_assert(sizeof(effect_loupe) == 144U && alignof(effect_loupe) == 16U);
static_assert(sizeof(effect_level) == 176U && alignof(effect_level) == 16U);
static_assert(__builtin_offsetof(effect_loupe, center) == 96U && __builtin_offsetof(effect_loupe, zoom) == 128U);
static_assert(__builtin_offsetof(effect_level, waves) == 112U && __builtin_offsetof(effect_level, value) == 144U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto overlaid(const Site at, const float4 overlay) -> float4 { return at.shown(source_over(at.linear(at.color), overlay)); }

// --- [LEGIBILITY]

template <typename Layer>
[[gnu::always_inline]] static inline auto scrim_measure(const effect_scrim record, const Layer_site<Layer> at, const float4 center) -> float {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const auto pictured = [&] {
        const float2 stored = float2(at.site.image.sample(linear, at.site.uv()).rg);
        return metal::mix(stored.x, stored.y, record.history);
    };
    const auto softened = [&] {
        const float own = straight_luma(center);
        return record.spread > 0.0F && record.own < 1.0F ? metal::mix(straight_luma(at.soft(at.site.position, metal::float2x2(record.spread))), own, record.own) : own;
    };
    return metal::max(record.measured != 0U ? pictured() : softened(), 0.0F);
}

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const effect_scrim record, const Layer_site<Layer> at) -> float4 {
    const float4 center = at.site.linear(at.center());
    const auto veiled = [&](const float behind) {
        const float inside = metal::min(behind - record.dark, record.light - behind);
        const float needed = metal::saturate(safe_div((record.pole < 0.5F ? record.dark : record.light) - behind, record.pole - behind));
        const float share = record.softness > 0.0F ? metal::smoothstep(0.0F, record.softness, inside) : 1.0F;
        const auto scrim = [&] { return at.site.shown(source_over(center, premultiply(float4(float3(record.pole), 1.0F), metal::min(record.limit, needed) * share))); };
        return inside > 0.0F ? scrim() : at.center();
    };
    return record.limit > 0.0F && at.site.contains(at.site.position) ? veiled(scrim_measure(record, at, center)) : at.center();
}

// --- [MAGNIFICATION]

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const effect_loupe record, const Layer_site<Layer> at) -> float4 {
    const Site site = at;
    const float pixel = site.pixel;
    const float2 local = site.position - site.bounds.xy;
    const float coverage = shape_coverage(region_contour(site, record.region).distance, pixel);
    const auto magnified = [&] {
        const float2 place = (float2(record.center) + (local - float2(record.anchor)) / record.zoom) / pixel;
        const float2 cell = metal::floor(place);
        const float2 across = place - cell;
        const float2 edge = metal::min(across, 1.0F - across) * (pixel * record.zoom);
        const float line = (1.0F - metal::smoothstep(0.0F, pixel, metal::min(edge.x, edge.y))) * metal::smoothstep(record.onset[0], record.onset[1], record.zoom);
        const bool marked = metal::all(cell == metal::floor(float2(record.center) / pixel) + float2(record.marked));
        const float4 seen = source_over(site.linear(at.clamped(site.bounds.xy + (cell + 0.5F) * pixel)), premultiply(marked ? record.mark : record.grid, line));
        return site.shown(metal::mix(site.linear(at.center()), seen, coverage));
    };
    return coverage > 0.0F && site.contains(site.position) ? magnified() : at.center();
}

// --- [LEVELS]

static inline auto level_surface(const effect_level record, const float2 share, const float2 size, const float2 waves, const float2 phase, const float height) -> float {
    const float2 weight = safe_div(waves.yx, float2(waves.x + waves.y), float2(0.5F));
    const float2 turn = 2.0F * (waves * share.x + phase);
    const float freedom = 4.0F * record.value * (1.0F - record.value) * height;
    const float climbed = record.meniscus * metal::exp(-safe_div(metal::min(share.x, 1.0F - share.x) * size.x, record.meniscus));
    const float rise = freedom * ((share.x - 0.5F) * record.tilt + record.amplitude * metal::dot(metal::sinpi(turn), weight) - climbed);
    const float slope = freedom * (record.tilt + math_tau * record.amplitude * metal::dot(waves * metal::cospi(turn), weight)) / size.x;
    return ((1.0F - record.value - share.y) * size.y + rise) * metal::rsqrt(1.0F + slope * slope);
}

static inline auto drawn(const effect_level record, const Site at) -> float4 {
    const float2 size = metal::max(record.region.rectangle.zw, 1e-4F);
    const float2 share = metal::saturate((at.position - at.bounds.xy - record.region.rectangle.xy) / size);
    const float inside = record.value > 0.0F ? shape_coverage(region_contour(at, record.region).distance, at.pixel) : 0.0F;
    const float4 body = metal::mix(record.top, record.bottom, metal::smoothstep(1.0F - record.value, 1.0F, share.y));
    const auto moving = [&] {
        const float2 waves(record.waves);
        const bool stirred = record.noise > 0.0F && record.amplitude > 0.0F;
        const float shift = stirred ? record.noise * gradient_noise(float3(share.x * metal::max(waves.x, waves.y), bearing(math_tau * record.phase[0])), record.seed) : 0.0F;
        const float front = level_surface(record, share, size, waves, float2(record.phase) + shift, 1.0F);
        const float behind = level_surface(record, share, size, waves.yx, float2(record.back_phase) + shift, record.back[0]);
        const float glow = record.crest * record.rim.a * metal::exp(metal::min(front, 0.0F) / metal::max(record.amplitude + record.meniscus, at.pixel));
        const float4 far_side = premultiply(record.top, record.back[1] * shape_coverage(behind, at.pixel));
        const float4 near_side = premultiply(float4(body.rgb + record.rim.rgb * glow, body.a), shape_coverage(front, at.pixel));
        const float4 rim = premultiply(record.rim, outline_coverage(front, metal::max(at.pixel, 1.0F), at.pixel));
        return source_over(far_side, source_over(near_side, rim));
    };
    return inside > 0.0F ? overlaid(at, inside * (record.value < 1.0F ? moving() : premultiply(body))) : at.color;
}

#endif
