#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Strand_guide {
    Dual<2> along;
    Dual<2> across;
    bool closed;
    float stretch MEANING("Most a regular spacing along it or across may change by to close that tile") = 1.0F;
    metal::float2x2 tile MEANING("Change of along and across from edge to edge of a repeating tile, to the right and down, 0 for a side that is open") = metal::float2x2(0.0F);

    auto repeats() const -> bool2 { return bool2(metal::any(tile[0] != 0.0F), metal::any(tile[1] != 0.0F)); }

    auto sides() const -> metal::float2x2 {
        const bool2 held = repeats();
        const float2 right = held.x ? tile[0] : held.y ? float2(tile[1].y, -tile[1].x) : float2(1.0F, 0.0F);
        return {right, held.y ? tile[1] : float2(-right.y, right.x)};
    }

    auto fitted(const metal::float2x2 steps) const -> Repeating_lattice {
        const metal::float2x2 edges = sides();
        const float2 lengths(metal::length(edges[0]), metal::length(edges[1]));
        const metal::float2x2 frame(edges[0] / lengths.x, edges[1] / lengths.y);
        const Repeating_lattice lattice = repeating(inverted(frame) * steps, {metal::select(float2(0.0F), lengths, repeats()), stretch});
        return with<&Repeating_lattice::cell>(lattice, frame * lattice.cell);
    }

    auto closing(const Pattern_period period, const metal::float2x2 axes) const -> Strand_guide {
        const metal::float2x2 edges(float2(period.length.x, 0.0F), float2(0.0F, period.length.y));
        return with<&Strand_guide::stretch, &Strand_guide::tile>(*this, period.stretch, metal::transpose(axes) * edges);
    }

    auto steered(const Dual<2> offset) const -> Strand_guide { return with<&Strand_guide::across>(*this, across + offset); }

    auto metric() const -> metal::float2x2 { return {along.slope * (closed ? math_tau * across.value : 1.0F), across.slope}; }

    auto location() const -> Surface_location {
        const Dual<2> x = closed ? across * cospi(along * 2.0F) : along;
        const Dual<2> y = closed ? across * cospi(along * 2.0F - 0.5F) : across;
        const auto bend = [&](const int right, const int down) { return float3(x.curvature[right][down], y.curvature[right][down], 0.0F); };
        return {float3(x.value, y.value, 0.0F), float3(x.slope.x, y.slope.x, 0.0F), float3(x.slope.y, y.slope.y, 0.0F), metal::float3x3(bend(0, 0), bend(0, 1), bend(1, 1)), closed ? metal::float2x3(0.0F) : metal::float2x3(float3(tile[0], 0.0F), float3(tile[1], 0.0F))};
    }

    auto footprint() const -> Dual_vector<2, 2> {
        const auto tangent = gradient(along.without_unresolved_variance());
        const auto x = closed ? tangent * (math_tau * across.without_unresolved_variance()) : tangent;
        const auto y = gradient(across.without_unresolved_variance());
        const Dual<2> a = length_squared(x);
        const Dual<2> b = length_squared(y);
        const Dual<2> major = sqrt(0.5F * (a + b + length(a - b, 2.0F * dot(x, y))));
        return {{{major, safe_div(abs(x[0] * y[1] - x[1] * y[0]), major)}}};
    }
};

struct Repeating_guide {
    Strand_guide path;
    float2 step MEANING("Meters along and across it after which its pattern comes round, as the tile took them");
    int rows MEANING("Steps across that differ before the tile comes round, 0 where they never do");

    auto row(const float index) const -> int { return wrapped_index(int(index), rows); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto straight_guide(const Surface_location at, const float angle, const Pattern_period period = {}) -> Strand_guide {
    const metal::float2x2 axes = rotation(angle);
    return Strand_guide{plane_axis(at, axes[0]), plane_axis(at, axes[1]), false}.closing(period, axes);
}

MEANING("Guide whose pattern closes the tile, step holding the meters along and across it after which that pattern comes round, 0 where it never does")

static inline auto straight_guide(const Surface_location at, const float angle, const float2 step, const Pattern_period period) -> Repeating_guide {
    const bool beside = step.x <= 0.0F && step.y > 0.0F;
    const metal::float2x2 steps(float2(beside ? step.y : step.x, 0.0F), float2(0.0F, beside ? 0.0F : step.y));
    const Repeating_lattice tile = repeating(steps, period, beside ? angle + M_PI_2_F : angle);
    const metal::float2x2 axes = metal::transpose(beside ? rotation(float2(0.0F, 1.0F)) * tile.stated : tile.stated);
    const float2 change(metal::length(axes[0]), metal::length(axes[1]));
    const metal::float2x2 taken(axes[0] / change.x, axes[1] / change.y);
    return {Strand_guide{plane_axis(at, taken[0]), plane_axis(at, taken[1]), false}.closing(period, taken), step / change, beside ? tile.columns() : tile.rows()};
}

MEANING("Place measured from the nearest of its copies one step apart, or from the one past it on each axis asked for. A step of 0 leaves it alone")

static inline auto from_nearest(const Dual_vector<2, 2> offset, const float2 step, const float2 beyond = 0.0F) -> Dual_vector<2, 2> {
    const float2 steps = safe_div(offset.value(), step);
    const float2 nearest = metal::rint(steps);
    return offset - (nearest + metal::copysign(beyond, steps - nearest)) * step;
}

MEANING("Folds the copies of a place around a point, up to two on each axis it repeats along")

template <typename State, typename Visit>
[[gnu::always_inline]] static inline auto over_copies(const Dual_vector<2, 2> offset, const float2 step, const State start, const Visit visit) -> State {
    constexpr uint copies = 4U;
    return fold(Steps<copies>(), start, [&](const uint copy, const State held) {
        const float2 beyond(uint2(copy, copy >> 1U) & 1U);
        return metal::all(step >= FLT_MIN * beyond) ? visit(from_nearest(offset, step, beyond), held) : held;
    });
}

static inline auto round_guide(const Surface_location at, const float2 center) -> Strand_guide {
    const Dual<2> x = plane_axis(at, float2(1.0F, 0.0F)) - center.x;
    const Dual<2> y = plane_axis(at, float2(0.0F, 1.0F)) - center.y;
    const float squared = x.value * x.value + y.value * y.value;
    return {squared > 0.0F ? turn(x, y) : Dual<2>(), length(x, y), true};
}

static inline auto arc_guide(const Surface_location at, const float angle, const float radius) -> Strand_guide {
    constexpr float widest = M_PI_F / 3.0F;
    const float2 border = bearing(widest);
    const Strand_guide path = straight_guide(at, angle);
    const float lane = metal::rint(path.along.value / (2.0F * border.y * radius));
    const float sine = path.along.value / radius - 2.0F * border.y * lane;
    const float cosine = metal::sqrt((1.0F - sine) * (1.0F + sine));
    const float bend = 1.0F / (radius * cosine * cosine * cosine);
    const Dual<2> bow = path.along.mapped(radius * (cosine - border.x), -sine / cosine, -bend);
    return {path.along.mapped(radius * (2.0F * widest * lane + metal::asin(sine)), 1.0F / cosine, sine * bend), path.across - bow * metal::cospi(lane), false};
}

#endif
