#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_fixings_uphill = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_fixings {
    packed_float2 spacing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between fixings along a unit and across it. 0 along for none, 0 across for one row down each side") USUAL(0.01F, 1.2F);
    packed_float2 margin PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from the ends and the sides of a unit to the nearest of them, one row down the middle of units too narrow for two")
        USUAL(0.01F, 0.1F);
    float stray PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Farthest one stands beside its place") USUAL(0.0F, 0.01F);
    uint32_t supported PARAMETER(
        parameter_unit_one, 0U, 1U, "1 where they follow lines that run on behind the units, as studs, battens, joists or ribs, 0 where each unit is set out from its own middle");
    uint32_t seed SEED("Draw of the fixings");
#ifdef __METAL_VERSION__
    auto stated(const Surface_state held) const -> bool { return spacing.x > 0.0F && (spacing.y > 0.0F || present(float3(held.unit.half_extent).xy)); }

    auto rows(const Surface_state held) const -> struct Fixing_rows;

    auto nearest(const Surface_state held) const -> struct Fixing;

    template <typename State, typename Step>
    auto uphill(const Surface_state held, const float2 fall, const float length, const State initial, const Step step) const -> State;
#endif
} material_fixings;

#ifdef __METAL_VERSION__

struct Fixing {
    Dual<2> along = INFINITY;
    Dual<2> across = INFINITY;
    uint4 key;
    float2 apart MEANING("Mean meters from one to the next along the unit and across it");
    bool own MEANING("Whether it goes through the unit in view, and not one uphill of it") = false;

    auto covered(const float radius, const float corner = 1.0F) const -> Dual<2> {
        const auto met = [&] {
            const float2 half_size(radius);
            const Dual<2> edge = rounded_box(half_size, corner * radius)(along, across).distance;
            const Dual<2> seen = frequency_clamp(2.0F * length(gradient(edge.without_unresolved_variance())) / metal::min(apart.x, apart.y));
            const float filled = 4.0F * radius * radius * Shape_bounds::box(half_size, corner * radius).filled;
            return shape_coverage(edge) * seen + metal::min(filled / (apart.x * apart.y), 1.0F) * (1.0F - seen);
        };
        return own && radius > 0.0F ? met() : Dual<2>();
    }
};

struct Fixing_rows {
    Dual_vector<2, 2> place MEANING("Sample from the middle of the unit, along it and across it");
    float2 half_extent;
    float2 origin MEANING("Place of the fixing numbered 0");
    float2 pitch;
    float2 most MEANING("Highest number on the unit, infinite along lines that run on");
    float course MEANING("Meters across the unit to the course counted next, 0 where nothing runs on behind the units");
    Lattice_repeat lines;
    float2 heading MEANING("Direction of the unit on the wall");
    int address;
    uint element;
    float stray;
    uint seed;

