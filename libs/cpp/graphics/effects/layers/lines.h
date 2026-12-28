#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "regions.h"
#include "tube.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(form) periodic_pulse {
    float rise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a period over which it rises");
    float hold PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a period it stays at its height, whose middle lies at a whole turn");
    float fall PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a period over which it falls");
} periodic_pulse;

typedef struct SUBJECT(form) effect_layer_wave {
    packed_float4 turns PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Waves in a turn around the middle, along the outline, in one sweep across the rectangle and through the width of the line")
        USUAL(0.0F, 4.0F);
    packed_float2 heading PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Unit direction of the sweep, right and down");
    float period PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Widths of the line from one wave to the next along the outline, which holds a whole number of them. 0 counts by the turns")
        USUAL(0.0F, 16.0F);
    float drift PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Turns the wave moves in one cycle, or laps of the outline where a period counts the waves") USUAL(-1.0F, 1.0F);
    float offset PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Turns from the middle of the top to the middle of a crest") USUAL(0.0F, 1.0F);
    periodic_pulse pulse MEANING("Level over one wave");
    float trough PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Level between two crests");
    float bend PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Turns noise carries a wave off its place") USUAL(0.0F, 0.5F);
    float grain PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Features of that noise along the short side") USUAL(1.0F, 8.0F);
    float split PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Turns the wave of red runs behind green, and blue ahead") USUAL(0.0F, 0.35F);
} effect_layer_wave;

typedef struct SUBJECT(form) effect_layer_line {
    effect_layer_wave wave;
    packed_float4 across PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Rectangle a sweep crosses, as origin and size in points. The region itself where it is empty") USUAL(0.0F, 1024.0F);
    packed_float2 width PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points across the line at the rest of its wave and at the crest. Lengths in widths count the second") USUAL(0.0F, 16.0F);
    packed_float2 opacity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Opacity at rest and at the crest");
    packed_float2 light PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Factor on the color at rest and at the crest, above 1 for light beyond white") USUAL(0.0F, 4.0F);
    packed_float2 part PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Start and length of the part that is drawn, in shares of the way around. A length of 0 draws all of it");
    packed_float2 corner PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Share of half a side at each corner where the wave shows, 0 for the whole outline, and widths it runs past the curve at least")
        USUAL(0.0F, 4.0F);
    packed_float3 glow PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Radius in widths of the light the line sheds, radii over which that ends, and its share") USUAL(0.0F, 4.0F);
    float place PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Points from the outline to the edge the line keeps, negative inside") USUAL(-16.0F, 16.0F);
    float side PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Where the line lies from that edge, -1 inside, 0 on both sides, 1 outside");
    float rounding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which the ends of a dash and of the drawn part are round");
    float tube PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light that comes from the depth of a round tube, 0 for flat paint");
    float phase PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a cycle the wave has moved");
    uint32_t first_color MEANING("First of the colors from the rest of the wave to its crest, evenly spaced");
    uint32_t color_count MEANING("Colors read. 0 takes the color of the style that draws the line");
    float standing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the colors count the turn around the middle in place of the wave, which then moves light over colors that stand still");
    uint32_t reserved[3];
} effect_layer_line;

