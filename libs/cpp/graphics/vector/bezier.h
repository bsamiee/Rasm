#pragma once

#ifdef __METAL_VERSION__

#include <metal_stdlib>

#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto determinant(const float2 a, const float2 b) -> float {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float product = a.y * b.x;
    return metal::fma(a.x, b.y, -product) + metal::fma(-a.y, b.x, product);
}

struct Quadratic_equation {
    float quadratic;
    float half_linear;
    float constant_term;
};

static inline auto quadratic_roots(const Quadratic_equation equation, const float discriminant) -> float2 {
#pragma METAL fp math_mode(safe)
    const float q = -equation.half_linear - metal::copysign(metal::precise::sqrt(metal::max(discriminant, 0.0F)), equation.half_linear);
    const float root = q / equation.quadratic;
    const float conjugate = discriminant > 0.0F && q != 0.0F ? equation.constant_term / q : root;
    return metal::copysign(1.0F, equation.half_linear) > 0.0F ? float2(root, conjugate) : float2(conjugate, root);
}

// --- [TYPES] ---------------------------------------------------------------------------

template <typename T>
struct Quadratic_sample {
    T position;
    T tangent;
};

struct Quadratic_nearest {
    float2 offset;
    float parameter;
};

struct Quadratic_arc {
    float2 start;
    float2 control;
    float2 end;

    template <typename T>
    static auto sampled(const T t, const T start, const T control, const T end, const T origin = T(0.0F)) -> Quadratic_sample<T> {
#pragma METAL fp math_mode(safe)
        const T first = control - start;
        const T last = end - control;
        const auto near_start = t <= 0.5F;
        const T delta = metal::select(t - 1.0F, t, near_start);
        const T direction = metal::select(last, first, near_start);
        const T tangent = metal::fma(last - first, delta, direction);
        return {metal::fma(direction + tangent, delta, metal::select(end, start, near_start) - origin), tangent};
    }

    static auto parameters(const float4 first, const float4 middle, const float4 last, const float4 target) -> float4 {
#pragma METAL fp math_mode(safe)
        const float4 travel = target - first;
        const float4 rise = middle - first;
        const float4 heading = metal::sign(last - first);
        const float4 reach = rise + heading * metal::precise::sqrt(metal::max(rise * rise + ((last - middle) - rise) * travel, 0.0F));
        const float4 inner = travel / metal::select(reach, float4(1.0F), reach == 0.0F);
        const float4 ended = metal::select(metal::saturate(inner), float4(1.0F), heading * (target - last) >= 0.0F);
        return metal::select(metal::select(ended, float4(0.0F), heading * travel <= 0.0F), float4(target > first), heading == 0.0F);
    }

    auto parameters(const uint axis, const float4 target) const -> float4 { return parameters(float4(start[axis]), float4(control[axis]), float4(end[axis]), target); }

    auto at(const float t) const -> float2 { return sampled(float2(t), start, control, end).position; }

    auto velocity(const float t) const -> float2 { return 2.0F * sampled(float2(t), start, control, end).tangent; }

    auto between(const float2 range) const -> Quadratic_arc { return {at(range.x), metal::mix(metal::mix(start, control, range.x), metal::mix(control, end, range.x), range.y), at(range.y)}; }

    auto winding(const float2 point) const -> int {
#pragma METAL fp math_mode(safe)
        const float2 from = start - point;
        const float2 to = end - point;
        const float2 first = control - start;
        const float2 last = end - control;
        const bool3 above(from.y > 0.0F, control.y - point.y > 0.0F, to.y > 0.0F);
        const bool2 crossed(metal::any(above.xy && !above.yz), metal::any(!above.xy && above.yz));
        const auto chord = [&] {
            const int step = int(above.x) - int(above.z);
            return float(step) * determinant(from, to) < 0.0F ? step : 0;
        };
        const auto curved = [&] {
            const float bend = last.y - first.y;
            const float discriminant = determinant(float2(first.y, bend), float2(from.y, first.y));
            const float2 t = bend == 0.0F ? float2(-0.5F * (from.y / first.y)) : quadratic_roots({bend, first.y, from.y}, discriminant);
            const bool2 right = sampled(metal::saturate(t), float2(start.x), float2(control.x), float2(end.x), float2(point.x)).position > 0.0F && crossed;
            return discriminant >= 0.0F ? int(right.x) - int(right.y) : 0;
        };
        return metal::any(crossed) ? (determinant(first, last) == 0.0F ? chord() : curved()) : 0;
    }