    auto at(const float2 number, const float courses) const -> Fixing {
        const bool2 running = metal::isinf(most);
        const float2 along = lines.wrapped(float2(number.x));
        const float line = !running.x ? number.x : metal::abs(heading.x) > metal::abs(heading.y) ? along.x : along.y;
        const float row = running.y ? lines.wrapped(float2(number.y)).y : number.y;
        const uint4 key = hashed(int4(int(line), int(row), running.x ? address + int(metal::copysign(courses, courses * course)) : as_type<int>(element), int(running.x)), seed);
        const float2 seat = origin + number * pitch + float2(0.0F, courses * metal::abs(course)) + stray * (2.0F * unit_draws(key).xy - 1.0F);
        return {
            place[0] - seat.x, place[1] - seat.y, key.zwxy, float2(pitch.x, running.y ? pitch.y : 2.0F * half_extent.y / (most.y + 1.0F)), courses == 0.0F && metal::all(metal::abs(seat) < half_extent)
        };
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_fixings::rows(const Surface_state held) const -> Fixing_rows {
    const float2 between(spacing);
    const bool whole = present(float3(held.unit.half_extent).xy);
    const bool running = supported != 0U || !whole;
    const Surface_location at = whole ? held.unit.within : held.site;
    const float2 half_extent = whole ? float3(held.unit.half_extent).xy : float2(INFINITY);
    const float2 heading = whole ? float3(held.unit.along).xy : float2(1.0F, 0.0F);
    const float2 reach = metal::max(half_extent - float2(margin), 0.0F);
    const Lattice_repeat lines = Lattice_repeat::fitted(whole ? Pattern_period(float2(held.unit.period), held.period.stretch) : held.period, whole ? float2(between.x) : between);
    const float2 pitch(running ? metal::length(heading * lines.pitch) : between.x, !whole ? lines.pitch.y : between.y > 0.0F ? between.y : 2.0F * (reach.y > 0.0F ? reach.y : half_extent.y));
    const float2 most(running ? INFINITY : metal::floor(2.0F * reach.x / pitch.x), whole ? metal::floor(2.0F * reach.y / pitch.y) : INFINITY);
    const float2 origin(running ? -metal::dot(whole ? float3(held.unit.center).xy : float2(0.0F), heading) : -0.5F * most.x * pitch.x, whole ? -0.5F * most.y * pitch.y : 0.0F);
    return {
        .place = {{{at.along(float3(1.0F, 0.0F, 0.0F)), at.along(float3(0.0F, 1.0F, 0.0F))}}},
        .half_extent = half_extent,
        .origin = origin,
        .pitch = pitch,
        .most = most,
        .course = running && whole ? metal::dot(float2(held.unit.course), float2(-heading.y, heading.x)) : 0.0F,
        .lines = lines,
        .heading = heading,
        .address = held.unit.address.y,
        .element = held.unit.own.element,
        .stray = stray,
        .seed = seed
    };
}

static inline auto numbered(const Fixing_rows set, const float2 place) -> float2 {
    const auto limited = [&](const int axis) { return metal::isinf(set.most[axis]) ? place[axis] : metal::clamp(place[axis], 0.0F, set.most[axis]); };
    return float2(limited(0), limited(1));
}

[[gnu::always_inline]] inline auto material_fixings::nearest(const Surface_state held) const -> Fixing {
    const auto met = [&] {
        const Fixing_rows set = rows(held);
        return set.at(numbered(set, metal::rint(safe_div(set.place.value() - set.origin, set.pitch))), 0.0F);
    };
    return stated(held) ? met() : Fixing{};
}

template <typename State, typename Step>
[[gnu::always_inline]] inline auto material_fixings::uphill(const Surface_state held, const float2 fall, const float length, const State initial, const Step step) const -> State {
    const auto climbed = [&] {
        const Fixing_rows set = rows(held);
        const int axis = int(metal::abs(fall.y) > metal::abs(fall.x));
        const float climb = -metal::sign(fall[axis]);
        const float2 place = safe_div(set.place.value() - set.origin, set.pitch);
        const float2 level = numbered(set, metal::rint(place));
        const float count = set.most[axis] + 1.0F;
        const bool divided = metal::isfinite(count);
        const float below = climb < 0.0F ? metal::ceil(place[axis]) : metal::floor(place[axis]);
        const float start = divided ? metal::clamp(below, climb < 0.0F ? 0.0F : -1.0F, climb < 0.0F ? count : count - 1.0F) : below;
        const float stride = divided && set.course != 0.0F ? metal::abs(set.course) / count : set.pitch[axis];
        return fold(Steps<material_fixings_uphill>(climb != 0.0F ? 2.0F + metal::ceil(length / stride) : 1.0F), initial, [&](const uint index, const State before) {
            const float number = climb != 0.0F ? start + climb * float(index) : level[axis];
            const float courses = divided ? metal::floor(number / count) : 0.0F;
            const float own = number - (divided ? courses * count : 0.0F);
            const bool reached = courses == 0.0F || (axis == 1 && set.course != 0.0F);
            const Fixing next = set.at(axis == 0 ? float2(own, level.y) : float2(level.x, own), courses);
            return reached && (next.own || courses != 0.0F) ? step(before, next) : before;
        });
    };
    return stated(held) ? climbed() : initial;
}

#endif
