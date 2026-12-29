#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/iteration.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_layer_most_regions = 256, effect_layer_most_sides = 4096 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) effect_layer_outline_source : uint32_t {
    effect_layer_outline_source_bounds,
    effect_layer_outline_source_regions,
    effect_layer_outline_source_alpha
} effect_layer_outline_source;

typedef enum __attribute__((enum_extensibility(closed))) effect_layer_tracing : uint32_t {
    effect_layer_tracing_none MEANING("Drawn by its corners, its hole and its arc, or by its sides"),
    effect_layer_tracing_distance MEANING("Red of the picture beside the layer holds the distance to the outline, below 0 inside"),
    effect_layer_tracing_level MEANING("Red runs from 0 inside to 1 outside, one half on the outline"),
    effect_layer_tracing_multichannel MEANING("The middle one of red, green and blue holds the distance, which keeps corners sharp in a small picture")
} effect_layer_tracing;

typedef struct effect_layer_side {
    packed_float2 corner MEANING("Points right and down from the corner of the layer");
    float bulge MEANING("Tangent of a quarter of the turn of the side that leaves it, 0 for a straight one");
    uint32_t opens PARAMETER(parameter_unit_one, 0U, 1U, "1 where a contour starts. It ends where its first corner is stated again");
} effect_layer_side;

typedef struct SUBJECT(form) effect_layer_region {
    simd_float4 rectangle MEANING("Origin and size in points");
    simd_float4 radii MEANING("Corners in points: top left, top right, bottom left, bottom right");
    packed_float4 part MEANING("Part of the picture a traced outline reads, as origin and size in shares of it, 0 for all of it");
    packed_float2 arc MEANING("Middle, in turns clockwise from the top, and share of a turn kept around the center, 0 for all of it");
    float hole PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the half size left open in the middle");
    float rounding PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Radius of the corners an arc or a hole cuts") USUAL(0.0F, 12.0F);
    float smoothness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Circular corners at 0, continuous at 1");
    float range PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points a distance of 1 in that picture stands for, or points its levels span to each side of the outline");
    float growth MEANING("Points the outline grows, or shrinks below 0") USUAL(-4.0F, 4.0F);
    effect_layer_tracing tracing MEANING("What the picture beside the layer says of the outline");
    uint32_t first_side MEANING("First of its effect_layer_side rows in the list of the layer. Behind a record, bytes to it from the first row there");
    uint32_t sides PARAMETER(parameter_unit_one, 0U, effect_layer_most_sides, "Rows that draw its outline, 0 for none. Contours inside each other leave holes");
    uint32_t reserved[2];
} effect_layer_region;

typedef struct SUBJECT(form) effect_layer_shape {
    effect_layer_outline_source source;
    float flow PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points over which regions run together") USUAL(0.0F, 32.0F);
    uint32_t regions PARAMETER(parameter_unit_one, 0U, effect_layer_most_regions, "effect_layer_region rows that draw it, the first right after the record unless the record says otherwise");
} effect_layer_shape;

