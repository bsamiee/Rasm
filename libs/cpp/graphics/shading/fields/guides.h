#pragma once

#ifdef __METAL_VERSION__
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
        const float2 outward = bearing(math_tau * along.value);
        const metal::float2x2 axes = closed ? metal::float2x2(float2(-outward.y, outward.x), outward) : metal::float2x2(1.0F);
        const metal::float2x2 steps = axes * metal::transpose(metric());
        const float2 point = closed ? outward * across.value : float2(along.value, across.value);
        return {float3(point, 0.0F), float3(steps[0], 0.0F), float3(steps[1], 0.0F)};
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

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto straight_guide(const Surface_location at, const float angle) -> Strand_guide {
    const float2 heading = bearing(angle);
    return {plane_axis(at, heading), plane_axis(at, float2(-heading.y, heading.x)), false};
}

static inline auto round_guide(const Surface_location at, const float2 center) -> Strand_guide {
    const Dual<2> x = plane_axis(at, float2(1.0F, 0.0F)) - center.x;
    const Dual<2> y = plane_axis(at, float2(0.0F, 1.0F)) - center.y;
    const float squared = x.value * x.value + y.value * y.value;
    return {squared > 0.0F ? turn(x, y) : Dual<2>(), length(x, y), true};
}

static inline auto swept_guide(const Surface_location at, const float angle, const float radius) -> Strand_guide {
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
