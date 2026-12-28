#pragma once

#include "forms.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/response.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "lines.h"
#include "regions.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_layer_most_styles = 64, effect_layer_most_lamps = 32 };

PRESET float effect_layer_style_deviations = 3.0F;

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) effect_layer_style_measure : uint32_t {
    effect_layer_style_measure_blurred MEANING("The shape itself, blurred. A hairline throws a faint shadow, as it holds back little light"),
    effect_layer_style_measure_distance MEANING("Distance from the outline. A hairline glows as brightly as a disc")
} effect_layer_style_measure;

typedef enum effect_layer_style_side : uint32_t {
    effect_layer_style_side_behind MEANING("Under the layer, and seen through it where it is clear"),
    effect_layer_style_side_around MEANING("Under the layer and cut out beneath it"),
    effect_layer_style_side_within MEANING("Inside the shape. A blurred copy then darkens or lights what it leaves open, as a shadow cast into a hole does"),
    effect_layer_style_side_over MEANING("Over the layer and what surrounds it")
} effect_layer_style_side;

typedef enum effect_layer_ink : uint32_t {
    effect_layer_ink_even MEANING("The color of the style"),
    effect_layer_ink_regions MEANING("One color for each region, mixed where they run together"),
    effect_layer_ink_content MEANING("The layer itself, carried from the edge of each region into the joint between them")
} effect_layer_ink;

typedef struct effect_layer_style {
    packed_float4 color MEANING("Linear Rec.709 and opacity, a factor on the ink of regions and content");
    packed_float2 offset MEANING("Points right and down from the shape to its copy");
    packed_float2 facing MEANING("Direction right and down from which the style is lit. It shows on the side turned that way, 0 for all around");
    float height PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points the shape stands above what it shades. Above 0 each lamp throws a copy, and sets its offset and softness")
        USUAL(0.0F, 64.0F);
    float spread MEANING("Points the copy grows before it fades, or shrinks below 0") USUAL(-16.0F, 16.0F);
    float radius PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points over which the edge of the copy fades") USUAL(0.0F, 64.0F);
    float falloff PARAMETER(parameter_unit_one, 0.01F, 16.0F, "Power on the share, above 1 to gather it near the shape") USUAL(0.5F, 3.0F);
    float noise PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the style broken into grains of a pixel");
    uint32_t seed;
    uint32_t first_knot MEANING("First of the field_knot rows that bend the share, from 0 where the style ends to 1 at its fullest");
    uint32_t knot_count MEANING("Knots of that curve, 0 for none");
    uint32_t line MEANING("effect_layer_line row this style draws along the copy, counted from 1. 0 fills the copy");
    effect_layer_style_measure measure;
    effect_layer_style_side side;
    uint32_t mirrored PARAMETER(parameter_unit_one, 0U, 1U, "1 to take the difference to a copy shifted the other way, as satin does");
    Blending_parameters blending;
    effect_layer_ink ink;
    uint32_t first_color MEANING("First of the premultiplied colors the regions take in order");
    float pull PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Farthest the content of a region is carried into a joint") USUAL(0.0F, 64.0F);
    uint32_t reserved;
} effect_layer_style;

typedef struct effect_layer_styles {
    effect_layer_outline_source source MEANING("What carries the styles. Opacity with one region reads the distances of that region from the picture beside the layer");
    float flow MEANING("Points over which regions run together");
    packed_float2 origin MEANING("Place of the layer's corner among the lamps, in points right and down");
    uint32_t regions PARAMETER(parameter_unit_one, 0U, effect_layer_most_regions, "effect_layer_region rows after the record");
    uint32_t styles PARAMETER(parameter_unit_one, 0U, effect_layer_most_styles, "effect_layer_style rows after the regions, drawn in order from the bottom up");
    uint32_t lines MEANING("effect_layer_line rows after the styles");
    uint32_t lamps PARAMETER(parameter_unit_one, 0U, effect_layer_most_lamps, "metal_light rows after the lines, then the knots. Lengths are points, x to the right, y up and z toward the viewer");
} effect_layer_styles;

