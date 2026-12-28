#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/iteration.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_layer_most_regions = 256 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) effect_layer_outline_source : uint32_t {
    effect_layer_outline_source_bounds,
    effect_layer_outline_source_regions,
    effect_layer_outline_source_alpha,
    effect_layer_outline_source_shape
} effect_layer_outline_source;

typedef struct effect_layer_region {
    simd_float4 rectangle MEANING("Origin and size in points");
    simd_float4 radii MEANING("Corners in points: top left, top right, bottom left, bottom right");
    packed_float2 arc MEANING("Middle, in turns clockwise from the top, and share of a turn kept around the center, 0 for all of it");
    float hole PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the half size left open in the middle");
    float rounding PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Radius of the corners an arc or a hole cuts") USUAL(0.0F, 12.0F);
    float smoothness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Circular corners at 0, continuous at 1");
    float range PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points a drawn outline's picture spans on either side of the outline from 0 to 1, 0 where it holds the distance itself");
    uint32_t drawn PARAMETER(parameter_unit_one, 0U, 1U, "1 to take the outline from the picture of distances beside the layer");
    uint32_t reserved;
} effect_layer_region;

static_assert(sizeof(effect_layer_region) == 64U && alignof(effect_layer_region) == 16U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
static inline simd_float4 effect_layer_bounds_joined(const simd_float4 held, const simd_float4 added) {
    const float right = held.x + held.z > added.x + added.z ? held.x + held.z : added.x + added.z;
    const float bottom = held.y + held.w > added.y + added.w ? held.y + held.w : added.y + added.w;
    simd_float4 joined = held;
    joined.x = held.x < added.x ? held.x : added.x;
    joined.y = held.y < added.y ? held.y : added.y;
    joined.z = right - joined.x;
    joined.w = bottom - joined.y;
    return joined;
}

MEANING("Regions that hold back light as a window or a blind does: the wall around its opening, then the bars between its panes")

static inline uint32_t effect_layer_window_bars(const uint32_t columns, const uint32_t rows) { return 1U + (columns > 1U ? columns - 1U : 0U) + (rows > 1U ? rows - 1U : 0U); }

MEANING("One of those regions. The opening is an origin and size in points, the wall as wide as stated at least")

static inline effect_layer_region effect_layer_window_bar(const simd_float4 opening, const uint32_t columns, const uint32_t rows, const float bar, const float wall, const uint32_t index) {
    const uint32_t across = columns > 1U ? columns : 1U;
    const uint32_t down = rows > 1U ? rows : 1U;
    const float narrow = opening.z < opening.w ? opening.z : opening.w;
    const float hole = narrow / (narrow + 2.0F * wall);
    const float grown = 0.5F * (1.0F - 1.0F / hole);
    const float column = opening.x + opening.z * (float)index / (float)across - 0.5F * bar;
    const float row = opening.y + opening.w * ((float)index - (float)(across - 1U)) / (float)down - 0.5F * bar;
    const simd_float4 around = {opening.x + grown * opening.z, opening.y + grown * opening.w, opening.z / hole, opening.w / hole};
    const simd_float4 upright = {column, opening.y, bar, opening.w};
    const simd_float4 level = {opening.x, row, opening.z, bar};
    const effect_layer_region frame = {.rectangle = around, .hole = hole};
    const effect_layer_region between = {.rectangle = index < across ? upright : level};
    return index == 0U ? frame : between;
}
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [SHAPES]

struct Region_shape {
    Rounded_rectangle whole;
    float2 heading;
    float2 edge;
    float hole;
    float rounding;
    bool cut;

    static auto of(const effect_layer_region region) -> Region_shape {
        const float share = region.arc.y;
        return {{0.5F * region.rectangle.zw, region.radii, region.smoothness}, bearing(math_tau * region.arc.x), bearing(M_PI_F * share), region.hole, region.rounding, share > 0.0F && share < 1.0F};
    }

    auto opening() const -> Rounded_rectangle { return {hole * whole.half_size, hole * whole.radii, whole.smoothness}; }

    auto placed(const float2 local) const -> float2 { return float2(metal::dot(local, heading), local.x * heading.y - local.y * heading.x); }

    template <typename Number>
    auto wedge(const Number x, const Number y) const -> Number {
        const Number across = abs(x * heading.x + y * heading.y);
        const Number along = x * heading.y - y * heading.x;
        const Number beside = across * edge.x - along * edge.y;
        const auto apex = [&] { return primal(beside) < 0.0F ? -length(across, along) : length(across, along); };
        return primal(across) * edge.y + primal(along) * edge.x > 0.0F ? beside : apex();
    }

    template <typename Number>
    auto operator()(const Number x, const Number y) const -> Shape_sample<Number> {
        const auto outer = whole(x, y);
        const float narrow = metal::min(whole.half_size.x, whole.half_size.y);
        const Number ringed = hole > 0.0F ? max(outer.distance, -opening()(x, y).distance) : outer.distance;
        const float band = hole > 0.0F ? (1.0F - hole) * narrow : outer.width;
        const auto severed = [&]() -> Shape_sample<Number> {
            const float turned = edge.x > 0.0F ? edge.y : 1.0F;
            const float corner = metal::min3(rounding, 0.5F * band, 0.5F * (1.0F + hole) * narrow * turned);
            const float apart = edge.x > 0.0F ? 2.0F * edge.y * metal::length(float2(primal(x), primal(y))) : INFINITY;
            return {corner_distance(ringed + corner, wedge(x, y) + corner) - corner, metal::min(band, apart)};
        };
        return cut ? severed() : Shape_sample<Number>{ringed, band};
    }

    auto place(const float2 local, const Shape_contour contour) const -> Outline_place {
        const float outer = metal::abs(shape_sample(whole, local).distance);
        const float inner = hole > 0.0F ? metal::abs(shape_sample(opening(), local).distance) : INFINITY;
        const auto swept = [&]() -> Outline_place {
            const float radius = metal::min(whole.half_size.x, whole.half_size.y);
            const float opened = hole * radius;
            const float2 at = placed(local);
            const float half_turn = metal::precise::atan2(edge.y, edge.x);
            const float turn = metal::precise::atan2(at.x, at.y);
            const float reach = metal::max(metal::length_squared(at), FLT_MIN);
            const float2 ahead(heading.y, -heading.x);
            const float2 turning = (at.y * heading - at.x * ahead) / reach;
            const float half_length = half_turn * (radius + opened) + radius - opened;
            const float side = metal::copysign(1.0F, at.x);
            const float2 outward = side * edge.y * heading + edge.x * ahead;
            const float beside = metal::abs(wedge(local.x, local.y));
            const bool first = outer <= inner && outer <= beside;
            const bool ends = !first && beside < inner;
            const float bent = first ? radius * metal::abs(turn) : half_length - opened * metal::abs(turn);
            const float straight = radius * half_turn + radius - metal::dot(outward, local);
            const float along = side * (ends ? straight : bent);
            const float2 slope = ends ? -side * outward : (first ? radius : -opened) * turning;
            return {along < 0.0F ? 2.0F * half_length + along : along, slope, 2.0F * half_length};
        };
        return cut ? swept() : inner < outer ? opening().place(local, contour) : whole.place(local, contour);
    }
};

struct Region_place {
    Shape_contour contour;
    Outline_place place;
};

// --- [REGIONS]

static inline auto region_middle(const effect_layer_region region) -> float2 { return region.rectangle.xy + 0.5F * region.rectangle.zw; }

static inline auto region_outside(const float2 point, const effect_layer_region region) -> float {
    const float2 beyond = metal::max(region.rectangle.xy - point, point - region.rectangle.xy - region.rectangle.zw);
    return metal::max3(beyond.x, beyond.y, 0.0F);
}

static inline auto region_contour(const float2 point, const effect_layer_region region) -> Shape_contour {
    return metal::all(region.rectangle.zw > 0.0F) ? Shape_contour::of(Region_shape::of(region), point - region_middle(region)) : Shape_contour{INFINITY, float2(0.0F), 0.0F};
}

static inline auto region_contour(const Site at, const effect_layer_region region) -> Shape_contour {
    const float2 point = at.position - at.bounds.xy;
    const auto measured = [&](const float2 local) {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const float2 inside = metal::clamp(local, region.rectangle.xy, region.rectangle.xy + region.rectangle.zw);
        const float level = float(at.image.sample(linear, (inside - region.rectangle.xy) / region.rectangle.zw).r);
        return (region.range > 0.0F ? (2.0F * level - 1.0F) * region.range : level) + metal::length(local - inside);
    };
    const auto traced = [&]() -> Shape_contour {
        const float2 step(at.pixel, 0.0F);
        const float2 rise(measured(point + step) - measured(point - step), measured(point + step.yx) - measured(point - step.yx));
        return {measured(point), rise / (2.0F * at.pixel), INFINITY};
    };
    return region.drawn != 0U ? traced() : region_contour(point, region);
}

static inline auto region_place(const Site at, const effect_layer_region region) -> Region_place {
    const Shape_contour contour = region_contour(at, region);
    return {contour, Region_shape::of(region).place(at.position - at.bounds.xy - region_middle(region), contour)};
}

template <typename Rows, typename Carried, typename Fill>
[[gnu::always_inline]] static inline auto regions_joined(const float2 point, const Rows regions, const uint count, const Shape_join<Carried> start, const Fill fill) -> Shape_join<Carried> {
    return fold(Steps<effect_layer_most_regions>(count), start, [&](const uint index, const Shape_join<Carried> held) {
        const effect_layer_region region = regions(index);
        const auto nearby = [&] {
            const Shape_contour own = region_contour(point, region);
            return held.joined(own, fill(index, own));
        };
        return held.counts(region_outside(point, region)) ? nearby() : held;
    });
}

MEANING("Distance to the outline of a layer at the place of a site. Its opacity has a distance where one region reads it from the picture beside the layer")

static inline auto outline_contour(const Site at, const effect_layer_outline_source source, const float flow, const device effect_layer_region* const regions, const uint count) -> Shape_contour {
    const float2 point = at.position - at.bounds.xy;
    const auto joined = [&] {
        return regions_joined(point, [=](const uint index) { return regions[index]; }, count, Shape_join<float>{flow, 0.0F}, [](const uint, const Shape_contour) { return 0.0F; }).contour();
    };
    return source == effect_layer_outline_source_bounds ? region_contour(point, {.rectangle = float4(float2(0.0F), at.bounds.zw)}) : count == 1U ? region_contour(at, regions[0]) : joined();
}

#endif
