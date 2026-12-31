#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_fixings_uphill = 16, material_fixings_cycle = 32 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_fixings {
    packed_float2 spacing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between fixings along a unit and across it. 0 along for none, 0 across for one row down each side") USUAL(0.01F, 1.2F);
    packed_float2 margin PARAMETER(parameter_unit_meter,
        0.0F,
        10.0F,
        "Distance from the ends and the sides of a unit to the nearest of them, one row down the middle of units too narrow for two. Where no unit is laid, the place of the first, right and down")
        USUAL(0.01F, 0.1F);
    float stray PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Farthest one stands beside its place") USUAL(0.0F, 0.01F);
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of each row along itself over the one before, in spacings, unless it follows such lines") USUAL(0.0F, 0.5F);
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the rows where no unit is laid");
    uint32_t supported PARAMETER(
        parameter_unit_one, 0U, 1U, "1 where they follow lines that run on behind the units, as studs, battens, joists or ribs, 0 where each unit is set out from its own middle");
    uint32_t seed SEED("Draw of the fixings");
#ifdef __METAL_VERSION__
    auto stated(const Surface_state& held) const -> bool { return spacing.x > 0.0F && (spacing.y > 0.0F || present(float3(held.unit.half_extent).xy)); }

    auto cycled(const float2 change) const -> float2 {
        const auto apart = [&](const float rows) { return metal::abs(stagger * rows - metal::rint(stagger * rows)) > 0x1p-10F || metal::fmod(rows, change.y) > 0.0F; };
        return float2(change.x, fold(Steps<material_fixings_cycle>(), 1.0F, [](const uint, const float rows) { return rows + 1.0F; }, apart));
    }

    auto steps(const float2 change = 1.0F) const -> shading_pattern_steps {
        const float2 repeat = cycled(change) * float2(spacing);
        return {float2(repeat.x, 0.0F), float2(0.0F, repeat.y), angle};
    }

    auto owned(const Surface_object by) const -> uint { return (by.object | by.instance) != 0U ? hashed(int4(int(by.object), int(by.instance), 0, 0), seed).x : seed; }

    auto on(const Surface_location at, const Pattern_period period, const Surface_object object = {}, const float2 change = 1.0F) const -> struct Fixing_rows;

    auto rows(const Surface_state& held) const -> struct Fixing_rows;

    auto nearest(const Surface_state& held) const -> struct Fixing;

    template <typename State, typename Step>
    auto uphill(const Surface_state& held, const float2 fall, const float length, const State initial, const Step step) const -> State;
#endif
} material_fixings;

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Fixing {
    Dual<2> along = INFINITY;
    Dual<2> across = INFINITY;
    uint4 key;
    float2 number MEANING("Its place in its row, and that row");
    float2 apart MEANING("Mean meters from one to the next along the rows and across them");
    bool own MEANING("Whether it goes through the unit in view, and not one uphill of it") = false;

    auto distance() const -> Dual<2> { return length(along, across); }

    auto covered(const float2 half_size, const float corner = INFINITY, const float blend = 0.0F) const -> Dual<2> {
        const auto met = [&] {
            const float radius = corner_extent(half_size, corner);
            const Dual<2> edge = rounded_box(half_size, radius)(along, across).distance;
            const Dual<2> seen = frequency_clamp(2.0F * max(length(gradient(along)) / apart.x, length(gradient(across)) / apart.y));
            const float filled = 4.0F * half_size.x * half_size.y * Shape_bounds::box(half_size, radius).filled;
            return shape_coverage(edge, blend) * seen + metal::min(filled / (apart.x * apart.y), 1.0F) * (1.0F - seen);
        };
        return own && metal::all(half_size > 0.0F) ? met() : Dual<2>();
    }
};

struct Fixing_rows {
    enum class Ground : uint { unit, lines, wall };

    Dual_vector<2, 2> place MEANING("Sample along the rows and across them, from the middle of the unit or the origin of the wall");
    float2 origin MEANING("Place of the fixing numbered 0");
    float2 pitch;
    float2 most MEANING("Highest number on the unit, infinite along rows that run on") = INFINITY;
    float2 reach MEANING("Farthest one stands from the middle of its unit") = INFINITY;
    float2 apart;
    float stagger;
    float stray;
    uint seed;
    Ground ground;
    int owner MEANING("Identity of the unit, or its course where lines run on behind it") = 0;
    int2 closing MEANING("Lines and courses that differ before the tile comes round, 0 where they never do") = 0;
    float course MEANING("Meters across the unit to the course counted next, 0 where nothing runs on behind the units") = 0.0F;
    Repeating_lattice lattice = {};
    float2 cycle MEANING("Fixings and rows after which their shift, and what a family changes from one to the next, comes round") = 1.0F;