    [[gnu::always_inline]] auto closest(const float2 point) const -> Quadratic_nearest {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        constexpr float rounding = 4.0F * FLT_EPSILON;
        const float2 from = start - point;
        const float2 first = control - start;
        const float2 bend = (end - control) - first;
        const float2 chord = end - start;
        const float squared = metal::length_squared(bend);
        const float length = metal::length_squared(chord);
        const auto sample = [&](const float t) { return sampled(float2(t), start, control, end, point); };
        const auto curved = [&] {
            const auto slope = [&](const float t) {
                const auto held = sample(t);
                return metal::dot(held.position, held.tangent);
            };
            const auto nearer = [&](const float2 held, const float t) {
                const float distance = metal::length_squared(sample(t).position);
                return distance < held.y ? float2(t, distance) : held;
            };
            const float mixed = metal::dot(first, bend);
            const float constant_term = (2.0F * metal::length_squared(first) + metal::dot(from, bend)) / 3.0F;
            const float3 coefficients = float3(squared, mixed, constant_term) / metal::max3(squared, metal::abs(mixed), metal::abs(constant_term));
            const float discriminant = determinant(coefficients.yx, coefficients.zy);
            const auto inflections = [&] {
                const float2 roots = metal::saturate(quadratic_roots({coefficients.x, coefficients.y, coefficients.z}, discriminant));
                return float2(metal::min(roots.x, roots.y), metal::max(roots.x, roots.y));
            };
            const float2 turns = discriminant > 0.0F && coefficients.x > 0.0F ? inflections() : float2(0.0F);
            const auto minimum = [&](const float2 held, const float2 range) {
                const auto stepped = [&](const uint, const float4 root) {
                    const float t = root.z;
                    const auto place = sample(t);
                    const float value = metal::dot(place.position, place.tangent);
                    const float rate = metal::fma(2.0F, metal::length_squared(place.tangent), metal::dot(place.position, bend));
                    const float2 span = value < 0.0F ? float2(t, root.y) : float2(root.x, t);
                    const float newton = t - value / rate;
                    const float next = newton >= span.x && newton <= span.y ? newton : 0.5F * (span.x + span.y);
                    return float4(span, next, metal::abs(next - t));
                };
                const auto solved = [&] {
                    constexpr float settled = 0x1p-20F;
                    const float4 begun(range, 0.5F * (range.x + range.y), 1.0F);
                    return nearer(held, fold(Steps<12U>(), begun, stepped, [](const float4 root) { return root.w > settled; }).z);
                };
                return range.x < range.y && slope(range.x) < 0.0F && slope(range.y) > 0.0F ? solved() : held;
            };
            const float2 ends = nearer(float2(0.0F, metal::length_squared(from)), 1.0F);
            const float2 candidates = turns.x < turns.y ? nearer(nearer(ends, turns.x), turns.y) : ends;
            return minimum(minimum(candidates, float2(0.0F, turns.x)), float2(turns.y, 1.0F)).x;
        };
        const float parameter = squared > rounding * rounding * length ? curved() : length > 0.0F ? metal::saturate(-metal::dot(from, chord) / length) : 0.0F;
        return {sample(parameter).position, parameter};
    }

    template <uint Most, typename Arc>
    [[gnu::always_inline]] static auto signed_distance(const Steps<Most> steps, const float2 point, const float reach, const Arc arc_at) -> float {
        struct Nearest {
            float squared;
            int winding;
        };

        const auto nearest = fold(steps, Nearest{reach * reach, 0}, [&](const uint index, const Nearest held) __attribute__((always_inline)) {
            const Quadratic_arc arc = arc_at(index);
            const float2 low = metal::min3(arc.start, arc.control, arc.end) - point;
            const float2 high = metal::max3(arc.start, arc.control, arc.end) - point;
            const bool crossed = high.x > 0.0F && low.y <= 0.0F && high.y > 0.0F;
            const bool within = metal::length_squared(metal::max(metal::max(low, -high), 0.0F)) < held.squared;
            return Nearest{within ? metal::min(held.squared, metal::length_squared(arc.closest(point).offset)) : held.squared, held.winding + (crossed ? arc.winding(point) : 0)};
        });
        return metal::copysign(metal::sqrt(nearest.squared), nearest.winding == 0 ? 1.0F : -1.0F);
    }
};

#endif
