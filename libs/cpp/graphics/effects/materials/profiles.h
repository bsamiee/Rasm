#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/grains.h"

struct Band_profile {
    float radius;

    static auto primitive(const float t, const float lead = 1.0F, const bool twice = false) -> float4 {
        constexpr float4 total(2.0F, 16.0F / 15.0F, 0.0F, 256.0F / 105.0F);
        const float x = t + lead;
        const float s = metal::min(x, 2.0F - x);
        const float q = s * s;
        const float area = s * q * (4.0F / 3.0F - s + q / 5.0F);
        const float4 value =
            twice ? float4(0.5F * q, q * q * (1.0F / 3.0F - s / 5.0F + q / 30.0F), area, 16.0F * q * q * (1.0F / 3.0F + s * (-3.0F / 5.0F + s * (13.0F / 30.0F + s * (s / 56.0F - 1.0F / 7.0F)))))
                  : float4(s, area, q * (2.0F - s) * (2.0F - s), 16.0F * s * q * (4.0F / 3.0F + s * (-3.0F + s * (13.0F / 5.0F + s * (s / 7.0F - 1.0F)))));
        const float4 reflected = value * float4(1.0F, 1.0F, -1.0F, 1.0F);
        return x <= 1.0F ? value : twice ? reflected + (1.0F - s) * total + float4(0.0F, 0.0F, total.y, 0.0F) : total - reflected;
    }

    auto operator()(const float phase, const float2 steps, const bool periodic = true) const -> float4 {
        const float center = periodic ? phase - metal::rint(phase) : phase;
        const float distance = metal::abs(center);
        const float2 width = metal::abs(steps);
        const float wide = metal::max3(width.x, width.y, FLT_EPSILON * radius);
        const float narrow = metal::min(width.x, width.y);
        const float2 reach = 0.5F * float2(wide + narrow, wide - narrow);
        const auto integrated = [&] {
            const bool strip = narrow <= metal::sqrt(FLT_EPSILON) * wide;
            const float edge = radius - distance;
            const float gap = 0.5F - radius;
            const float4 mean = radius * primitive(2.0F, 0.0F);
            const auto integral = [&](const float at) {
                const float mirrored = periodic ? metal::max(at, -at - 2.0F * gap) : at;
                const float periods = periodic ? metal::floor(mirrored + gap) : 0.0F;
                const float side = periodic ? metal::sign(at + gap) : 1.0F;
                const float offset = mirrored - periods;
                const float4 local = radius * primitive(metal::clamp(offset / radius, 0.0F, 2.0F), 0.0F, !strip);
                const float covered = metal::fdim(offset, 2.0F * radius) + periods * (offset + gap + 0.5F * periods);
                return strip ? (local + periods * mean) * float4(side, side, 1.0F, side)
                             : (radius * (local + float4(0.0F, 0.0F, periods * mean.y, 0.0F)) + covered * mean) * float4(1.0F, 1.0F, side, 1.0F);
            };
            const auto difference = [&](const float side) { return integral(edge + side * reach.x) - integral(edge + side * reach.y); };
            const float4 moments = strip ? (integral(edge + 0.5F * wide) - integral(edge - 0.5F * wide)) / wide : (difference(1.0F) + difference(-1.0F)) / (wide * narrow);
            return float4(metal::saturate(moments.xy), center > 0.0F ? -moments.z : moments.z, metal::max(moments.w, 0.0F));
        };
        const auto interior = [&] {
            const float t = center / radius;
            const float q = t * t;
            const float h = 1.0F - q;
            const float2 w = width / radius;
            const float2 w2 = w * w;
            const float m2 = (w2.x + w2.y) / 12.0F;
            const float m4 = metal::dot(w2, w2) / 80.0F + w2.x * w2.y / 24.0F;
            const float m6 = metal::dot(w2 * w2, w2) / 448.0F + 0.1875F * w2.x * w2.y * m2;
            const float slope = q * h * h + (1.0F + q * (15.0F * q - 12.0F)) * m2 + (15.0F * q - 2.0F) * m4 + m6;
            return float4(1.0F, h * h + (6.0F * q - 2.0F) * m2 + m4, -4.0F * t * (h - 3.0F * m2), 16.0F * slope);
        };
        const bool outside = distance - reach.x >= radius && (!periodic || distance + reach.x <= 1.0F - radius);
        return radius <= 0.0F || outside ? float4(0.0F) : distance + reach.x < radius ? interior() : integrated();
    }

    auto isolated(const float distance, const float2 steps) const -> float4 { return (*this)(distance, steps, false); }
};

static inline auto phase_roughness(const float binder, const float inclusion, const float fraction, const float variance) -> float {
    return variance_roughness(metal::mix(roughness_variance(binder), roughness_variance(inclusion), fraction) + variance);
}

static inline auto box_positive(const float z, const float2 steps) -> float3 {
    const float2 widths = metal::abs(steps);
    const float wide = metal::max(widths.x, widths.y);
    const float narrow = metal::min(widths.x, widths.y);
    const float edge = metal::abs(z);
    const float strip = metal::fdim(0.5F * wide, edge);
    const float cap = metal::max((0.5F * wide - edge) + 0.5F * narrow, 0.0F);
    const float variance = narrow * narrow / 12.0F;
    const float3 full(1.0F, z, z * z + wide * wide / 12.0F + variance);
    const float3 tail = cap < narrow ? (0.5F * (cap / wide) * (cap / narrow)) * float3(1.0F, cap / 3.0F, cap * cap / 6.0F)
                                     : safe_div(float3(strip, 0.5F * (strip * strip + variance), strip * (strip * strip / 3.0F + variance)), float3(wide));
    return z >= 0.0F ? full + float3(-1.0F, 1.0F, -1.0F) * tail : tail;
}