    auto limited(const float number, const int axis) const -> float { return metal::isinf(most[axis]) ? number : metal::clamp(number, 0.0F, most[axis]); }

    auto shifted(const float row) const -> float { return metal::fract(stagger * row); }

    auto named(const float2 number, const float courses) const -> int4 {
        const bool turned = course < 0.0F;
        const float2 whole = metal::floor(number / cycle);
        switch (ground) {
        case Ground::unit:
            return int4(int2(number), owner, 0);
        case Ground::lines:
            return int4(
                wrapped_index(int(turned ? -number.x : number.x), closing.x), int(turned ? most.y - number.y : number.y), wrapped_index(owner + int(turned ? -courses : courses), closing.y), 1);
        case Ground::wall:
            return int4(lattice.wrapped(int2(whole)) * int2(cycle) + int2(number - whole * cycle), 0, 2);
        }
    }

    [[gnu::always_inline]] auto at(const float2 number, const float courses = 0.0F) const -> Fixing {
        const uint4 key = hashed(named(number, courses), seed);
        const float2 middle = origin + float2(number.x + shifted(number.y), number.y) * pitch + float2(0.0F, courses * metal::abs(course));
        const float2 seat = middle + stray * (2.0F * unit_draws(key).xy - 1.0F);
        return {place[0] - seat.x, place[1] - seat.y, key.zwxy, number, apart, courses == 0.0F && metal::all(metal::abs(middle) <= reach + finest_relief)};
    }

    template <typename State, typename Step>
    [[gnu::always_inline]] auto near(const State initial, const Step step) const -> State {
        const float2 local = safe_div(place.value() - origin, pitch);
        return fold(Steps<4U>(), initial, [&](const uint index, const State before) __attribute__((always_inline)) {
            const float row = limited(metal::floor(local.y) + float(index >> 1U), 1);
            return step(before, at(float2(limited(metal::floor(local.x - shifted(row)) + float(index & 1U), 0), row)));
        });
    }

    [[gnu::always_inline]] auto nearest() const -> Fixing {
        return by_reference([&]() __attribute__((always_inline)) -> Fixing {
            const auto level = [&]() __attribute__((always_inline)) {
                const float2 local = safe_div(place.value() - origin, pitch);
                const float row = limited(metal::rint(local.y), 1);
                return at(float2(limited(metal::rint(local.x), 0), row));
            };
            const auto closest = [&]() __attribute__((always_inline)) {
                return near(Fixing{}, [](const Fixing before, const Fixing next) __attribute__((always_inline)) { return next.distance().value < before.distance().value ? next : before; });
            };
            return stagger > 0.0F || 8.0F * stray > metal::min(pitch.x, pitch.y) ? closest() : level();
        });
    }

