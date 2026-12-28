#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "repeats.h"
#include "signed_distance.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { shading_border_sides = 64 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) shading_border_corner : uint32_t {
    shading_border_corner_mitered MEANING("Both runs reach the diagonal and meet there as mirror images"),
    shading_border_corner_squared MEANING("Runs stop at a square with a piece of its own"),
    shading_border_corner_round MEANING("One run bends around every corner")
} shading_border_corner;

typedef struct shading_border {
    packed_float2 half_extent PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Half the width and height of the outer edge. An outline with equal sides takes the first, from the middle to a side")
        SUBJECT(pattern);
    float width PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Breadth of the border, inward from its outer edge") SUBJECT(pattern);
    float period PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Distance after which its figure repeats, fitted so that every side holds whole repeats") SUBJECT(pattern);
    float radius PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Radius of the outer edge at a round corner") SUBJECT(pattern);
    uint32_t sides PARAMETER(parameter_unit_one, 0, shading_border_sides, "Sides of the outline: 4 for a rectangle, 3 or 5 and up for equal sides, fewer for a ring") SUBJECT(pattern);
    shading_border_corner corner SUBJECT(pattern);
#ifdef __METAL_VERSION__
    template <int N>
    auto operator()(const Dual_vector<2, N> at) const -> struct Border_place<N>;
#endif
} shading_border;

static_assert(sizeof(shading_border) == 28U && alignof(shading_border) == 4U);

#ifdef __METAL_VERSION__

template <int N>
struct Border_place {
    Dual<N> along MEANING("Repeats along the run from the nearest corner, from its start in a run without corners");
    Dual<N> across MEANING("Share of the breadth, 0 at the outer edge and 1 at the inner");
    float mirrored MEANING("-1 on the half of a side whose figure is a mirror image, 1 elsewhere");
    float fold MEANING("Distance to the nearest line a figure is mirrored in, infinite where none is");
    uint side;
    int repeat MEANING("Number of the repeat, counted counterclockwise from the start of its side");
    bool corner MEANING("In the square of a corner, whose own place runs from 0 to 1 along both sides");

    auto inside() const -> bool { return across.value >= 0.0F && across.value <= 1.0F; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <int N>
[[gnu::always_inline]] inline auto shading_border::operator()(const Dual_vector<2, N> at) const -> Border_place<N> {
    struct Side {
        Dual<N> depth;
        Dual<N> tangent;
        float length;
        float lean;
        uint number;
    };

    const float2 half_size(half_extent);
    const float2 place = at.value();
    const auto whole = [&](const float length) { return metal::max(Lattice_repeat::fitted(float2(length, 0.0F), float2(period)).count.x, 1.0F); };
    const auto boxed = [&] {
        const bool level = half_size.y - metal::abs(place.y) < half_size.x - metal::abs(place.x);
        const int lane = int(level);
        const float outward = place[lane] < 0.0F ? -1.0F : 1.0F;
        return Side{half_size[lane] - at[lane] * outward, at[1 - lane] * (level ? -outward : outward), 2.0F * half_size[1 - lane], 1.0F, uint(level) + 2U * uint(outward < 0.0F)};
    };
    const auto equal = [&] {
        const float share = float(sides) / math_tau;
        const float number = metal::rint(metal::any(place != 0.0F) ? metal::precise::atan2(place.y, place.x) * share : 0.0F);
        const float2 heading = bearing(number / share);
        const float lean = metal::tan(M_PI_F / float(sides));
        return Side{half_size.x - dot(at, heading), dot(at, float2(-heading.y, heading.x)), 2.0F * half_size.x * lean, lean, uint(int(number) + int(sides)) % sides};
    };
    const auto cornered = [&](const Side side) {
        const bool squared = corner == shading_border_corner_squared;
        const float reach = width * side.lean;
        const float run = side.length - 2.0F * reach;
        const Dual<N> passed = 0.5F * side.length - abs(side.tangent);
        const float count = whole(squared ? run : side.length);
        const float pace = run > 0.0F ? (squared ? count : count - 2.0F * safe_div(reach, period)) / run : safe_div(1.0F, period);
        const bool near = passed.value < reach;
        const Dual<N> along = near ? (squared ? passed / reach : passed * safe_div(1.0F, period)) : (passed - reach) * pace + (squared ? 0.0F : safe_div(reach, period));
        const bool past = side.tangent.value > 0.0F;
        const float middle = metal::abs(side.tangent.value);
        const float diagonal = metal::abs(passed.value - side.depth.value * side.lean) * metal::rsqrt(1.0F + side.lean * side.lean);
        return Border_place<N>{
            along,
            side.depth / width,
            past ? -1.0F : 1.0F,
            squared ? (near ? INFINITY : metal::min(middle, passed.value - reach)) : metal::min(middle, diagonal),
            side.number,
            int(metal::floor(past ? count - along.value : along.value)),
            squared && near
        };
    };
    const auto ringed = [&] {
        const float count = whole(math_tau * (half_size.x - 0.5F * width));
        const Dual<N> along = metal::any(place != 0.0F) ? turn(at[0], at[1]) * count : Dual<N>(0.0F);
        return Border_place<N>{along, (half_size.x - length(at)) / width, 1.0F, INFINITY, 0U, int(metal::floor(along.value)), false};
    };
    const auto rounded = [&] {
        const Rounded_rectangle outline{half_size, float4(radius), 0.0F};
        const Shape_contour contour = Shape_contour::of(outline, place);
        const Outline_place held = outline.place(place, contour);
        const float pace = 1.0F / held.period(period);
        const auto composed_of = [&](const float level, const float2 slope) { return composed<2>(Dual<2>(level, slope), at); };
        return Border_place<N>{
            composed_of(held.along * pace, held.slope * pace), composed_of(-contour.distance / width, contour.slope * (-1.0F / width)), 1.0F, INFINITY, 0U, int(metal::floor(held.along * pace)), false
        };
    };
    return sides < 3U ? ringed() : sides == 4U ? (corner == shading_border_corner_round ? rounded() : cornered(boxed())) : cornered(equal());
}

#endif
