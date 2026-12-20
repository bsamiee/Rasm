#pragma once

#ifdef __METAL_VERSION__

#include <metal_stdlib>

#include "graphics/shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Quadratic_hit {
    float2 offset;
    float2 tangent;
    float parameter;
    int winding_step;
    bool linear;

    auto endpoint() const -> bool { return parameter <= 0.0F || parameter >= 1.0F; }
};

struct Quadratic_sample {
    float2 offset;
    float2 tangent;
};

struct Quadratic_curve {
    float2 start;
    float2 control;
    float2 end;
    float2 first;
    float2 last;

    auto bend() const -> float2 { return last - first; }
};

struct Quadratic_crossings {
    float2 positions;
    float divisor;

    auto winding() const -> int { return int(positions.x > 0.0F) - int(positions.y > 0.0F); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto determinant(const float2 a, const float2 b) -> float {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float product = a.y * b.x;
    return metal::fma(a.x, b.y, -product) + metal::fma(-a.y, b.x, product);
}

static inline auto quadratic_roots(const float quadratic, const float half_linear, const float constant_term, const float discriminant) -> float2 {
#pragma METAL fp math_mode(safe)
    const float q = -half_linear - metal::copysign(metal::precise::sqrt(metal::max(discriminant, 0.0F)), half_linear);
    const float root = q / quadratic;
    const float conjugate = discriminant > 0.0F && q != 0.0F ? constant_term / q : root;
    return metal::copysign(1.0F, half_linear) > 0.0F ? float2(root, conjugate) : float2(conjugate, root);
}

static inline auto sample_quadratic(const float2 t, const float2 start, const float2 end, const float2 first, const float2 last) -> Quadratic_sample {
#pragma METAL fp math_mode(safe)
    const bool2 near_start = t <= 0.5F;
    const float2 delta = metal::select(t - 1.0F, t, near_start);
    const float2 endpoint = metal::select(end, start, near_start);
    const float2 direction = metal::select(last, first, near_start);
    const float2 tangent = metal::fma(last - first, delta, direction);
    return {metal::fma(direction + tangent, delta, endpoint), tangent};
}

static inline auto quadratic_ray(const Quadratic_curve curve) -> Quadratic_crossings {
#pragma METAL fp math_mode(safe)
    const bool first_above = curve.start.y > 0.0F;
    const bool control_above = curve.control.y > 0.0F;
    const bool last_above = curve.end.y > 0.0F;
    const bool2 directions((first_above && !control_above) || (control_above && !last_above), (!first_above && control_above) || (!control_above && last_above));
    const float2 missing(-INFINITY);
    const auto crossings = [&] {
        const auto chord = [&] {
            const float direction = first_above ? -1.0F : 1.0F;
            const float numerator = direction * determinant(curve.start, curve.end);
            const bool2 active(first_above && !last_above, !first_above && last_above);
            return Quadratic_crossings{metal::select(missing, float2(numerator), active), first_above != last_above ? metal::abs(curve.end.y - curve.start.y) : 1.0F};
        };
        const auto curved = [&] {
            const float bend = curve.bend().y;
            const float discriminant = determinant(float2(curve.first.y, bend), float2(curve.start.y, curve.first.y));
            const float2 parameters = bend == 0.0F ? float2(-0.5F * (curve.start.y / curve.first.y)) : quadratic_roots(bend, curve.first.y, curve.start.y, discriminant);
            const auto at = sample_quadratic(metal::saturate(parameters), float2(curve.start.x), float2(curve.end.x), float2(curve.first.x), float2(curve.last.x));
            return Quadratic_crossings{discriminant >= 0.0F ? metal::select(missing, at.offset, directions) : missing, 1.0F};
        };
        return determinant(curve.first, curve.last) == 0.0F ? chord() : curved();
    };
    return metal::any(directions) ? crossings() : Quadratic_crossings{missing, 1.0F};
}

[[gnu::always_inline]] static inline auto quadratic_closest(const Quadratic_curve curve) -> Quadratic_hit {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float2 bend = curve.bend();
    const float squared = metal::length_squared(bend);
    const float mixed = metal::dot(curve.first, bend);
    const auto sample = [&](const float t) { return sample_quadratic(float2(t), curve.start, curve.end, curve.first, curve.last); };
    const auto linear = [&] {
        const float turn = squared > 0.0F ? -mixed / squared : 0.0F;
        const bool reverses = turn > 0.0F && turn < 1.0F;
        const float2 apex = reverses ? sample(turn).offset : float2(0.0F);
        const bool starts_farther = reverses && metal::length_squared(curve.start - apex) >= metal::length_squared(curve.end - apex);
        const float2 start = reverses && !starts_farther ? apex : curve.start;
        const float2 end = reverses && starts_farther ? apex : curve.end;
        const float2 tangent = end - start;
        const float length = metal::length_squared(tangent);
        const float t = length > 0.0F ? -metal::dot(start, tangent) / length : 0.0F;
        const bool first = t <= 0.5F;
        const float shift = first ? metal::max(t, 0.0F) : metal::clamp(-metal::dot(end, tangent) / length, -0.5F, 0.0F);
        const float2 offset = metal::fma(tangent, float2(shift), first ? start : end);
        const float2 overlap = starts_farther ? curve.end : curve.start;
        const float2 outer = starts_farther ? curve.start : curve.end;
        const bool retraced = reverses && metal::dot(offset - overlap, overlap - outer) >= 0.0F;
        return Quadratic_hit{offset, tangent, first ? shift : 1.0F + shift, int(length > 0.0F && !retraced), true};
    };
    const auto curved = [&] {
        const auto distance = [&](const float t) { return float2(t, metal::length_squared(sample(t).offset)); };
        const auto nearer = [](const float2 a, const float2 b) { return a.y <= b.y ? a : b; };
        const float constant_term = (2.0F * metal::length_squared(curve.first) + metal::dot(curve.start, bend)) / 3.0F;
        const float scale = metal::max3(squared, metal::abs(mixed), metal::abs(constant_term));
        const float3 coefficients = float3(squared, mixed, constant_term) / scale;
        const float discriminant = determinant(float2(coefficients.y, coefficients.x), float2(coefficients.z, coefficients.y));
        const auto split = [&] {
            const float2 roots = metal::saturate(quadratic_roots(coefficients.x, coefficients.y, coefficients.z, discriminant));
            return float2(metal::min(roots.x, roots.y), metal::max(roots.x, roots.y));
        };
        const float2 turns = discriminant > 0.0F && coefficients.x > 0.0F ? split() : float2(0.0F);
        const auto slope = [&](const float t) {
            const auto at = sample(t);
            return metal::dot(at.offset, at.tangent);
        };
        const auto minimum = [&](const float2 range, const float2 held) {
            const auto solve = [&] {
                const uint2 span = as_type<uint2>(metal::select(float2(0.0F), range, range > 0.0F));
                const float center = metal::mix(range.x, range.y, 0.5F);
                const auto at = sample(center);
                const float rate = metal::fma(2.0F, metal::length_squared(at.tangent), metal::dot(at.offset, bend));
                const float guess = rate > 0.0F ? metal::clamp(center - metal::dot(at.offset, at.tangent) / rate, range.x, range.y) : center;
                const uint pivot = as_type<uint>(guess > 0.0F ? guess : 0.0F);
                const float trial = slope(guess);
                const uint2 bracket = trial < 0.0F ? uint2(pivot, span.y) : uint2(span.x, pivot);
                const uint root = trial == 0.0F ? pivot : partition_point(bracket.x, bracket.y, [&](const uint t) { return slope(as_type<float>(t)) < 0.0F; });
                return nearer(held, nearer(distance(as_type<float>(metal::max(bracket.x, root - uint(root > 0U)))), distance(as_type<float>(root))));
            };
            return range.x < range.y && slope(range.x) < 0.0F && slope(range.y) > 0.0F ? solve() : held;
        };
        const float2 endpoints = nearer(float2(0.0F, metal::length_squared(curve.start)), float2(1.0F, metal::length_squared(curve.end)));
        const float2 candidates = turns.x < turns.y ? nearer(endpoints, nearer(distance(turns.x), distance(turns.y))) : endpoints;
        const float parameter = minimum(float2(turns.y, 1.0F), minimum(float2(0.0F, turns.x), candidates)).x;
        const auto closest = sample(parameter);
        return Quadratic_hit{closest.offset, closest.tangent, parameter, 1, false};
    };
    return determinant(curve.first, curve.last) == 0.0F || squared == 0.0F ? linear() : curved();
}

static inline auto sq_bezier_winding(const metal::float3x2 curve, const float2 point) -> int {
    return quadratic_ray(Quadratic_curve{curve[0] - point, curve[1] - point, curve[2] - point, curve[1] - curve[0], curve[2] - curve[1]}).winding();
}

[[gnu::always_inline]] static inline auto quadratic_closest(const metal::float3x2 curve, const float2 point) -> Quadratic_hit {
    return quadratic_closest(Quadratic_curve{curve[0] - point, curve[1] - point, curve[2] - point, curve[1] - curve[0], curve[2] - curve[1]});
}

[[gnu::always_inline]] static inline auto sq_bezier_distance_sq(const metal::float3x2 curve, const float2 point) -> float { return metal::length_squared(quadratic_closest(curve, point).offset); }

#endif
