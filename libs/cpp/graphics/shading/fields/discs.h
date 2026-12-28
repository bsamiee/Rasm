#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "signed_distance.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Disc_moments {
    float4 integral;
    metal::float2x4 slope;
    float spread;

    auto covered() const -> Dual<2> { return {integral.x, float2(slope[0].x, slope[1].x), metal::float2x2(0.0F), integral.x * (1.0F - integral.x)}; }

    auto first(const uint axis) const -> Dual<2> { return {integral[axis + 1U], float2(slope[0][axis + 1U], slope[1][axis + 1U])}; }

    auto bowl() const -> Dual<2> {
        const float power = 4.0F * metal::max(integral.w - metal::length_squared(integral.yz), 0.0F);
        return {integral.x - integral.w, float2(slope[0].x - slope[0].w, slope[1].x - slope[1].w), metal::float2x2(0.0F), 0.0F, power * spread};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto disc_moments(const Dual<2> x, const Dual<2> y) -> Disc_moments {
    constexpr float thinnest = 0x1p-6F;
    const float2 at(x.value, y.value);
    const float2 dx(x.slope.x, y.slope.x);
    const float2 dy(x.slope.y, y.slope.y);
    const float spread = 0.5F * (metal::length_squared(dx) + metal::length_squared(dy));
    const float handed = metal::copysign(1.0F, wedge(dx, dy));
    const bool wide = metal::length_squared(dx) >= metal::length_squared(dy);
    const float2 longer = wide ? dx : dy;
    const float square = metal::max(metal::length_squared(longer), FLT_MIN);
    const float aspect = metal::abs(wedge(dx, dy)) / square;
    const float direction = wide ? handed : -handed;
    const auto turn = [&](const float2 u, const float2 v, const float2 pad) {
        const float2 first = wide ? u : u + pad;
        const float2 last = wide ? v + pad : v;
        return handed > 0.0F ? metal::float2x2(first, last) : metal::float2x2(last, first);
    };
    const auto transverse = [&](const float2 edge) { return direction * float2(-edge.y, edge.x); };
    const float pad = metal::max(thinnest - aspect, 0.0F);
    const metal::float2x2 turned = turn(dx, dy, pad * transverse(longer));
    const auto change = [&](const int axis) {
        const float2 u(x.curvature[axis].x, y.curvature[axis].x);
        const float2 v(x.curvature[axis].y, y.curvature[axis].y);
        const float2 lengthwise = wide ? u : v;
        const float rate = (handed * (wedge(u, dy) + wedge(dx, v)) - aspect * 2.0F * metal::dot(longer, lengthwise)) / square;
        return turn(u, v, pad > 0.0F ? pad * transverse(lengthwise) - rate * transverse(longer) : float2(0.0F));
    };
    const metal::float2x2 horizontal = change(0);
    const metal::float2x2 vertical = change(1);
    const Disc_moments none{float4(0.0F), metal::float2x4(0.0F), spread};
    const auto corner = [](const uint index) { return float2(((index + 1U) >> 1U) & 1U, (index >> 1U) & 1U) - 0.5F; };
    const auto triangle = [&](const float2 u, const float2 v) {
        const float doubled = wedge(u, v);
        const float2 offset = doubled * (u + v) / 6.0F;
        const float area = 0.5F * doubled;
        const float second = metal::length_squared(at) * area + 2.0F * metal::dot(at, offset) + doubled * (metal::dot(u, u + v) + metal::length_squared(v)) / 12.0F;
        return float4(area, at * area + offset, second);
    };
    const auto arc = [&](const float2 a, const float2 b) {
        constexpr float narrow = 0.25F;
        const float2 from = safe_normalize(a);
        const float2 to = safe_normalize(b);
        const float2 normal(to.y - from.y, from.x - to.x);
        const float angle = metal::precise::atan2(wedge(from, to), metal::dot(from, to));
        const float squared = angle * angle;
        const float sine = metal::sin(angle);
        const float2 remainder = squared * (float2(1.0F, 11.0F) / 10080.0F - squared * float2(1.0F, 43.0F) / 725760.0F);
        const float2 segment = metal::abs(angle) < narrow ? angle * squared * (1.0F / 12.0F + squared * (remainder - 1.0F / float2(240.0F, 80.0F)))
                                                          : float2(0.5F * (angle - sine), 0.25F * angle - sine * (2.0F + metal::cos(angle)) / 12.0F);
        return triangle(from - at, to - at) + float4(segment.x, normal * metal::length_squared(normal) / 12.0F, segment.y);
    };
    const auto walked = [&](const uint index, const Disc_moments sum) {
        const float2 origin = corner(index);
        const float2 step = corner(index + 1U) - origin;
        const float2 start = turned * origin;
        const float2 edge = turned * step;
        const float2 a = at + start;
        const float2 b = a + edge;
        const float squared = metal::length_squared(edge);
        const float middle = -metal::dot(a, edge) / squared;
        const float miss = wedge(a, edge);
        const float half_chord = metal::sqrt(metal::max(squared - miss * miss, 0.0F)) / squared;
        const float first = metal::saturate(middle - half_chord);
        const float last = metal::saturate(middle + half_chord);
        const float2 enter = start + first * edge;
        const float2 leave = start + last * edge;
        const auto crossed = [&] {
            const float4 piece = (first > 0.0F ? arc(a, at + enter) : float4(0.0F)) + triangle(enter, leave) + (last < 1.0F ? arc(at + leave, b) : float4(0.0F));
            const float2 midpoint = at + 0.5F * (enter + leave);
            const float2 chord = (last - first) * edge;
            const float4 average(1.0F, midpoint, metal::length_squared(midpoint) + metal::length_squared(chord) / 12.0F);
            const float4 tilt = float4(0.0F, chord, 2.0F * metal::dot(midpoint, chord)) / 12.0F;
            const auto flux = [&](const float2 shift, const metal::float2x2 bend) {
                const float2 drift = bend * step;
                const float2 motion = shift + bend * origin + 0.5F * (first + last) * drift;
                return average * wedge(motion, chord) + tilt * ((last - first) * wedge(drift, chord));
            };
            return Disc_moments{sum.integral + piece, sum.slope + metal::float2x4(flux(dx, horizontal), flux(dy, vertical)), spread};
        };
        return last > first ? crossed() : Disc_moments{sum.integral + arc(a, b), sum.slope, spread};
    };
    const float reach = 0.5F * (metal::length(turned[0]) + metal::length(turned[1]));
    const float distance = metal::length(at);
    const float extent = metal::determinant(turned);
    const auto normalized = [&](const Disc_moments sum) {
        const float scale = 1.0F / extent;
        const float4 mean = sum.integral * scale;
        const auto rate = [&](const metal::float2x2 bend, const float4 flux) {
            const float4 derivative = (flux - mean * (wedge(bend[0], turned[1]) + wedge(turned[0], bend[1]))) * scale;
            return float4(mean.x > 0.0F && mean.x < 1.0F ? derivative.x : 0.0F, derivative.yz, derivative.w);
        };
        return Disc_moments{float4(metal::saturate(mean.x), mean.yz, mean.w), metal::float2x4(rate(horizontal, sum.slope[0]), rate(vertical, sum.slope[1])), spread};
    };
    const auto cut = [&] {
        const Disc_moments sum = fold(Steps<4>(), none, walked);
        return normalized(sum);
    };
    const auto whole = [&] {
        const float2 rate = 2.0F * (x.value * x.slope + y.value * y.slope) + (x.curvature * x.slope + y.curvature * y.slope) / 6.0F;
        return Disc_moments{float4(1.0F, at, metal::length_squared(at) + spread / 6.0F), metal::float2x4(float4(0.0F, dx, rate.x), float4(0.0F, dy, rate.y)), spread};
    };
    const float2 nearest = 0.5F * extent - metal::abs(float2(wedge(at, turned[0]), wedge(at, turned[1]))) - float2(metal::length(turned[0]), metal::length(turned[1]));
    const auto inside = [&] { return normalized({float4(M_PI_F, 0.0F, 0.0F, 0.5F * M_PI_F), metal::float2x4(0.0F), spread}); };
    return distance >= 1.0F + reach ? none : distance <= 1.0F - reach ? whole() : metal::all(nearest >= 0.0F) ? inside() : cut();
}

static inline auto disc_moments(const float2 at, const float2 dx, const float2 dy) -> Disc_moments { return disc_moments(Dual<2>(at.x, float2(dx.x, dy.x)), Dual<2>(at.y, float2(dx.y, dy.y))); }

static inline auto soft_disc_share(const float softness) -> float {
    constexpr float smoothstep_square = 0.3F;
    return 1.0F - softness * (1.0F - smoothstep_square * softness);
}

static inline auto soft_disc_coverage(const float radius, const float2 offset, const float softness, const float2 footprint) -> float {
    const float width = softness * radius;
    const float resolved = metal::saturate(width / metal::max(footprint.x, footprint.y) - 1.0F);
    const float distance = metal::length(offset);
    const auto hard = [&] {
        const float mean = radius * metal::sqrt(soft_disc_share(softness));
        return mean > 0.0F ? disc_moments(offset / mean, float2(footprint.x / mean, 0.0F), float2(0.0F, footprint.y / mean)).covered().value : 0.0F;
    };
    const float soft = resolved > 0.0F ? 1.0F - metal::smoothstep(radius - width, radius, distance) : 0.0F;
    return resolved < 1.0F ? metal::mix(hard(), soft, resolved) : soft;
}
#endif
