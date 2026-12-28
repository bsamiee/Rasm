#pragma once

#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "regions.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct effect_layer_wave {
    packed_float4 turns MEANING("Waves in a turn around the middle, along the outline, in one sweep across the rectangle and through the width of the line");
    packed_float2 heading MEANING("Unit direction of the sweep, right and down");
    float period PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Widths of the line from one wave to the next along the outline, which holds a whole number of them. 0 counts by the turns")
        USUAL(0.0F, 16.0F);
    float drift MEANING("Turns the wave moves in one cycle, or laps of the outline where a period counts the waves");
    float offset MEANING("Turns from the middle of the top to the middle of a crest");
    periodic_pulse pulse MEANING("Level over one wave");
    float trough PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Level between two crests");
    float bend MEANING("Turns noise carries a wave off its place") USUAL(0.0F, 0.5F);
    float grain PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Features of that noise along the short side") USUAL(1.0F, 8.0F);
    float split MEANING("Turns the wave of red runs behind green, and blue ahead") USUAL(0.0F, 0.35F);
} effect_layer_wave;

typedef struct effect_layer_line {
    effect_layer_wave wave;
    packed_float4 across MEANING("Rectangle a sweep crosses, as origin and size in points. The region itself where it is empty");
    packed_float2 width PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points across the line at the rest of its wave and at the crest. Lengths in widths count the second") USUAL(0.0F, 16.0F);
    packed_float2 opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity at rest and at the crest");
    packed_float2 light PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Factor on the color at rest and at the crest, above 1 for light beyond white") USUAL(0.0F, 4.0F);
    packed_float2 part PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Start and length of the part that is drawn, in shares of the way around. A length of 0 draws all of it");
    packed_float2 corner MEANING("Share of half a side at each corner where the wave shows, 0 for the whole outline, and widths it runs past the curve at least");
    packed_float3 glow MEANING("Radius in widths of the light the line sheds, radii over which that ends, and its share");
    float place MEANING("Points from the outline to the edge the line keeps, negative inside");
    float side PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Where the line lies from that edge, -1 inside, 0 on both sides, 1 outside");
    float rounding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which the ends of a dash and of the drawn part are round");
    float tube PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light that comes from the depth of a round tube, 0 for flat paint");
    float phase PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a cycle the wave has moved");
    uint32_t first_color MEANING("First of the colors from the rest of the wave to its crest, evenly spaced");
    uint32_t color_count MEANING("Colors read. 0 takes the color of the style that draws the line");
} effect_layer_line;