static_assert(sizeof(periodic_pulse) == 12U && alignof(periodic_pulse) == 4U);
static_assert(sizeof(effect_layer_wave) == 64U && alignof(effect_layer_wave) == 4U);
static_assert(sizeof(effect_layer_line) == 176U && alignof(effect_layer_line) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline float pulse_level(const periodic_pulse pulse, const float turns) {
    const float from = turns + pulse.rise + 0.5F * pulse.hold;
    const float passed = from - __builtin_floorf(from);
    const float beyond = passed - pulse.rise - pulse.hold;
    const float rising = passed < pulse.rise ? passed / pulse.rise : 1.0F;
    const float falling = beyond <= 0.0F ? 0.0F : beyond < pulse.fall ? beyond / pulse.fall : 1.0F;
    return rising * rising * (3.0F - 2.0F * rising) * (1.0F - falling * falling * (3.0F - 2.0F * falling));
}

MEANING("Number a line takes between the rest of its wave and the crest, as its opacity and its light do") static inline float effect_layer_raised(const packed_float2 ends, const float level) {
    return ends.x + (ends.y - ends.x) * level;
}

MEANING("Straight color a share of the way between two premultiplied ones") static inline simd_float4 effect_layer_tone(const simd_float4 first, const simd_float4 last, const float share) {
    const float alpha = first.w + (last.w - first.w) * share;
    const float gain = alpha > 0.0F ? 1.0F / alpha : 0.0F;
    const simd_float4 tone = {gain * (first.x + (last.x - first.x) * share), gain * (first.y + (last.y - first.y) * share), gain * (first.z + (last.z - first.z) * share), alpha};
    return tone;
}

#ifndef __METAL_VERSION__

MEANING("Level of a line at a turn of its wave, from its trough to 1 at a crest") static inline float effect_layer_wave_level(const effect_layer_wave wave, const float turns) {
    return wave.trough + (1.0F - wave.trough) * pulse_level(wave.pulse, turns);
}

MEANING("Color of a line a share of the way from the first of its own premultiplied colors to the last") static inline simd_float4 effect_layer_line_tone(
    const simd_float4* const colors, const uint32_t count, const float share) {
    const float place = (share < 0.0F ? 0.0F : share > 1.0F ? 1.0F : share) * STATIC_CAST(float, count - 1U);
    const uint32_t low = STATIC_CAST(uint32_t, place);
    return effect_layer_tone(colors[low], colors[low + 1U < count ? low + 1U : low], place - STATIC_CAST(float, low));
}

MEANING("Straight color of a line at a turn of its wave, with its light, as red runs behind green there and blue ahead") static inline simd_float4 effect_layer_line_shown(
    const effect_layer_line line, const simd_float4* const colors, const uint32_t count, const float turns) {
    const float level = effect_layer_wave_level(line.wave, turns);
    const float light = effect_layer_raised(line.light, level);
    const simd_float4 red = effect_layer_line_tone(colors, count, effect_layer_wave_level(line.wave, turns - line.wave.split));
    const simd_float4 green = effect_layer_line_tone(colors, count, level);
    const simd_float4 blue = effect_layer_line_tone(colors, count, effect_layer_wave_level(line.wave, turns + line.wave.split));
    const simd_float4 shown = {light * red.x, light * green.y, light * blue.z, green.w * effect_layer_raised(line.opacity, level)};
    return shown;
}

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
            return effect_layer_tone(row(first + low), row(first + metal::min(low + 1U, last)), place - float(low));
        };
        return count > 0U ? mixed() : color;
    };
}

// --- [WAVES]

struct Outlined_line {
    const thread effect_layer_line& line;
    Region_place around;
    effect_layer_region region;
    float pixel;

    auto local(const float2 point) const -> float2 { return point - region_middle(region); }

    [[gnu::always_inline]] auto turns(const float2 point, const float through) const -> float3 {
        const effect_layer_wave wave = line.wave;
        const float4 stated(line.across);
        const float4 swept = metal::all(stated.zw > 0.0F) ? stated : region.rectangle;
        const float2 inverse = 1.0F / metal::max(swept.zw, pixel);
        const float2 at = local(point);
        const float waves = wave.period > 0.0F ? around.place.count(metal::max(wave.period * line.width.y, pixel)) : wave.turns.y;
        const float3 turn(metal::precise::atan2(at.y, at.x), float2(-at.y, at.x) / metal::max(metal::length_squared(at), FLT_MIN));
        const float2 heading(wave.heading);
        const float3 sweep(metal::dot((point - swept.xy) * inverse - 0.5F, heading), heading * inverse);
        const metal::float4x3 places(turn / math_tau, around.place.turns(), sweep, float3(through, around.contour.slope) / metal::max(line.width.y, FLT_EPSILON));
        const auto bent = [&] {
            const float rate = wave.grain / metal::max(metal::min(region.rectangle.z, region.rectangle.w), pixel);
            const float4 noise = perlin_noise<float4>(at * rate + bearing(math_tau * line.phase), 0U);
            return wave.bend * float3(noise.w, noise.xy * rate);
        };
        const float moved = (wave.period > 0.0F ? waves : 1.0F) * wave.drift * line.phase - wave.offset;
        return places * float4(wave.turns.x, waves, wave.turns.zw) + (wave.bend != 0.0F ? bent() : float3(0.0F)) + float3(moved, 0.0F, 0.0F);
    }

