#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Strand_guide {
    Dual<2> along;
    Dual<2> across;
    bool closed;

    auto steered(const Dual<2> offset) const -> Strand_guide { return {along, across + offset, closed}; }

    auto metric() const -> metal::float2x2 { return {along.slope * (closed ? math_tau * across.value : 1.0F), across.slope}; }

    auto location() const -> Surface_location {
        const Dual<2> x = closed ? across * cospi(along * 2.0F) : along;
        const Dual<2> y = closed ? across * cospi(along * 2.0F - 0.5F) : across;
        const auto bend = [&](const int right, const int down) { return float3(x.curvature[right][down], y.curvature[right][down], 0.0F); };
        return {float3(x.value, y.value, 0.0F), float3(x.slope.x, y.slope.x, 0.0F), float3(x.slope.y, y.slope.y, 0.0F), metal::float3x3(bend(0, 0), bend(0, 1), bend(1, 1))};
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

    auto row(const float index) const -> int { return Repeating_lines{metal::float2x2(1.0F), rows}.wrapped(int(index)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto straight_guide(const Surface_location at, const float angle) -> Strand_guide {
    const float2 heading = bearing(angle);
    return {plane_axis(at, heading), plane_axis(at, float2(-heading.y, heading.x)), false};
}

MEANING("Guide whose pattern closes the tile, step holding the meters along and across it after which that pattern comes round, 0 where it never does")

static inline auto straight_guide(const Surface_location at, const float angle, const float2 step, const Pattern_period period) -> Repeating_guide {
    const auto crossed = [&]() -> Repeating_lines {
        const Repeating_lattice tile = repeating(metal::float2x2(float2(step.x, 0.0F), float2(0.0F, step.y)), period, angle);
        return {tile.stated, tile.rows()};
    };
    const auto beside = [&]() -> Repeating_lines {
        const Repeating_lines lines = repeating_lines(step.y, period, angle + M_PI_2_F);
        return {rotation(float2(0.0F, 1.0F)) * lines.stated, lines.count};
    };
    const auto ahead = [&]() -> Repeating_lines { return {repeating_lines(step.x, period, angle).stated, 0}; };
    const Repeating_lines fitted = metal::all(step > 0.0F) ? crossed() : step.y > 0.0F ? beside() : ahead();
    const metal::float2x2 axes = metal::transpose(fitted.stated);
    const float2 change(metal::length(axes[0]), metal::length(axes[1]));
    return {{plane_axis(at, axes[0] / change.x), plane_axis(at, axes[1] / change.y), false}, step / change, fitted.count};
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