static_assert(sizeof(effect_layer_wave) == 64U && alignof(effect_layer_wave) == 4U);
static_assert(sizeof(effect_layer_line) == 160U && alignof(effect_layer_line) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
static inline float effect_layer_line_reach(const effect_layer_line line) {
    const float widest = line.width.x > line.width.y ? line.width.x : line.width.y;
    const float shed = line.glow.z > 0.0F ? line.glow.x * line.glow.y * line.width.y : 0.0F;
    return line.place + 0.5F * (line.side + 1.0F) * widest + shed;
}

static inline float effect_layer_line_depth(const effect_layer_line line) {
    const float widest = line.width.x > line.width.y ? line.width.x : line.width.y;
    const float shed = line.glow.z > 0.0F ? line.glow.x * line.glow.y * line.width.y : 0.0F;
    return 0.5F * (1.0F - line.side) * widest + shed - line.place;
}
#else

// --- [COLORS]

template <typename Row>
static inline auto line_colors(const thread effect_layer_line& line, const float4 color, const Row row) {
    return [=, first = line.first_color, count = line.color_count](const float level) -> float4 {
        const auto mixed = [&] {
            const uint last = count - 1U;
            const float place = metal::saturate(level) * float(last);
            const uint low = uint(place);
            return unpremultiply(metal::mix(row(first + low), row(first + metal::min(low + 1U, last)), place - float(low)));
        };
        return count > 0U ? mixed() : color;
    };
}

// --- [WAVES]

[[gnu::always_inline]] static inline auto line_turns(
    const thread effect_layer_line& line, const Region_place around, const effect_layer_region region, const float2 point, const float through, const float pixel) -> float3 {
    const effect_layer_wave wave = line.wave;
    const float4 stated(line.across);
    const float4 swept = metal::all(stated.zw > 0.0F) ? stated : region.rectangle;
    const float2 inverse = 1.0F / metal::max(swept.zw, pixel);
    const float2 local = point - region.rectangle.xy - 0.5F * region.rectangle.zw;
    const float waves = wave.period > 0.0F ? around.place.length / around.place.period(metal::max(wave.period * line.width.y, pixel)) : wave.turns.y;
    const float3 turn(metal::precise::atan2(local.y, local.x), float2(-local.y, local.x) / metal::max(metal::length_squared(local), FLT_MIN));
    const float2 heading(wave.heading);
    const float3 sweep(metal::dot((point - swept.xy) * inverse - 0.5F, heading), heading * inverse);
    const metal::float4x3 places(turn / math_tau,
        float3(around.place.along, around.place.slope) / metal::max(around.place.length, FLT_MIN),
        sweep,
        float3(through, around.contour.slope) / metal::max(line.width.y, FLT_EPSILON));
    const auto bent = [&] {
        const float rate = wave.grain / metal::max(metal::min(region.rectangle.z, region.rectangle.w), pixel);
        const float4 noise = gradient_noise<float4>(local * rate + bearing(math_tau * line.phase), 0U);
        return wave.bend * float3(noise.w, noise.xy * rate);
    };
    const float moved = (wave.period > 0.0F ? waves : 1.0F) * wave.drift * line.phase - wave.offset;
    return places * float4(wave.turns.x, waves, wave.turns.zw) + (wave.bend != 0.0F ? bent() : float3(0.0F)) + float3(moved, 0.0F, 0.0F);
}

[[gnu::always_inline]] static inline auto line_level(const thread effect_layer_line& line, const effect_layer_region region, const float2 point, const float3 crest, const float span) -> float3 {
    const float2 half_size = 0.5F * region.rectangle.zw;
    const float2 local = point - region.rectangle.xy - half_size;
    const float3 raised = metal::mix(float3(line.wave.trough), float3(1.0F), crest);
    const auto cornered = [&] {
        const float2 kept = metal::min(half_size, metal::max(half_size * line.corner.x, corner_radius(region.radii, local) + line.corner.y * line.width.y));
        const float2 beyond = half_size - metal::abs(local) - kept;
        return raised * shape_coverage(metal::max(beyond.x, beyond.y), span);
    };
    return line.corner.x > 0.0F ? cornered() : raised;
}

static inline auto line_crest(const effect_layer_wave wave, const float3 turns, const float span) -> float3 {
    return pulse_mean(wave.pulse, float3(turns.x + wave.split * float3(-1.0F, 0.0F, 1.0F)), span * (metal::abs(turns.y) + metal::abs(turns.z)));
}

// --- [STROKES]

[[gnu::always_inline]] static inline auto line_width(const thread effect_layer_line& line, const Region_place around, const effect_layer_region region, const float2 point, const float pixel)
    -> float {
    const auto swollen = [&] {
        const float2 slope = around.contour.slope;
        const float2 nearest = point - around.contour.distance * safe_div(1.0F, metal::length_squared(slope)) * slope;
        const float3 crest = line_crest(line.wave, line_turns(line, around, region, nearest, 0.0F, pixel), pixel);
        return metal::mix(line.width.x, line.width.y, line_level(line, region, nearest, crest, pixel).y);
    };
    return line.width.x != line.width.y ? swollen() : line.width.y;
}

static inline auto line_dash(const thread effect_layer_line& line, const float3 turns, const Shape_contour middle, const float width, const float stroke, const float even, const float pixel)
    -> float {
    const float hold = line.wave.pulse.hold;
    const float run = safe_div(1.0F, metal::length(turns.yz));
    const float resolved = metal::saturate(metal::min(hold, 1.0F - hold) * run / pixel - 1.0F);
    const auto ended = [&] {
        const float2 extent = 0.5F * float2(hold * run, width);
        const auto dash = rounded_box(extent, line.rounding * metal::min(extent.x, extent.y));
        const auto shape = dash(Dual<2>(run * (turns.x - metal::rint(turns.x)), run * turns.yz), Dual<2>(middle.distance, middle.slope));
        return metal::saturate(safe_div(Shape_contour{shape.distance.value, shape.distance.slope, shape.width}.area(float2(pixel)), stroke));
    };
    return resolved > 0.0F ? metal::mix(even, ended(), resolved) : even;
}

static inline auto tube_light(const float distance, const float width, const float band) -> float {
    const auto depth = [](const float2 across) {
        const float2 at = metal::clamp(across, -1.0F, 1.0F);
        return 2.0F * M_1_PI_F * (at * metal::sqrt(1.0F - at * at) + metal::asin(at));
    };
    const float2 ends = depth((2.0F * distance + band * float2(1.0F, -1.0F)) / width);
    return 0.5F * (ends.x - ends.y) * width / band;
}

template <typename Ink>
[[gnu::always_inline]] static inline auto drawn(const thread effect_layer_line& line, const Site at, const Region_place around, const effect_layer_region region, const Ink ink) -> Lit_layer {
    const float pixel = at.pixel;
    const float2 point = at.position - at.bounds.xy;
    const float radius = line.glow.z > 0.0F ? line.glow.x * line.width.y : 0.0F;
    const float from_edge = around.contour.distance - line.place;
    const auto shown = [&]() -> Lit_layer {
        const float width = line_width(line, around, region, point, pixel);
        const Shape_contour middle{from_edge - 0.5F * line.side * width, around.contour.slope};
        const auto partial = [&] {
            const float2 extent = 0.5F * float2(line.part.y * around.place.length, width);
            return shape_repeated(
                rounded_box(extent, line.rounding * metal::min(extent.x, extent.y)), middle, around.place, around.place.length, (line.part.x + 0.5F * line.part.y) * around.place.length);
        };
        const Shape_contour shape = line.part.y > 0.0F && line.part.y < 1.0F ? partial() : middle.outlined(width);
        const float stroke = shape.area(float2(pixel));
        const float away = metal::max(shape.distance, 0.0F);
        const float span = pixel + 2.0F * away;
        const float3 turns = line_turns(line, around, region, point, metal::clamp(middle.distance, -0.5F * width, 0.5F * width), pixel);
        const float3 even = line_crest(line.wave, turns, span);
        const bool rounded = line.rounding > 0.0F && line.wave.pulse.rise + line.wave.pulse.fall == 0.0F && line.wave.pulse.hold < 1.0F;
        const float3 crest = rounded && stroke > 0.0F ? float3(line_dash(line, turns, middle, width, stroke, even.y, pixel)) : even;
        const float3 level = line_level(line, region, point, crest, span);
        const float4 color = ink(level.y);
        const float3 paint = line.wave.split != 0.0F ? float3(ink(level.x).r, color.g, ink(level.z).b) : color.rgb;
        const auto thrown = [&] {
            const float squared = (away / radius) * (away / radius);
            const float end = squared / (line.glow.y * line.glow.y);
            const float window = metal::saturate(1.0F - end * end);
            return line.glow.z * (1.0F - stroke) * window * window / (1.0F + squared);
        };
        const float shed = radius > 0.0F && line.glow.y > 0.0F ? thrown() : 0.0F;
        const float steepness = metal::length(middle.slope);
        const auto bore = [&] { return stroke * safe_div(tube_light(middle.distance, width, pixel * steepness), middle.outlined(width).area(float2(pixel))); };
        const float gathered = line.tube > 0.0F && stroke > 0.0F && steepness > 0.0F ? metal::mix(stroke, bore(), line.tube) : stroke;
        const float opacity = color.a * metal::mix(line.opacity.x, line.opacity.y, level.y);
        const float4 matter(paint * (opacity * (stroke + shed)), opacity * (stroke + shed));
        const float3 lit = paint * (opacity * (gathered + shed) * metal::mix(line.light.x, line.light.y, level.y));
        return {float4(metal::min(lit, matter.rgb), matter.a), metal::max(lit - matter.rgb, 0.0F)};
    };
    return metal::abs(from_edge) <= metal::max(line.width.x, line.width.y) + radius * line.glow.y + pixel ? shown() : Lit_layer{float4(0.0F), float3(0.0F)};
}
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

// --- [PRESETS] -------------------------------------------------------------------------

#define PAINTED(rest) .width = {1.0F, 1.0F}, .opacity = {rest, 1.0F}, .light = {1.0F, 1.0F}
#define HALO .glow = {3.0F, 3.0F, 1.0F}
#define EVEN .pulse = {0.0F, 1.0F, 0.0F}
#define SWUNG .pulse = {0.5F, 0.0F, 0.5F}
#define AROUND(count) .turns = {count, 0.0F, 0.0F, 0.0F}

PRESET effect_layer_line effect_layer_line_solid = {.wave = {EVEN}, PAINTED(1.0F)};
PRESET effect_layer_line effect_layer_line_glow = {.wave = {EVEN}, PAINTED(1.0F), HALO};
PRESET effect_layer_line effect_layer_line_rotating = {.wave = {AROUND(1.0F), .drift = -1.0F, .offset = 0.5F, SWUNG}, PAINTED(1.0F)};
PRESET effect_layer_line effect_layer_line_aurora = {.wave = {AROUND(1.0F), .drift = 1.0F, .pulse = {1.0F, 0.0F, 0.0F}, .bend = 0.1F, .grain = 2.0F, .split = 1.0F / 3.0F}, PAINTED(1.0F)};
PRESET effect_layer_line effect_layer_line_sheen = {
    .wave = {.turns = {0.0F, 0.0F, 0.5F, 0.0F}, .heading = {0.70710678F, 0.70710678F}, .drift = -1.0F, .offset = 0.5F, .pulse = {0.1F, 0.0F, 0.1F}}, PAINTED(1.0F)
};
PRESET effect_layer_line effect_layer_line_ring = {.wave = {.turns = {0.0F, 0.0F, 0.0F, 1.0F}, .pulse = {0.25F, 0.0F, 0.25F}}, PAINTED(1.0F)};
PRESET effect_layer_line effect_layer_line_chromatic = {.wave = {.turns = {0.0F, 0.0F, 0.0F, 0.5F}, .offset = 0.375F, .pulse = {0.5F, 0.25F, 0.0F}, .split = 0.175F}, PAINTED(1.0F)};
PRESET effect_layer_line effect_layer_line_dashed = {.wave = {.period = 6.0F, .drift = 1.0F, .pulse = {0.0F, 0.6F, 0.0F}}, PAINTED(0.0F)};
PRESET effect_layer_line effect_layer_line_ants = {
    .wave = {.turns = {0.0F, 0.0F, 0.1F, 0.0F}, .heading = {0.70710678F, 0.70710678F}, .drift = -1.0F, .pulse = {0.0F, 0.5F, 0.0F}}, .across = {0.0F, 0.0F, 1.0F, 1.0F}, PAINTED(0.0F)
};
PRESET effect_layer_line effect_layer_line_breathing = {.wave = {.drift = 1.0F, SWUNG}, PAINTED(0.55F), HALO};
PRESET effect_layer_line effect_layer_line_brackets = {.wave = {EVEN}, PAINTED(0.0F), .corner = {0.2F, 4.0F}};
PRESET effect_layer_line effect_layer_line_snap = {.wave = {.drift = 1.0F, SWUNG, .trough = 0.65F}, PAINTED(0.65F), .corner = {0.16F, 4.0F}};
PRESET effect_layer_line effect_layer_line_neon = {
    .wave = {AROUND(1.0F), .drift = -1.0F, .offset = 0.5F, .pulse = {0.17F, 0.1F, 0.17F}}, .width = {1.0F, 1.0F}, .opacity = {0.85F, 1.0F}, .light = {1.0F, 2.0F}, HALO, .tube = 1.0F
};
PRESET effect_layer_line effect_layer_line_shimmer = {.wave = {AROUND(3.0F), .drift = 1.0F, SWUNG, .bend = 0.45F, .grain = 3.0F}, PAINTED(1.0F)};

#undef PAINTED
#undef HALO
#undef EVEN
#undef SWUNG
#undef AROUND