    auto crest(const float3 turns, const float span) const -> float3 {
        const periodic_pulse pulse = line.wave.pulse;
        const float first = pulse.rise + 0.5F * pulse.hold;
        const auto grown = [](const float3 share) { return share * share * share * (1.0F - 0.5F * share); };
        const auto passed = [&](const float3 share) {
            const float3 up = metal::saturate(share / metal::max(pulse.rise, FLT_MIN));
            const float3 down = metal::saturate((share - pulse.rise - pulse.hold) / metal::max(pulse.fall, FLT_MIN));
            return pulse.rise * grown(up) + metal::clamp(share - pulse.rise, float3(0.0F), float3(pulse.hold)) + pulse.fall * (down - grown(down));
        };
        const auto level = [&](const float3 share) { return lanes_of<3, float>([&](const int color) { return pulse_level(pulse, share[color] - first); }); };
        const float3 split = turns.x + line.wave.split * float3(-1.0F, 0.0F, 1.0F);
        return periodic_mean(split + first, span * (metal::abs(turns.y) + metal::abs(turns.z)), float3(pulse.hold + 0.5F * (pulse.rise + pulse.fall)), passed, level);
    }

    [[gnu::always_inline]] auto level(const float2 point, const float3 crested, const float span) const -> float3 {
        const float2 half_size = 0.5F * region.rectangle.zw;
        const float2 at = local(point);
        const float3 raised = metal::mix(float3(line.wave.trough), float3(1.0F), crested);
        const auto cornered = [&] {
            const float2 kept = metal::min(half_size, metal::max(half_size * line.corner.x, corner_radius(region.radii, at) + line.corner.y * line.width.y));
            const float2 beyond = half_size - metal::abs(at) - kept;
            return raised * shape_coverage(metal::max(beyond.x, beyond.y), span);
        };
        return line.corner.x > 0.0F ? cornered() : raised;
    }

    [[gnu::always_inline]] auto width(const float2 point) const -> float {
        const auto swollen = [&] {
            const float2 slope = around.contour.slope;
            const float2 nearest = point - around.contour.distance * safe_div(1.0F, metal::length_squared(slope)) * slope;
            return metal::mix(line.width.x, line.width.y, level(nearest, crest(turns(nearest, 0.0F), pixel), pixel).y);
        };
        return line.width.x != line.width.y ? swollen() : line.width.y;
    }
};

// --- [STROKES]

MEANING("Shape drawn once in each turn along an outline. Turns hold the place in them and its change, period the length of one") template <typename Shape>
static inline auto shape_repeated(const Shape shape, const Shape_contour contour, const float3 turns, const float period) -> Shape_contour {
    const float own = turns.x - metal::rint(turns.x);
    const auto drawn = [&](const float turn) { return shape(Dual<2>(period * turn, period * turns.yz), Dual<2>(contour.distance, contour.slope)); };
    return Shape_contour::of(shape_union(drawn(own), drawn(own - metal::copysign(1.0F, own)), 0.0F));
}

static inline auto dashed_outline(const Shape_contour contour, const float3 turns, const float width, const float share, const float roundness, const float pixel = 1.0F) -> float {
    const float period = safe_div(1.0F, metal::length(turns.yz));
    const float length = share * period;
    const float corner = 0.5F * roundness * metal::min(length, width);
    const float resolved = corner > 0.0F ? metal::saturate(metal::min(length, period - length) / pixel - 1.0F) : 0.0F;
    const auto averaged = [&] {
        const float filled = 1.0F - safe_div((4.0F - M_PI_F) * corner * corner, length * width);
        return contour.outlined(width).area(float2(pixel)) * strip_coverage(turns.x, pixel * (metal::abs(turns.y) + metal::abs(turns.z)), filled * share);
    };
    const auto drawn = [&] { return shape_repeated(rounded_box(0.5F * float2(length, width), corner), contour, turns, period).area(float2(pixel)); };
    return resolved > 0.0F ? metal::mix(averaged(), drawn(), resolved) : averaged();
}