struct Disc_moments {
    float area;
    float2 first;
    float2 squares;

    auto operator+(const Disc_moments other) const -> Disc_moments { return {area + other.area, first + other.first, squares + other.squares}; }

    auto operator*(const float weight) const -> Disc_moments { return {area * weight, first * weight, squares * weight}; }

    auto radial_second() const -> float { return squares.x + squares.y; }
};

static inline auto disc_moments(const float2 point, const float2 dx, const float2 dy, const float radius) -> Disc_moments {
#pragma METAL fp math_mode(safe)

    struct Path {
        float2 pivot;
        float2 end;
        Disc_moments moments;
        bool open;
    };

    const float2 p = point / radius;
    const float2 x = dx / radius;
    const float2 scaled = dy / radius;
    const float orientation = wedge(x, scaled);
    const float2 y = metal::copysign(1.0F, orientation) * scaled;
    const metal::float2x2 basis(x, y);
    const float2 right = 0.5F * (x + y);
    const float2 left = 0.5F * (y - x);
    const float2 sides(metal::length(x), metal::length(y));
    const float det = metal::abs(orientation);
    const float density = det > FLT_EPSILON * FLT_EPSILON * metal::max(sides.x, sides.y) ? 1.0F / det : 0.0F;
    const float furthest =
        metal::length_squared(p) + metal::max(metal::length_squared(right) + 2.0F * metal::abs(metal::dot(p, right)), metal::length_squared(left) + 2.0F * metal::abs(metal::dot(p, left)));
    const bool apart = metal::length(p) - 0.5F * (sides.x + sides.y) >= 1.0F;
    const bool centered = metal::all(metal::abs(float2(wedge(x, p), wedge(p, y))) <= 0.5F * det);
    const auto triangle = [&](const float2 pivot, const float2 a, const float2 b) -> Disc_moments {
        const float2 origin = p + basis * pivot;
        const float2 start = p + basis * a;
        const float2 end = p + basis * b;
        const float2 sum = origin + start + end;
        const float twice = wedge(a - pivot, b - pivot);
        return {0.5F * twice, (twice / 6.0F) * sum, (twice / 24.0F) * (origin * origin + start * start + end * end + sum * sum)};
    };
    const auto cap = [&](const float2 from, const float2 to) {
        const float2 origin = p + basis * from;
        const float2 chord = basis * (to - from);
        const float span = metal::length(chord);
        const auto bulge = [&]() -> Disc_moments {
            const float2 normal = float2(chord.y, -chord.x) / span;
            const float sine = 0.5F * span;
            const float facing = metal::dot(origin, normal);
            const float cosine = centered ? facing : metal::abs(facing);
            const float cube = sine * sine * sine;
            const float area = circular_segment(metal::precise::atan2(sine, cosine), sine * cosine);
            return {area, (2.0F / 3.0F * cube) * normal, 0.25F * area + (cube * cosine) * (2.0F / 3.0F * normal * normal - 1.0F / 6.0F)};
        };
        return span > 0.0F && density > 0.0F ? bulge() * density : Disc_moments{};
    };
    const auto edge = [&](const uint index, const Path held) {
        const bool rising = (index & 1U) != 0U;
        const float2 step = (1.0F - float(index & 2U)) * float2(!rising, rising);
        const float2 midpoint = 0.5F * float2(step.y, -step.x);
        const float2 along = basis * step;
        const float2 origin = p + basis * midpoint;
        const float inverse = safe_div(1.0F, metal::length(along));
        const float2 direction = along * inverse;
        const float distance = wedge(origin, direction);
        const float center = -metal::dot(origin, direction);
        const float chord = metal::sqrt(metal::max(metal::fma(-distance, distance, 1.0F), 0.0F));
        const float inset = distance * distance / (1.0F + chord);
        const float2 roots = metal::abs(center) > 0.5F ? (center + float2(-1.0F, 1.0F)) + float2(inset, -inset) : center + float2(-chord, chord);
        const float2 t = metal::clamp(inverse * roots, -0.5F, 0.5F);
        const auto crossed = [&] {
            const float2 start = midpoint + t.x * step;
            const float2 end = midpoint + t.y * step;
            const float2 pivot = held.open ? held.pivot : start;
            const float2 last = held.open ? held.end : start;
            return Path{pivot, end, held.moments + triangle(pivot, last, start) + triangle(pivot, start, end) + cap(last, start), true};
        };
        return t.x < t.y ? crossed() : held;
    };
    const auto clipped = [&] {
        const Path path = fold(0U, 4U, 1U, Path{}, edge);
        return path.open ? path.moments + cap(path.end, path.pivot) : Disc_moments{1.0F, float2(0.0F), float2(0.25F)} * (M_PI_F * density * float(centered));
    };
    const Disc_moments inside{1.0F, p, p * p + (x * x + y * y) / 12.0F};
    const Disc_moments found = furthest <= 1.0F ? inside : apart ? Disc_moments{} : clipped();
    const float covered = metal::saturate(found.area);
    const Disc_moments held{covered, found.first * radius, metal::max(found.squares, 0.0F)};
    const float second = held.radial_second();
    return {held.area, held.first, (radius * radius * safe_div(metal::min(covered, second), second)) * held.squares};
}

#endif