    template <typename State, typename Step>
    [[gnu::always_inline]] auto uphill(const float2 fall, const float length, const State initial, const Step step) const -> State {
        return by_reference([&]() __attribute__((always_inline)) -> State {
            const int axis = int(metal::abs(fall.y) > metal::abs(fall.x));
            const float climb = -metal::sign(fall[axis]);
            const float2 local = safe_div(place.value() - origin, pitch);
            const float level = limited(metal::rint(local.y), 1);
            const float from = axis == 0 ? local.x - shifted(level) : local.y;
            const float count = most[axis] + 1.0F;
            const bool divided = metal::isfinite(count);
            const float below = climb < 0.0F ? metal::ceil(from) : metal::floor(from);
            const float start = divided ? metal::clamp(below, climb < 0.0F ? 0.0F : -1.0F, climb < 0.0F ? count : count - 1.0F) : below;
            const float stride = divided && course != 0.0F ? metal::abs(course) / count : pitch[axis];
            return fold(Steps<material_fixings_uphill>(climb != 0.0F ? 2.0F + metal::ceil(length / stride) : 1.0F), initial, [&](const uint index, const State before) {
                const float number = climb != 0.0F ? start + climb * float(index) : level;
                const float courses = divided ? metal::floor(number / count) : 0.0F;
                const float own = number - (divided ? courses * count : 0.0F);
                const bool reached = courses == 0.0F || (axis == 1 && course != 0.0F);
                const Fixing next = at(axis == 0 ? float2(own, level) : float2(limited(metal::rint(local.x - shifted(own)), 0), own), courses);
                return reached && (next.own || courses != 0.0F) ? step(before, next) : before;
            });
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_fixings::on(const Surface_location at, const Pattern_period period, const Surface_object object, const float2 change) const -> Fixing_rows {
    const Repeating_lattice lattice = repeating(steps(change), period.on(at));
    const metal::float2x2 axes = metal::transpose(lattice.stated);
    return {
        .place = {{{plane_axis(at, axes[0]), plane_axis(at, axes[1])}}},
        .origin = float2(margin),
        .pitch = float2(spacing),
        .apart = float2(spacing),
        .stagger = stagger,
        .stray = stray,
        .seed = owned(object),
        .ground = Fixing_rows::Ground::wall,
        .lattice = lattice,
        .cycle = cycled(change)
    };
}

[[gnu::always_inline]] inline auto material_fixings::rows(const Surface_state& held) const -> Fixing_rows {
    return by_reference([&]() __attribute__((always_inline)) -> Fixing_rows {
        struct Supports {
            float2 stretch = 1.0F;
            float start;
            int2 closing = 0;
            float course;
        };

        const float2 half_extent = float3(held.unit.half_extent).xy;
        const auto behind = [&]() -> Supports {
            const float2 step(held.unit.course);
            const float2 along = float3(held.unit.along).xy;
            const float rise = metal::length(step);
            const float facing = safe_div(wedge(along, step), rise);
            const bool level = metal::abs(facing) > M_SQRT1_2_F;
            const float2 heading = level ? float2(step.y, -step.x) * (metal::sign(facing) / rise) : along;
            const Repeating_lattice lines = repeating(metal::float2x2(float2(spacing.x, 0.0F), float2(0.0F)), held.period, metal::precise::atan2(heading.y, heading.x));
            const float stretch = 1.0F / (lines.stated * heading).x;
            return {
                float2(stretch, 1.0F),
                -stretch * (lines.stated * float3(held.unit.center).xy).x,
                int2(lines.columns(), int(metal::rint(safe_div(metal::dot(metal::abs(step), held.period.length), rise * rise)))),
                level ? metal::copysign(rise, facing) : 0.0F
            };
        };
        const auto set_out = [&]() __attribute__((always_inline)) -> Fixing_rows {
            const bool2 running(supported != 0U, false);
            const Supports held_by = running.x ? behind() : Supports{};
            const float2 inside = metal::max(half_extent - float2(margin), 0.0F);
            const float2 pitch = held_by.stretch * float2(spacing.x, spacing.y > 0.0F ? spacing.y : 2.0F * (inside.y > 0.0F ? inside.y : half_extent.y));
            const float2 last = metal::floor(2.0F * inside / pitch);
            return {
                .place = {{{plane_axis(held.unit.within, float2(1.0F, 0.0F)), plane_axis(held.unit.within, float2(0.0F, 1.0F))}}},
                .origin = metal::select(-0.5F * last * pitch, float2(held_by.start), running),
                .pitch = pitch,
                .most = metal::select(last, float2(INFINITY), running),
                .reach = metal::select(inside, half_extent, running),
                .apart = metal::select(2.0F * half_extent / (last + 1.0F), pitch, running),
                .stagger = running.x ? 0.0F : stagger,
                .stray = stray,
                .seed = running.x ? owned(held.object) : seed,
                .ground = running.x ? Fixing_rows::Ground::lines : Fixing_rows::Ground::unit,
                .owner = running.x ? held.unit.address.y : as_type<int>(held.unit.own.element),
                .closing = held_by.closing,
                .course = held_by.course
            };
        };
        return present(half_extent) ? set_out() : on(held.site, held.period, held.object);
    });
}

[[gnu::always_inline]] inline auto material_fixings::nearest(const Surface_state& held) const -> Fixing { return stated(held) ? rows(held).nearest() : Fixing{}; }

template <typename State, typename Step>
[[gnu::always_inline]] inline auto material_fixings::uphill(const Surface_state& held, const float2 fall, const float length, const State initial, const Step step) const -> State {
    return stated(held) ? rows(held).uphill(fall, length, initial, step) : initial;
}

#endif