template <typename Ink>
[[gnu::always_inline]] static inline auto drawn(const thread effect_layer_line& line, const Site at, const Region_place around, const effect_layer_region region, const Ink ink) -> Lit_layer {
    const float pixel = at.pixel;
    const float2 point = at.position - at.bounds.xy;
    const float radius = line.glow.z > 0.0F ? line.glow.x * line.width.y : 0.0F;
    const float from_edge = around.contour.distance - line.place;
    const Outlined_line outlined{line, around, region, pixel};
    const auto shown = [&]() -> Lit_layer {
        const float width = outlined.width(point);
        const Shape_contour middle{from_edge - 0.5F * line.side * width, around.contour.slope};
        const auto partial = [&] {
            const float2 extent = 0.5F * float2(line.part.y * around.place.length, width);
            const float3 turns = around.place.turns() - float3(line.part.x + 0.5F * line.part.y, 0.0F, 0.0F);
            return shape_repeated(rounded_box(extent, line.rounding * metal::min(extent.x, extent.y)), middle, turns, around.place.length);
        };
        const Shape_contour shape = line.part.y > 0.0F && line.part.y < 1.0F ? partial() : middle.outlined(width);
        const float stroke = shape.area(float2(pixel));
        const float away = metal::max(shape.distance, 0.0F);
        const float span = pixel + 2.0F * away;
        const float3 turns = outlined.turns(point, metal::clamp(middle.distance, -0.5F * width, 0.5F * width));
        const float3 even = outlined.crest(turns, span);
        const bool rounded = line.rounding > 0.0F && line.wave.pulse.rise + line.wave.pulse.fall == 0.0F && line.wave.pulse.hold < 1.0F;
        const auto dashed = [&] { return metal::saturate(dashed_outline(middle, turns, width, line.wave.pulse.hold, line.rounding, pixel) / stroke); };
        const float3 crest = rounded && stroke > 0.0F ? float3(dashed()) : even;
        const float3 level = outlined.level(point, crest, span);
        const float2 local = outlined.local(point);
        const float3 tone = line.standing > 0.0F ? metal::mix(level, float3(metal::fract(metal::precise::atan2(local.y, local.x) / math_tau)), line.standing) : level;
        const float4 color = ink(tone.y);
        const float3 paint = line.wave.split != 0.0F ? float3(ink(tone.x).r, color.g, ink(tone.z).b) : color.rgb;
        const float shed = line.glow.z > 0.0F ? line.glow.z * (1.0F - stroke) * effect_layer_tube_glow(away, float2(radius, line.glow.y)) : 0.0F;
        const float steepness = metal::length(middle.slope);
        const auto bore = [&] { return stroke * safe_div(4.0F * M_1_PI_F * tube_path(middle.distance, width, pixel * steepness, 1.0F), middle.outlined(width).area(float2(pixel))); };
        const float gathered = line.tube > 0.0F && stroke > 0.0F && steepness > 0.0F ? metal::mix(stroke, bore(), line.tube) : stroke;
        const float opacity = color.a * effect_layer_raised(line.opacity, level.y);
        const float4 matter(paint * (opacity * (stroke + shed)), opacity * (stroke + shed));
        const float3 lit = paint * (opacity * (gathered + shed) * effect_layer_raised(line.light, level.y));
        return {float4(metal::min(lit, matter.rgb), matter.a), metal::max(lit - matter.rgb, 0.0F)};
    };
    return metal::abs(from_edge) <= metal::max(line.width.x, line.width.y) + radius * line.glow.y + pixel ? shown() : Lit_layer{float4(0.0F), float3(0.0F)};
}
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
