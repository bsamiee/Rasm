#pragma once

#ifdef __METAL_VERSION__
#include "dual.h"
#include "fields.h"
#include "primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Disc_moments {
    metal::float2x2 pixel;
    float2 first;
    float2 rate;
    float area;
    float second;

    auto operator+(const Disc_moments b) const -> Disc_moments { return {pixel, first + b.first, rate + b.rate, area + b.area, second + b.second}; }

    auto across(const float2 slope) const -> float2 { return slope * pixel; }

    auto spread() const -> float { return 0.5F * (metal::length_squared(pixel[0]) + metal::length_squared(pixel[1])); }

    auto covered() const -> Dual<2> { return {area, across(rate), metal::float2x2(0.0F), area * (1.0F - area)}; }

    auto bowl() const -> Dual<2> { return {area - second, across(-2.0F * first), metal::float2x2(0.0F), 0.0F, 4.0F * metal::max(second - metal::length_squared(first), 0.0F) * spread()}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto disc_moments(const float2 at, const float2 dx, const float2 dy) -> Disc_moments {
    constexpr float thinnest = 0x1p-6F;
    const metal::float2x2 pixel(dx, dy);
    const float handed = metal::copysign(1.0F, metal::determinant(pixel));
    const bool wide = metal::length_squared(dx) >= metal::length_squared(dy);
    const float2 longer = wide ? dx : dy;
    const float thin = thinnest * metal::length_squared(longer) - metal::abs(metal::determinant(pixel));
    const float2 pad = metal::max(thin, 0.0F) / metal::max(metal::length_squared(longer), FLT_MIN) * (wide ? handed : -handed) * float2(-longer.y, longer.x);
    const metal::float2x2 sides(dx + (wide ? float2(0.0F) : pad), dy + (wide ? pad : float2(0.0F)));
    const metal::float2x2 turned = handed > 0.0F ? sides : metal::float2x2(sides[1], sides[0]);
    const Disc_moments none{pixel, float2(0.0F), float2(0.0F), 0.0F, 0.0F};
    const auto corner = [&](const uint index) { return turned * (float2(((index + 1U) >> 1U) & 1U, (index >> 1U) & 1U) - 0.5F); };
    const auto triangle = [&](const float2 u, const float2 v) {
        const float doubled = wedge(u, v);
        const float2 offset = doubled * (u + v) / 6.0F;
        const float area = 0.5F * doubled;
        return Disc_moments{
            pixel, at * area + offset, float2(0.0F), area, metal::length_squared(at) * area + 2.0F * metal::dot(at, offset) + doubled * (metal::dot(u, u + v) + metal::length_squared(v)) / 12.0F
        };
    };
    const auto arc = [&](const float2 a, const float2 b) {
        constexpr float narrow = 0.25F;
        const float2 from = safe_normalize(a);
        const float2 to = safe_normalize(b);
        const float2 normal(to.y - from.y, from.x - to.x);
        const float angle = metal::precise::atan2(wedge(from, to), metal::dot(from, to));
        const float squared = angle * angle;
        const float sine = metal::sin(angle);
        const float2 segment = metal::abs(angle) < narrow ? angle * squared * (float2(1.0F / 12.0F) - squared / float2(240.0F, 80.0F))
                                                          : float2(0.5F * (angle - sine), 0.25F * angle - sine * (2.0F + metal::cos(angle)) / 12.0F);
        return triangle(from - at, to - at) + Disc_moments{pixel, normal * metal::length_squared(normal) / 12.0F, -normal, segment.x, segment.y};
    };
    const auto walked = [&](const uint index, const Disc_moments sum) {
        const float2 start = corner(index);
        const float2 edge = corner(index + 1U) - start;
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
        const auto crossed = [&] { return (first > 0.0F ? arc(a, at + enter) : none) + triangle(enter, leave) + (last < 1.0F ? arc(at + leave, b) : none); };
        return sum + (last > first ? crossed() : arc(a, b));
    };
    const float reach = 0.5F * (metal::length(turned[0]) + metal::length(turned[1]));
    const float distance = metal::length(at);
    const auto cut = [&] {
        const Disc_moments sum = fold(Steps<4>(), none, walked);
        const float scale = 1.0F / metal::determinant(turned);
        return Disc_moments{pixel, sum.first * scale, sum.rate * scale, metal::saturate(sum.area * scale), sum.second * scale};
    };
    const auto whole = [&] { return Disc_moments{pixel, at, float2(0.0F), 1.0F, distance * distance + (metal::length_squared(dx) + metal::length_squared(dy)) / 12.0F}; };
    const float extent = metal::determinant(turned);
    const float2 nearest = 0.5F * extent - metal::abs(float2(wedge(at, turned[0]), wedge(at, turned[1]))) - float2(metal::length(turned[0]), metal::length(turned[1]));
    const auto inside = [&] { return Disc_moments{pixel, float2(0.0F), float2(0.0F), M_PI_F / extent, 0.5F * M_PI_F / extent}; };
    return distance >= 1.0F + reach ? none : distance <= 1.0F - reach ? whole() : metal::all(nearest >= 0.0F) ? inside() : cut();
}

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
        return mean > 0.0F ? disc_moments(offset / mean, float2(footprint.x / mean, 0.0F), float2(0.0F, footprint.y / mean)).area : 0.0F;
    };
    const float soft = resolved > 0.0F ? 1.0F - metal::smoothstep(radius - width, radius, distance) : 0.0F;
    return resolved < 1.0F ? metal::mix(hard(), soft, resolved) : soft;
}
#endif