static_assert(sizeof(effect_layer_side) == 16U && alignof(effect_layer_side) == 4U);
static_assert(sizeof(effect_layer_shape) == 12U && alignof(effect_layer_shape) == 4U);
static_assert(sizeof(effect_layer_region) == 96U && alignof(effect_layer_region) == 16U && __builtin_offsetof(effect_layer_region, tracing) == 76U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
static inline simd_float4 effect_layer_bounds_joined(const simd_float4 held, const simd_float4 added) {
    const float left = __builtin_fminf(held.x, added.x);
    const float top = __builtin_fminf(held.y, added.y);
    const simd_float4 joined = {left, top, __builtin_fmaxf(held.x + held.z, added.x + added.z) - left, __builtin_fmaxf(held.y + held.w, added.y + added.w) - top};
    return joined;
}

MEANING("Regions that hold back light as a window or a blind does: the wall around its opening, then the bars between its panes") static inline uint32_t effect_layer_window_bars(
    const uint8_t columns, const uint8_t rows) {
    return (columns > 0U ? columns : 1U) + (rows > 0U ? rows : 1U) - 1U;
}

MEANING("One of those regions. The opening is an origin and size in points, the wall as wide as stated at least") static inline effect_layer_region effect_layer_window_bar(
    const simd_float4 opening, const uint8_t columns, const uint8_t rows, const float bar, const float wall, const uint16_t index) {
    const float across = __builtin_fmaxf(columns, 1.0F);
    const float down = __builtin_fmaxf(rows, 1.0F);
    const float narrow = __builtin_fminf(opening.z, opening.w);
    const float hole = narrow / (narrow + 2.0F * wall);
    const float grown = 0.5F * (1.0F - 1.0F / hole);
    const float position = STATIC_CAST(float, index);
    const float column = opening.x + opening.z * position / across - 0.5F * bar;
    const float row = opening.y + opening.w * (position - across + 1.0F) / down - 0.5F * bar;
    const simd_float4 around = {opening.x + grown * opening.z, opening.y + grown * opening.w, opening.z / hole, opening.w / hole};
    const simd_float4 upright = {column, opening.y, bar, opening.w};
    const simd_float4 level = {opening.x, row, opening.z, bar};
    const effect_layer_region frame = {.rectangle = around, .hole = hole};
    const effect_layer_region between = {.rectangle = position < across ? upright : level};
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
        using metal::abs;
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
        const float outer = metal::abs(whole(local.x, local.y).distance);
        const float inner = hole > 0.0F ? metal::abs(opening()(local.x, local.y).distance) : INFINITY;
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

struct Outline_run {
    Shape_contour contour;
    Outline_place place MEANING("How far along the outline it is");
    float4 rectangle MEANING("What the way around is counted on");
    float4 radii;
};

// --- [REGIONS]

static inline auto region_middle(const float4 rectangle) -> float2 { return rectangle.xy + 0.5F * rectangle.zw; }

static inline auto region_outside(const float2 point, const float4 rectangle, const float growth = 0.0F) -> float {
    const float2 beyond = metal::max(rectangle.xy - point, point - rectangle.xy - rectangle.zw);
    return metal::max(metal::max(beyond.x, beyond.y) - growth, 0.0F);
}

[[gnu::noinline]] static inline auto region_contour(const Site& at, const effect_layer_region& region) -> Shape_contour {
    const float2 point = at.local();
    const auto walled = [&]() -> Shape_contour {
        const device effect_layer_side* const rows = reinterpret_cast<const device effect_layer_side*>(at.payload + region.first_side);
        const Closed_outline walked = fold(Steps<effect_layer_most_sides>(region.sides), Closed_outline{}, [&](const uint index, const Closed_outline held) {
            const effect_layer_side row = rows[index];
            const float3 corner(float2(row.corner), row.bulge);
            return row.opens != 0U ? with<&Closed_outline::last>(held, corner) : held.extended(corner, point, index);
        });
        const Outline_side nearest = walked.side();
        return {nearest.level, nearest.normal};
    };
    const auto traced = [&]() -> Shape_contour {
        const float4 part = region.part[2] > 0.0F ? float4(region.part) : float4(0.0F, 0.0F, 1.0F, 1.0F);
        const float2 inset = metal::min(0.5F / metal::max(at.image.size() * part.zw, 1.0F), 0.5F);
        const auto measured = [&](const float2 local) __attribute__((noinline)) {
            const float2 place = metal::clamp((local - region.rectangle.xy) / region.rectangle.zw, inset, 1.0F - inset);
            const float3 levels = at.image.sample(part.xy + part.zw * place).rgb;
            const float held = region.tracing == effect_layer_tracing_multichannel ? metal::median3(levels.r, levels.g, levels.b) : levels.r;
            const float distance = region.range * (region.tracing == effect_layer_tracing_level ? 2.0F * held - 1.0F : held);
            const float beyond = region_outside(local, region.rectangle);
            return beyond > 0.0F ? metal::max(distance, 0.0F) + beyond : distance;
        };
        const float2 step(at.pixel, 0.0F);
        const float2 rise(measured(point + step) - measured(point - step), measured(point + step.yx) - measured(point - step.yx));
        return {measured(point), rise / (2.0F * at.pixel)};
    };
    const auto shaped = [&] { return Shape_contour::of(Region_shape::of(region), point - region_middle(region.rectangle)); };
    const auto drawn = [&] { return region.sides > 0U ? walled() : region.tracing != effect_layer_tracing_none ? traced() : shaped(); };
    return metal::all(region.rectangle.zw > 0.0F) ? drawn().grown(region.growth) : Shape_contour{INFINITY, float2(0.0F), 0.0F};
}

struct Layer_outline {
    effect_layer_outline_source source;
    float flow;
    const device effect_layer_region* regions;
    uint count;
    float2 middle MEANING("Point it is stretched about") = float2(0.0F);
    float2 inverse = float2(1.0F);
    float growth = 0.0F;

    auto measured() const -> bool { return source != effect_layer_outline_source_alpha || count > 0U; }

    MEANING("Place on the outline as it is stated of a place on it as it is stretched") auto unstretched(const Site& at) const -> Site {
        return with<&Site::position>(at, at.bounds.xy + middle + (at.local() - middle) * inverse);
    }

    auto stretched(const Shape_contour stated) const -> Shape_contour {
        const float2 slope = stated.slope * inverse;
        const float squeezed = safe_div(metal::length(slope), metal::length(stated.slope), 1.0F);
        return Shape_contour{stated.distance / squeezed, slope / squeezed, stated.width / squeezed}.grown(growth);
    }

    MEANING("The regions as they run together, each with what it carries into the joint") template <typename Carried, typename Fill>
    [[gnu::always_inline]] auto joined(const Site& at, const Fill fill) const {
        struct Joined {
            Shape_join<Carried> shape;
            float4 corners = float4(INFINITY, INFINITY, -INFINITY, -INFINITY);
        };

        return fold(Steps<effect_layer_most_regions>(count), Joined{{flow, Carried(0.0F)}}, [&](const uint index, const Joined held) __attribute__((always_inline)) {
            const effect_layer_region region = regions[index];
            const float4 box = region.rectangle;
            const auto nearby = [&] {
                const Shape_contour own = region_contour(at, region);
                return held.shape.joined(own, fill(index, region, own));
            };
            const auto shape = held.shape.counts(region_outside(at.local(), box, region.growth)) ? nearby() : held.shape;
            return Joined{shape, float4(metal::min(held.corners.xy, box.xy), metal::max(held.corners.zw, box.xy + box.zw))};
        });
    }

    MEANING("Distance to the stated outline and the region its length follows, the rectangle around all regions when several meet") [[gnu::always_inline]] auto traced(const Site& at) const {
        struct Trace {
            effect_layer_region region;
            Shape_contour contour;
        };

        const effect_layer_region bounds{.rectangle = float4(float2(0.0F), at.bounds.zw)};
        const auto single = [&](const effect_layer_region region) __attribute__((always_inline)) { return Trace{region, region_contour(at, region)}; };
        const auto spanned = [&]() __attribute__((always_inline)) {
            const auto [shape, corners] = joined<float>(at, [](const uint, const thread effect_layer_region&, const Shape_contour) { return 0.0F; });
            return Trace{count > 0U ? effect_layer_region{.rectangle = float4(corners.xy, corners.zw - corners.xy)} : bounds, shape.contour()};
        };
        const bool whole = source == effect_layer_outline_source_bounds;
        return whole || count == 1U ? single(whole ? bounds : regions[0]) : spanned();
    }
};

struct Layer_mark {
    Shape_contour contour;
    float cover MEANING("Share of the pixel inside it, by the opacity of the layer where that is the outline");

    static auto of(const Site& at, const effect_layer_shape shape, const device effect_layer_region* const regions) -> Layer_mark {
        const Shape_contour contour = Layer_outline{shape.source, shape.flow, regions, shape.regions}.traced(at).contour;
        return {contour, shape.source == effect_layer_outline_source_alpha ? at.color.a : contour.area(float2(at.pixel))};
    }

    static auto of(const Site& at, const effect_layer_shape shape) -> Layer_mark { return of(at, shape, at.items<effect_layer_region>()); }
};

#endif
