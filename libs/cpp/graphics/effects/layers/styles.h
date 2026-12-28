#pragma once

#include "forms.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "lines.h"
#include "regions.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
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

typedef enum __attribute__((enum_extensibility(closed))) effect_layer_style_copies : uint32_t {
    effect_layer_style_copies_moved MEANING("The copy alone"),
    effect_layer_style_copies_mirrored MEANING("The difference to a copy shifted the other way, as satin does"),
    effect_layer_style_copies_swept MEANING("All the way from the shape to its copy, as the walls of a solid letter do. Lamps light the wall by the way it faces")
} effect_layer_style_copies;

typedef enum effect_layer_ink : uint32_t {
    effect_layer_ink_even MEANING("The color of the style"),
    effect_layer_ink_regions MEANING("One color for each region, mixed where they run together"),
    effect_layer_ink_content MEANING("The layer itself, carried from the edge of each region into the joint between them")
} effect_layer_ink;

typedef struct SUBJECT(light) effect_layer_style {
    packed_float4 color MEANING("Linear Rec.709 and opacity, a factor on the ink of regions and content. A shadow from lamps shows it where light is missing, black for the light alone");
    packed_float2 offset MEANING("Points right and down from the shape to its copy");
    packed_float2 facing MEANING("Direction right and down from which the style is lit. It shows on the side turned that way, 0 for all around");
    float height PARAMETER(parameter_unit_drawing,
        0.0F,
        INFINITY,
        "Points the shape stands above what it shades. Above 0 each lamp throws a copy and sets its offset, its softness and the color of the light that is left. Neighboring rows on one side hide a "
        "lamp once") USUAL(0.0F, 64.0F);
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
    effect_layer_style_copies copies MEANING("What is drawn of the shape and its copy");
    Blending_parameters blending;
    effect_layer_ink ink;
    uint32_t first_color MEANING("First of the premultiplied colors the regions take in order");
    float pull PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Farthest the content of a region is carried into a joint") USUAL(0.0F, 64.0F);
    float foot PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light a swept wall loses at its far end") USUAL(0.0F, 0.6F);
} effect_layer_style;

static_assert(sizeof(effect_layer_style) == 128U && alignof(effect_layer_style) == 4U && __builtin_offsetof(effect_layer_style, blending) == 80U);

// --- [PRESETS]

PRESET effect_layer_style effect_layer_style_shadow = {.color = {0.0F, 0.0F, 0.0F, 0.35F}, .offset = {0.0F, 4.0F}, .radius = 16.0F, .falloff = 1.0F};
PRESET effect_layer_style effect_layer_style_lifted = {.color = {0.0F, 0.0F, 0.0F, 1.0F}, .height = 12.0F, .falloff = 1.0F, .side = effect_layer_style_side_around};
PRESET effect_layer_style effect_layer_style_gobo = {.color = {0.0F, 0.0F, 0.0F, 1.0F}, .height = 320.0F, .falloff = 1.0F, .side = effect_layer_style_side_over};
PRESET effect_layer_style effect_layer_style_glow = {
    .color = {1.0F, 1.0F, 1.0F, 0.6F}, .radius = 18.0F, .falloff = 1.0F, .measure = effect_layer_style_measure_distance, .side = effect_layer_style_side_around
};
PRESET effect_layer_style effect_layer_style_inner_shadow = {.color = {0.0F, 0.0F, 0.0F, 0.35F}, .offset = {0.0F, 2.0F}, .radius = 8.0F, .falloff = 1.0F, .side = effect_layer_style_side_within};
PRESET effect_layer_style effect_layer_style_inner_glow = {
    .color = {1.0F, 1.0F, 1.0F, 0.5F}, .radius = 12.0F, .falloff = 1.0F, .measure = effect_layer_style_measure_distance, .side = effect_layer_style_side_within
};
PRESET effect_layer_style effect_layer_style_satin = {
    .color = {0.0F, 0.0F, 0.0F, 0.3F}, .offset = {6.0F, 6.0F}, .radius = 14.0F, .falloff = 1.0F, .side = effect_layer_style_side_within, .copies = effect_layer_style_copies_mirrored
};
PRESET effect_layer_style effect_layer_style_rim = {
    .color = {1.0F, 1.0F, 1.0F, 0.7F}, .facing = {-0.70710678F, -0.70710678F}, .radius = 5.0F, .falloff = 1.0F, .measure = effect_layer_style_measure_distance, .side = effect_layer_style_side_within
};

PRESET effect_layer_style effect_layer_style_wall = {.color = {0.0F, 0.0F, 0.0F, 1.0F}, .offset = {8.0F, 8.0F}, .falloff = 1.0F, .copies = effect_layer_style_copies_swept, .foot = 0.38F};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