static_assert(sizeof(effect_layer_style) == 128U && alignof(effect_layer_style) == 4U && __builtin_offsetof(effect_layer_style, blending) == 80U);
static_assert(sizeof(effect_layer_styles) == 32U && alignof(effect_layer_styles) == 4U);

// --- [PRESETS]

PRESET effect_layer_style effect_layer_style_shadow = {.color = {0.0F, 0.0F, 0.0F, 0.35F}, .offset = {0.0F, 4.0F}, .radius = 16.0F, .falloff = 1.0F};
PRESET effect_layer_style effect_layer_style_lifted = {.color = {0.0F, 0.0F, 0.0F, 0.5F}, .height = 12.0F, .falloff = 1.0F, .side = effect_layer_style_side_around};
PRESET effect_layer_style effect_layer_style_glow = {
    .color = {1.0F, 1.0F, 1.0F, 0.6F}, .radius = 18.0F, .falloff = 1.0F, .measure = effect_layer_style_measure_distance, .side = effect_layer_style_side_around
};
PRESET effect_layer_style effect_layer_style_inner_shadow = {.color = {0.0F, 0.0F, 0.0F, 0.35F}, .offset = {0.0F, 2.0F}, .radius = 8.0F, .falloff = 1.0F, .side = effect_layer_style_side_within};
PRESET effect_layer_style effect_layer_style_inner_glow = {
    .color = {1.0F, 1.0F, 1.0F, 0.5F}, .radius = 12.0F, .falloff = 1.0F, .measure = effect_layer_style_measure_distance, .side = effect_layer_style_side_within
};
PRESET effect_layer_style effect_layer_style_satin = {
    .color = {0.0F, 0.0F, 0.0F, 0.3F}, .offset = {6.0F, 6.0F}, .radius = 14.0F, .falloff = 1.0F, .side = effect_layer_style_side_within, .mirrored = 1U
};
PRESET effect_layer_style effect_layer_style_rim = {
    .color = {1.0F, 1.0F, 1.0F, 0.7F}, .facing = {-0.70710678F, -0.70710678F}, .radius = 5.0F, .falloff = 1.0F, .measure = effect_layer_style_measure_distance, .side = effect_layer_style_side_within
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

MEANING(
    "Points by which the shadow of a lamp strays and softens for each point a shape stands above what it shades. The bounds are the place of the layer among the lamps, as origin and size in points")

static inline float effect_layer_lamp_lean(const metal_light lamp, const simd_float4 bounds) {
    const float steepest = 4.0F;
    const bool distant = lamp.shape == metal_light_shape_distant;
    const float left = __builtin_fabsf(lamp.center.x - (distant ? 0.0F : bounds.x));
    const float right = __builtin_fabsf(lamp.center.x - (distant ? 0.0F : bounds.x + bounds.z));
    const float top = __builtin_fabsf(lamp.center.y + (distant ? 0.0F : bounds.y));
    const float bottom = __builtin_fabsf(lamp.center.y + (distant ? 0.0F : bounds.y + bounds.w));
    const float beside = __builtin_hypotf(left > right ? left : right, top > bottom ? top : bottom);
    const float across = __builtin_hypotf(__builtin_hypotf(lamp.across.x, lamp.across.y), lamp.across.z);
    const float slope = beside / lamp.center.z;
    const float breadth = distant ? __builtin_tanf(lamp.angular_radius) * __builtin_hypotf(1.0F, slope) : across / lamp.center.z;
    const float lean = slope + 0.5F * effect_layer_style_deviations * breadth;
    return lamp.center.z <= 0.0F ? 0.0F : lean < steepest ? lean : steepest;
}

static inline float effect_layer_style_reach(const effect_layer_style style, const effect_layer_line line, const float lean) {
    const float across = __builtin_fabsf(style.offset.x);
    const float down = __builtin_fabsf(style.offset.y);
    const float moved = (across > down ? across : down) + style.height * lean;
    const float grown = style.spread > 0.0F ? style.spread : 0.0F;
    const float along = style.line > 0U ? effect_layer_line_reach(line) : 0.0F;
    const float thrown = style.radius + grown;
    return moved + (along > thrown ? along : thrown);
}
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [ROWS]

struct Layer_rows {
    const device effect_layer_region* regions;
    const device effect_layer_style* styles;
    const device effect_layer_line* lines;
    const device metal_light* lamps;
    const device field_knot* knots;

    static auto after(const device uchar* const payload, const uint regions, const uint styles, const uint lines, const uint lamps) -> Layer_rows {
        const device auto* const first = reinterpret_cast<const device effect_layer_region*>(payload);
        const device auto* const second = reinterpret_cast<const device effect_layer_style*>(first + regions);
        const device auto* const third = reinterpret_cast<const device effect_layer_line*>(second + styles);
        const device auto* const fourth = reinterpret_cast<const device metal_light*>(third + lines);
        return {first, second, third, fourth, reinterpret_cast<const device field_knot*>(fourth + lamps)};
    }
};

struct Layer_stack {
    float4 ground;
    float4 layer;
    float cover;
    float3 light = float3(0.0F);

    auto merged() const -> Layer_stack { return {finished().matter, float4(0.0F), 0.0F, light}; }

    auto finished() const -> Lit_layer { return {ground * (1.0F - cover) + layer, light}; }
};

struct Outline_run {
    Region_place place;
    effect_layer_region region;
};

// --- [SHAPES]

template <typename Layer>
struct Styled_shape {
    Layer_site<Layer> at;
    effect_layer_outline_source source;
    const device effect_layer_region* regions;
    uint count;
    float flow;
    float2 middle = float2(0.0F);
    float2 inverse = float2(1.0F);

    auto drawn_by_opacity() const -> bool { return source == effect_layer_outline_source_alpha; }

    auto measured() const -> bool { return !drawn_by_opacity() || count > 0U; }

    auto opacity(const float2 offset, const float deviation) const -> float {
        const float2 place = at.site.position - offset;
        return deviation > 0.0F ? at.soft(place, metal::float2x2(deviation)).a : at.sample(place).a;
    }

    auto traced(const float2 offset, const float deviation) const -> Shape_contour {
        const Steps<effect_most_reads> steps(metal::max(at.site.reads, 1U));
        const auto turned = rotation(math_tau * sample_sequence(as_type<uint2>(int2(metal::floor(at.site.texel()))), 0U, 0U)(0U).scalar());
        const float3 sum = fold(steps, float3(0.0F), [&](const uint index, const float3 held) {
            const float2 away = turned * fibonacci_point(index, steps.count).gaussian();
            const float seen = at.sample(at.site.position - offset + deviation * away).a;
            return held + seen * float3(1.0F, away);
        });
        const float least = 0.5F / float(steps.count);
        const float covered = metal::clamp(sum.x / float(steps.count), least, 1.0F - least);
        return {-deviation * normal_quantile(covered), safe_normalize(-sum.yz)};
    }

    auto run(const float2 offset, const float deviation) const -> Outline_run {
        const float2 local = at.site.position - offset - at.site.bounds.xy - middle;
        const Site moved = with<&Site::position>(at.site, at.site.bounds.xy + middle + local * inverse);
        const auto stretched = [&](const Region_place place) -> Region_place {
            const float2 slope = place.contour.slope * inverse;
            const float squeezed = safe_div(metal::length(slope), metal::length(place.contour.slope), 1.0F);
            return {{place.contour.distance / squeezed, slope / squeezed, place.contour.width / squeezed}, {place.place.along, place.place.slope * inverse, place.place.length}};
        };
        const auto placed = [&](const effect_layer_region region) -> Outline_run { return {stretched(region_place(moved, region)), region}; };
        const effect_layer_region whole{.rectangle = float4(0.0F, 0.0F, at.site.bounds.zw)};
        const auto joined = [&]() -> Outline_run {
            const float2 point = moved.position - moved.bounds.xy;
            const Shape_contour contour =
                regions_joined(point, [&](const uint index) { return regions[index]; }, count, Shape_join<float>{flow, 0.0F}, [](const uint, const Shape_contour) { return 0.0F; }).contour();
            const float4 corners = fold(Steps<effect_layer_most_regions>(count), float4(INFINITY, INFINITY, -INFINITY, -INFINITY), [&](const uint index, const float4 held) {
                const float4 rectangle = regions[index].rectangle;
                return float4(metal::min(held.xy, rectangle.xy), metal::max(held.zw, rectangle.xy + rectangle.zw));
            });
            const effect_layer_region around{.rectangle = float4(corners.xy, corners.zw - corners.xy)};
            return {stretched({contour, Region_shape::of(around).place(point - region_middle(around), contour)}), around};
        };
        const auto unmeasured = [&]() -> Outline_run {
            const Shape_contour contour = traced(offset, deviation);
            return {{contour, Region_shape::of(whole).place(moved.centered(), contour)}, whole};
        };
        return !measured() ? unmeasured() : source == effect_layer_outline_source_bounds ? placed(whole) : count > 1U ? joined() : placed(regions[0]);
    }

    auto covered(const float2 offset, const float deviation, const float spread) const -> float {
        const auto filled = [&] {
            const Shape_contour copy = run(offset, deviation).place.contour.grown(spread);
            const float far_side = copy.distance + metal::min(copy.width, 8.0F * deviation);
            const auto blurred = [&] { return normal_survival(copy.distance / deviation) - normal_survival(far_side / deviation); };
            return copy.width <= 0.0F || copy.distance >= INFINITY ? 0.0F : deviation > 0.0F ? metal::saturate(blurred()) : copy.area(float2(at.site.pixel));
        };
        const auto grown = [&] {
            constexpr float faintest = 0x1p-10F;
            const float wide = metal::max3(deviation, 0.5F * metal::abs(spread), 0.5F * at.site.pixel);
            const float share = opacity(offset, wide);
            const float distance = -wide * normal_quantile(metal::clamp(share, faintest, 1.0F - faintest)) - spread;
            const float edge = metal::max(deviation, 0.5F * at.site.pixel);
            return share > faintest ? normal_survival(distance / edge) : 0.0F;
        };
        return !drawn_by_opacity() ? filled() : spread != 0.0F ? grown() : opacity(offset, deviation);
    }

    auto faded(const float2 offset, const float deviation, const float spread, const bool inner) const -> float {
        const auto distant = [&] {
            const float distance = run(offset, deviation).place.contour.distance;
            const float away = metal::max((inner ? -distance : distance) - spread, 0.0F) / metal::max(deviation, 0.5F * at.site.pixel);
            return metal::exp(-0.5F * away * away);
        };
        const auto softened = [&] {
            const float share = covered(offset, deviation, inner ? -spread : spread);
            return metal::saturate(2.0F * (inner ? 1.0F - share : share));
        };
        return measured() ? distant() : softened();
    }

    auto inked(const thread effect_layer_style& style) const -> float4 {
        const float4 color(style.color);
        const Site site = at.site;
        const float2 local = site.position - float2(style.offset) - site.bounds.xy - middle;
        const float2 point = middle + local * inverse;
        const auto mixed = [&](const auto fill) {
            return unpremultiply(regions_joined(point, [&](const uint index) { return regions[index]; }, count, Shape_join<float4>{flow, float4(0.0F)}, fill).mixed());
        };
        const auto own = [&](const uint index, const Shape_contour) { return site.linear(site.colors[style.first_color + index]); };
        const auto carried = [&](const uint index, const Shape_contour contour) {
            const float4 rectangle = regions[index].rectangle;
            const float2 inner = contour.distance > 0.0F ? point - contour.slope * (contour.distance + site.pixel) : point;
            const float2 anchor = metal::clamp(inner, rectangle.xy, rectangle.xy + rectangle.zw);
            return site.linear(at.clamped(site.bounds.xy + point + metal::clamp(anchor - point, -style.pull, style.pull)));
        };
        switch (style.ink) {
        case effect_layer_ink_even:
            return color;
        case effect_layer_ink_regions:
            return count > 0U ? color * mixed(own) : color;
        case effect_layer_ink_content:
            return color * (count > 0U ? mixed(carried) : unpremultiply(site.linear(at.clamped(site.position))));
        }
    }

    auto turned(const float2 offset, const float2 facing, const float radius) const -> float {
        const float2 heading = safe_normalize(facing);
        const auto stepped = [&] {
            const float2 step = metal::max(radius, at.site.pixel) * heading;
            return opacity(offset + step, 0.0F) - opacity(offset - step, 0.0F);
        };
        return metal::saturate(measured() ? metal::dot(safe_normalize(run(offset, radius).place.contour.slope), heading) : stepped());
    }
};

template <typename Layer>
Styled_shape(Layer_site<Layer>, effect_layer_outline_source, const device effect_layer_region*, uint, float) -> Styled_shape<Layer>;

template <typename Layer>
Styled_shape(Layer_site<Layer>, effect_layer_outline_source, const device effect_layer_region*, uint, float, float2, float2) -> Styled_shape<Layer>;

// --- [SHARES]

struct Style_lamps {
    const device metal_light* rows;
    uint count;
    float3 point;

    template <typename Cast>
    [[gnu::always_inline]] auto shaded(const float height, const float deviation, const Cast cast) const -> float {
        const shading::Lamps<effect_layer_most_lamps, const device metal_light*> lamps{rows, count};
        const float2 total = fold(Steps<effect_layer_most_lamps>(count), float2(0.0F), [&](const uint index, const float2 held) {
            const shading::Light lamp{rows[index]};
            const float3 offset = float3(lamp.held.center) - (lamp.distant() ? float3(0.0F) : point);
            const float distance = metal::length(offset);
            const float3 toward = safe_div(offset, float3(distance));
            const float breadth = lamp.distant() ? metal::tan(lamp.held.angular_radius) : metal::length(float3(lamp.held.across)) / metal::max(distance, FLT_MIN);
            const auto thrown = [&] {
                const float way = height / toward.z;
                const float soft = 0.5F * way * breadth;
                const float strength = lamps.strength(index, point) * toward.z;
                return strength * float2(cast(way * float2(-toward.x, toward.y), metal::sqrt(deviation * deviation + soft * soft)), 1.0F);
            };
            return toward.z > 0.0F ? held + thrown() : held;
        });
        return safe_div(total.x, total.y);
    }
};

template <typename Shape>
[[gnu::always_inline]] static inline auto style_share(const thread effect_layer_style& style, const Shape shape, const Style_lamps lamps, const device field_knot* const knots) -> float {
    const bool inner = style.side == effect_layer_style_side_within;
    const float deviation = style.radius / effect_layer_style_deviations;
    const auto cast = [&](const float2 offset, const float soft) __attribute__((always_inline)) -> float {
        const auto blurred = [&] {
            const float copy = shape.covered(offset, soft, inner ? -style.spread : style.spread);
            return inner ? 1.0F - copy : copy;
        };
        return style.measure == effect_layer_style_measure_blurred ? blurred() : shape.faded(offset, soft, style.spread, inner);
    };
    const float2 offset(style.offset);
    const auto mirrored = [&] { return metal::abs(shape.covered(offset, deviation, style.spread) - shape.covered(-offset, deviation, style.spread)); };
    const float whole = style.height > 0.0F && lamps.count > 0U ? lamps.shaded(style.height, deviation, cast) : style.mirrored != 0U ? mirrored() : cast(offset, deviation);
    const bool turned = metal::any(float2(style.facing) != 0.0F);
    const float lit = turned && whole > 0.0F ? whole * shape.turned(offset, float2(style.facing), style.radius) : whole;
    const auto bent = [&] { return answered([=, first = style.first_knot](const uint index) { return knots[first + index]; }, style.knot_count, field_blend_smooth, lit, 0.0F).level.x; };
    const float curved = style.knot_count > 0U ? bent() : lit;
    const float share = curved > 0.0F ? metal::powr(curved, metal::max(style.falloff, 0x1p-7F)) : 0.0F;
    const auto grain = [&] { return float(dissolve_threshold(as_type<uint2>(int2(metal::floor(shape.at.site.texel()))), style.seed) < share); };
    return style.noise > 0.0F ? metal::mix(share, grain(), style.noise) : share;
}

// --- [STACKING]

template <typename Shape>
[[gnu::always_inline]] static inline auto styled(const Layer_rows rows, const uint count, const Shape shape, const Style_lamps lamps, const float inside, const Layer_stack start) -> Layer_stack {
    return fold(Steps<effect_layer_most_styles>(count), start, [&](const uint index, const Layer_stack held) {
        const effect_layer_style style = rows.styles[index];
        const auto filled = [&](const float4 color) -> Lit_layer { return {premultiply(color, style_share(style, shape, lamps, rows.knots)), float3(0.0F)}; };
        const auto lined = [&](const float4 color) -> Lit_layer {
            constexpr float flattest = 0.5F;
            const effect_layer_line line = rows.lines[style.line - 1U];
            const Outline_run copy = shape.run(float2(style.offset), 0.5F * metal::max(line.width.x, line.width.y));
            const Site site = shape.at.site;
            const auto row = [&](const uint place) { return site.linear(site.colors[place]); };
            const Shape_contour contour = copy.place.contour;
            const float steepness = metal::max(metal::length(contour.slope), flattest);
            const Region_place place{Shape_contour{contour.distance / steepness, contour.slope / steepness, contour.width}.grown(style.spread), copy.place.place};
            return drawn(line, with<&Site::position>(site, site.position - float2(style.offset)), place, copy.region, line_colors(line, color, row));
        };
        const auto unseen = [&] {
            switch (style.side) {
            case effect_layer_style_side_behind:
                return held.cover >= 1.0F;
            case effect_layer_style_side_around:
                return metal::max(inside, held.cover) >= 1.0F;
            case effect_layer_style_side_within:
                return inside <= 0.0F;
            case effect_layer_style_side_over:
                return false;
            }
        };
        const auto laid = [&]() __attribute__((always_inline)) -> Layer_stack {
            const float4 color = shape.inked(style);
            const Lit_layer ink = style.line > 0U ? lined(color) : filled(color);
            const auto threshold = [&] { return dissolve_threshold(as_type<uint2>(int2(metal::floor(shape.at.site.texel()))), style.seed); };
            const auto over = [&](const float4 backdrop, const float4 color) {
                return composite(style.blending, pixel_alpha_composition_mode_code_src_over, backdrop, packed_layer(color), 1.0F, threshold);
            };
            const auto beneath = [&](const float kept) -> Layer_stack { return {over(held.ground, kept * ink.matter), held.layer, held.cover, held.light + (kept * (1.0F - held.cover)) * ink.light}; };
            const auto within = [&]() -> Layer_stack {
                const float kept = 1.0F - ink.matter.a;
                const float4 joined = inside * over(float4(held.layer.rgb, held.cover) / inside, ink.matter);
                return {held.ground, float4(joined.rgb, metal::fma(kept, held.layer.a, inside * ink.matter.a)), joined.a, kept * held.light + inside * ink.light};
            };
            const auto above = [&]() -> Layer_stack {
                const Layer_stack whole = held.merged();
                return {over(whole.ground, ink.matter), float4(0.0F), 0.0F, (1.0F - ink.matter.a) * held.light + ink.light};
            };
            switch (style.side) {
            case effect_layer_style_side_behind:
                return beneath(1.0F);
            case effect_layer_style_side_around:
                return beneath(1.0F - inside);
            case effect_layer_style_side_within:
                return within();
            case effect_layer_style_side_over:
                return above();
            }
        };
        return style.color.w <= 0.0F || unseen() ? held : laid();
    });
}

// --- [LAYERS]

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread effect_layer_styles& record, const Layer_site<Layer> at) -> Lit_layer {
    const Site site = at.site;
    const float2 corner = float2(record.origin) + site.position - site.bounds.xy;
    const Layer_rows rows = Layer_rows::after(site.payload, record.regions, record.styles, record.lines, record.lamps);
    const Styled_shape shape{at, record.source, rows.regions, record.regions, record.flow};
    const float4 base = site.linear(at.center());
    const bool own = shape.drawn_by_opacity();
    const float inside = own ? base.a : shape.covered(float2(0.0F), 0.0F, 0.0F);
    const Layer_stack start{own ? float4(0.0F) : base, own ? base : inside * base, inside};
    return styled(rows, record.styles, shape, Style_lamps{rows.lamps, record.lamps, float3(corner.x, -corner.y, 0.0F)}, inside, start).finished();
}

#endif