MEANING("Points by which the shadow of a lamp strays and softens for each point a shape stands above what it shades. The bounds are the place of the layer among the lamps, as origin and size in "
        "points") static inline float effect_layer_lamp_lean(const metal_light lamp, const simd_float4 bounds) {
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

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float likeliest_backdrop = 0.5F;
constexpr constant float4 layer_upright(M_SQRT1_2_F, 0.0F, 0.0F, M_SQRT1_2_F);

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

struct Shape_sweep {
    float distance;
    float2 facing;
    float way;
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
    float growth = 0.0F;

    auto drawn_by_opacity() const -> bool { return source == effect_layer_outline_source_alpha; }

    auto measured() const -> bool { return !drawn_by_opacity() || count > 0U; }

    auto opacity(const float2 offset, const float deviation) const -> float {
        const float2 place = at.site.position - offset;
        return deviation > 0.0F ? at.alone(place, metal::float2x2(deviation)).a : at.sample(place).a;
    }

    auto traced(const float2 offset, const float deviation) const -> Shape_contour {
        const Steps<effect_most_reads> steps(metal::max(at.site.reads, 1U));
        const auto turned = rotation(math_tau * at.site.draw());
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
            return {
                Shape_contour{place.contour.distance / squeezed, slope / squeezed, place.contour.width / squeezed}.grown(growth), {place.place.along, place.place.slope * inverse, place.place.length}
            };
        };
        const auto placed = [&](const effect_layer_region region) -> Outline_run { return {stretched(region_place(moved, region)), region}; };
        const effect_layer_region whole{.rectangle = float4(0.0F, 0.0F, at.site.bounds.zw)};
        const auto joined = [&]() -> Outline_run {
            const float2 point = moved.position - moved.bounds.xy;
            const Shape_contour contour =
                regions_joined(moved, [&](const uint index) { return regions[index]; }, count, Shape_join<float>{flow, 0.0F}, [](const uint, const Shape_contour) { return 0.0F; }).contour();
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

    auto swept(const float2 offset, const float spread) const -> Shape_sweep {
        struct March {
            float travel;
            float nearest;
            float reached;
        };

        const Steps<effect_most_reads> steps(metal::max(at.site.reads, 1U));
        const float depth = metal::max(metal::length(offset), FLT_MIN);
        const float least = metal::max(at.site.pixel, depth / float(steps.count));
        const auto away = [&](const float2 moved) { return measured() ? run(moved, 0.0F).place.contour.distance - spread : at.site.pixel * (0.5F - opacity(moved, 0.0F)); };
        const March found = fold(
            steps,
            March{0.0F, INFINITY, 0.0F},
            [&](const uint, const March held) {
                const float distance = away(held.travel / depth * offset);
                const float next = held.travel < depth ? metal::min(held.travel + metal::max(distance, least), depth) : INFINITY;
                return distance < held.nearest ? March{next, distance, held.travel} : March{next, held.nearest, held.reached};
            },
            [&](const March held) { return held.travel <= depth && held.nearest > -0.5F * at.site.pixel; });
        const float way = found.reached / depth;
        return {found.nearest, measured() ? safe_normalize(run(way * offset, 0.0F).place.contour.slope) : float2(0.0F), way};
    }

    auto inked(const thread effect_layer_style& style) const -> float4 {
        const float4 color(style.color);
        const Site site = at.site;
        const float2 local = site.position - float2(style.offset) - site.bounds.xy - middle;
        const float2 point = middle + local * inverse;
        const auto mixed = [&](const auto fill) {
            return unpremultiply(
                regions_joined(with<&Site::position>(site, site.bounds.xy + point), [&](const uint index) { return regions[index]; }, count, Shape_join<float4>{flow, float4(0.0F)}, fill).mixed());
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
Styled_shape(Layer_site<Layer>, effect_layer_outline_source, const device effect_layer_region*, uint, float, float2, float2, float) -> Styled_shape<Layer>;

// --- [SHARES]

template <typename Shape>
[[gnu::always_inline]] static inline auto style_copy(const thread effect_layer_style& style, const Shape shape, const float2 offset, const float deviation) -> float {
    const bool inner = style.side == effect_layer_style_side_within;
    const auto blurred = [&] {
        const float copy = shape.covered(offset, deviation, inner ? -style.spread : style.spread);
        return inner ? 1.0F - copy : copy;
    };
    return style.measure == effect_layer_style_measure_blurred ? blurred() : shape.faded(offset, deviation, style.spread, inner);
}

template <typename Shape>
[[gnu::always_inline]] static inline auto style_answer(const thread effect_layer_style& style, const Shape shape, const device field_knot* const knots, const float2 offset, const float whole)
    -> float {
    const bool turned = metal::any(float2(style.facing) != 0.0F);
    const float lit = turned && whole > 0.0F ? whole * shape.turned(offset, float2(style.facing), style.radius) : whole;
    const auto bent = [&] { return answered([=, first = style.first_knot](const uint index) { return knots[first + index]; }, style.knot_count, field_blend_smooth, lit, 0.0F).level.x; };
    const float curved = style.knot_count > 0U ? bent() : lit;
    const float share = curved > 0.0F ? metal::powr(curved, metal::max(style.falloff, 0x1p-7F)) : 0.0F;
    const auto grain = [&] { return float(dissolve_threshold(as_type<uint2>(int2(metal::floor(shape.at.site.texel()))), style.seed) < share); };
    return style.noise > 0.0F ? metal::mix(share, grain(), style.noise) : share;
}

template <typename Shape>
[[gnu::always_inline]] static inline auto style_share(const thread effect_layer_style& style, const Shape shape, const device field_knot* const knots) -> float {
    const float2 offset(style.offset);
    const float deviation = style.radius / effect_layer_style_deviations;
    const auto mirrored = [&] { return metal::abs(shape.covered(offset, deviation, style.spread) - shape.covered(-offset, deviation, style.spread)); };
    return style_answer(style, shape, knots, offset, style.copies == effect_layer_style_copies_mirrored ? mirrored() : style_copy(style, shape, offset, deviation));
}

static inline auto shaded_layer(const float3 emission, const float3 lost) -> Light_layer {
    const float covered = metal::max3(lost.r, lost.g, lost.b);
    return {emission, float4(1.0F - lost, 1.0F - covered), covered};
}

struct Style_lamps {
    const device metal_light* rows;
    uint count;
    float3 point;
    metal_studio room;

    auto casts(const thread effect_layer_style& style) const -> bool { return style.height > 0.0F && count > 0U && style.line == 0U && style.copies == effect_layer_style_copies_moved; }

    auto toned(const float2 facing) const -> float3 {
        const auto arriving = [&](const float3 normal) {
            const float3 around = shading::Studio{room, layer_upright}.irradiance(normal);
            return fold(Steps<effect_layer_most_lamps>(count), around, [&](const uint index, const float3 sum) { return sum + shading::Light{rows[index]}.irradiance(point, normal); });
        };
        return metal::any(facing != 0.0F) ? safe_div(arriving(float3(facing.x, -facing.y, 0.0F)), arriving(float3(0.0F, 0.0F, 1.0F)), float3(1.0F)) : float3(1.0F);
    }

    template <typename Shape>
    [[gnu::always_inline]] auto shadowed(const device effect_layer_style* const styles, const uint cast, const Shape shape, const device field_knot* const knots) const -> Light_layer {
        struct Hidden {
            float share;
            uint style;
        };

        struct Shade {
            float3 whole;
            float3 lost;
            float3 painted;
        };

        const float3 upward(0.0F, 0.0F, 1.0F);
        const Shade start{shading::Studio{room, layer_upright}.irradiance(upward), float3(0.0F), float3(0.0F)};
        const Shade shade = fold(Steps<effect_layer_most_lamps>(count), start, [&](const uint index, const Shade held) __attribute__((always_inline)) {
            const shading::Light lamp{rows[index]};
            const float3 offset = float3(lamp.held.center) - (lamp.distant() ? float3(0.0F) : point);
            const float distance = metal::length(offset);
            const float3 toward = safe_div(offset, float3(distance));
            const float breadth = lamp.distant() ? metal::tan(lamp.held.angular_radius) : metal::length(float3(lamp.held.across)) / metal::max(distance, FLT_MIN);
            const auto thrown = [&]() __attribute__((always_inline)) -> Shade {
                const float3 arriving = lamp.irradiance(point, upward);
                const float3 whole = lamp.held.mask_count > 0U ? shading::Light{with<&metal_light::mask_count>(lamp.held, 0U)}.irradiance(point, upward) : arriving;
                const Hidden hidden = fold(Steps<effect_layer_most_styles>(cast), Hidden{0.0F, 0U}, [&](const uint row, const Hidden most) __attribute__((always_inline)) {
                    const effect_layer_style style = styles[row];
                    const float way = style.height / toward.z;
                    const float2 moved = way * float2(-toward.x, toward.y);
                    const float soft = metal::length(float2(style.radius / effect_layer_style_deviations, 0.5F * way * breadth));
                    const float share = metal::min(style.color.w, 1.0F) * style_answer(style, shape, knots, moved, style_copy(style, shape, moved, soft));
                    return share > most.share ? Hidden{share, row} : most;
                });
                const effect_layer_style nearest = styles[hidden.style];
                const float3 lost = metal::min(nearest.color.w, 1.0F) * (whole - arriving) + hidden.share * arriving;
                return {held.whole + whole, held.lost + lost, held.painted + lost * shape.inked(nearest).rgb};
            };
            return toward.z > 0.0F ? thrown() : held;
        });
        return shaded_layer(safe_div(shade.painted, shade.whole), metal::saturate(safe_div(shade.lost, shade.whole)));
    }
};

// --- [STACKING]

template <typename Shape>
[[gnu::always_inline]] static inline auto styled(const Layer_rows rows, const uint count, const Shape shape, const Style_lamps lamps, const float inside, const Layer_stack start) -> Layer_stack {
    struct Ink {
        Light_layer matter;
        float3 light;
    };

    const auto joins = [&](const thread effect_layer_style& style, const uint other) {
        const effect_layer_style beside = rows.styles[other];
        return lamps.casts(beside) && beside.side == style.side;
    };
    return fold(Steps<effect_layer_most_styles>(count), start, [&](const uint index, const Layer_stack held) {
        const effect_layer_style style = rows.styles[index];
        const bool cast = lamps.casts(style);
        const auto filled = [&]() __attribute__((always_inline)) -> Ink { return {packed_layer(premultiply(shape.inked(style), style_share(style, shape, rows.knots))), float3(0.0F)}; };
        const auto walled = [&]() __attribute__((always_inline)) -> Ink {
            const Shape_sweep sweep = shape.swept(float2(style.offset), style.spread);
            const float edge = metal::max(style.radius / effect_layer_style_deviations, 0.5F * shape.at.site.pixel);
            const float4 color = shape.inked(style);
            const float3 lit = (1.0F - style.foot * sweep.way) * lamps.toned(sweep.facing) * color.rgb;
            return {packed_layer(premultiply(float4(lit, color.a), style_answer(style, shape, rows.knots, float2(style.offset), shape_coverage(sweep.distance, 2.0F * edge)))), float3(0.0F)};
        };
        const auto lined = [&]() __attribute__((always_inline)) -> Ink {
            constexpr float flattest = 0.5F;
            const effect_layer_line line = rows.lines[style.line - 1U];
            const Outline_run copy = shape.run(float2(style.offset), 0.5F * metal::max(line.width.x, line.width.y));
            const Site site = shape.at.site;
            const auto row = [&](const uint place) { return site.linear(site.colors[place]); };
            const Shape_contour contour = copy.place.contour;
            const float steepness = metal::max(metal::length(contour.slope), flattest);
            const Region_place place{Shape_contour{contour.distance / steepness, contour.slope / steepness, contour.width}.grown(style.spread), copy.place.place};
            const Lit_layer lit = drawn(line, with<&Site::position>(site, site.position - float2(style.offset)), place, copy.region, line_colors(line, shape.inked(style), row));
            return {packed_layer(lit.matter), lit.light};
        };
        const auto thrown = [&]() __attribute__((always_inline)) -> Ink {
            const uint run =
                fold(Steps<effect_layer_most_styles>(count - index), 0U, [&](const uint step, const uint reached) { return reached == step && joins(style, index + step) ? step + 1U : reached; });
            return {lamps.shadowed(rows.styles + index, run, shape, rows.knots), float3(0.0F)};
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
            const Ink ink = cast ? thrown() : style.line > 0U ? lined() : style.copies == effect_layer_style_copies_swept ? walled() : filled();
            const auto threshold = [&] { return dissolve_threshold(as_type<uint2>(int2(metal::floor(shape.at.site.texel()))), style.seed); };
            const auto over = [&](const float4 backdrop, const Light_layer layer) {
                const float3 uneven = metal::max(layer.transmission.rgb - layer.transmission.a, 0.0F);
                const Light_layer tinted = with<&Light_layer::emission>(layer, layer.emission + (likeliest_backdrop * (1.0F - backdrop.a)) * uneven);
                return composite(style.blending, pixel_alpha_composition_mode_code_src_over, backdrop, tinted, 1.0F, threshold);
            };
            const auto beneath = [&](const float kept) -> Layer_stack {
                return {over(held.ground, ink.matter.weighted(kept)), held.layer, held.cover, held.light + (kept * (1.0F - held.cover)) * ink.light};
            };
            const auto within = [&]() -> Layer_stack {
                const float4 joined = inside * over(float4(held.layer.rgb, held.cover) / inside, ink.matter);
                const float open = ink.matter.transmission.a;
                return {held.ground, float4(joined.rgb, metal::fma(open, held.layer.a, inside * (1.0F - open))), joined.a, ink.matter.transmission.rgb * held.light + inside * ink.light};
            };
            const auto above = [&]() -> Layer_stack {
                const Layer_stack whole = held.merged();
                return {over(whole.ground, ink.matter), float4(0.0F), 0.0F, ink.matter.transmission.rgb * held.light + ink.light};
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
        const bool taken = cast && index > 0U && joins(style, index - 1U);
        return taken || (!cast && style.color.w <= 0.0F) || unseen() ? held : laid();
    });
}

#endif
