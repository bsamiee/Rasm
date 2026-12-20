#pragma once

#ifdef __METAL_VERSION__

#include <metal_stdlib>

#include "graphics/shading/primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Quadratic_hit {
    float2 offset;
    float2 tangent;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto sq_bezier_winding(const metal::float3x2 curve, const float2 pos) -> int {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const uint3 above = uint3(float3(curve[0].y, curve[1].y, curve[2].y) > pos.y) << uint3(1U, 2U, 3U);
    const uint code = (0x2E74U >> (above.x | above.y | above.z)) & 3U;
    const auto crossings = [&] {
        const float2 b = curve[0] - curve[1];
        const float2 a = curve[2] - curve[1] + b;
        const float2 c = curve[0] - pos;
        const auto roots = [&] {
            const float disc = metal::max(metal::fma(-a.y, c.y, b.y * b.y), 0.0F);
            const float q = b.y + metal::copysign(metal::precise::sqrt(disc), b.y);
            const float stable = q / a.y;
            const float2 pair = float2(disc == 0.0F || q == 0.0F ? stable : c.y / q, stable);
            return metal::copysign(1.0F, b.y) < 0.0F ? pair.yx : pair;
        };
        const float2 t = a.y == 0.0F ? float2(c.y / (2.0F * b.y)) : roots();
        const float2 offset = metal::fma(metal::fma(float2(a.x), t, float2(-2.0F * b.x)), t, float2(c.x));
        const uint2 crossed = (uint2(code) >> uint2(0U, 1U)) & uint2(offset > 0.0F);
        return int(crossed.x) - int(crossed.y);
    };
    return code != 0U ? crossings() : 0;
}

[[gnu::always_inline]] static inline auto quadratic_closest(const metal::float3x2 curve, const float2 point) -> Quadratic_hit {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float2 start = curve[0] - point;
    const float2 end = curve[2] - point;
    const float2 a = curve[1] - curve[0];
    const float2 b = (curve[2] - curve[1]) - a;
    const auto sample = [&](const float t) {
        const float2 advance = metal::fma(b, t, a);
        return Quadratic_hit{metal::fma(a + advance, t, start), advance};
    };
    const auto nearer = [](const Quadratic_hit first, const Quadratic_hit second) {
        return metal::length_squared(first.offset) <= metal::length_squared(second.offset) ? first : second;
    };
    const float bend = metal::length_squared(b);
    const float mixed = metal::dot(a, b);
    const auto linear = [&] {
        const auto segment = [](const float2 first, const float2 last) {
            const float2 along = last - first;
            const float length = metal::length_squared(along);
            const float fraction = length > 0.0F ? metal::saturate(-metal::dot(first, along) / length) : 0.0F;
            return Quadratic_hit{metal::fma(along, fraction, first), along};
        };
        const float turn = bend > 0.0F ? -mixed / bend : 0.0F;
        const auto reversed = [&] {
            const float2 apex = sample(turn).offset;
            return nearer(segment(start, apex), segment(apex, end));
        };
        return turn > 0.0F && turn < 1.0F ? reversed() : segment(start, end);
    };
    const auto curved = [&] {
        const float speed = metal::length_squared(a);
        const float constant_term = (2.0F * speed + metal::dot(start, b)) / 3.0F;
        const float scale = metal::max3(bend, metal::abs(mixed), metal::abs(constant_term));
        const float3 coefficients = float3(bend, mixed, constant_term) / scale;
        const float disc = metal::fma(-coefficients.x, coefficients.z, coefficients.y * coefficients.y);
        const float q = -coefficients.y - metal::copysign(metal::precise::sqrt(metal::max(disc, 0.0F)), coefficients.y);
        const auto critical = [&] {
            const float2 roots = metal::saturate(q == 0.0F ? float2(0.0F) : float2(q / coefficients.x, coefficients.z / q));
            return float2(metal::min(roots.x, roots.y), metal::max(roots.x, roots.y));
        };
        const float2 turns = disc > 0.0F && coefficients.x > 0.0F ? critical() : float2(0.0F, 1.0F);
        const auto slope = [&](const float t) {
            const auto hit = sample(t);
            return metal::dot(hit.offset, hit.tangent);
        };
        const auto minimum = [&](const float2 range, const Quadratic_hit held) {
            const auto solve = [&] {
                const float2 root = fold(0U, uint(FLT_MANT_DIG), 1U, range,
                    [&](const uint, const float2 bracket) {
                        const float middle = metal::mix(bracket.x, bracket.y, 0.5F);
                        const float value = slope(middle);
                        return value == 0.0F ? float2(middle) : value < 0.0F ? float2(middle, bracket.y) : float2(bracket.x, middle);
                    },
                    [](const float2 bracket) { return bracket.x < bracket.y; });
                return nearer(held, sample(metal::mix(root.x, root.y, 0.5F)));
            };
            return range.x < range.y && slope(range.x) <= 0.0F && slope(range.y) >= 0.0F ? solve() : held;
        };
        const Quadratic_hit endpoints = nearer(Quadratic_hit{start, a}, Quadratic_hit{end, a + b});
        return minimum(float2(turns.y, 1.0F), minimum(turns, minimum(float2(0.0F, turns.x), endpoints)));
    };
    return a.x * b.y == a.y * b.x || bend == 0.0F ? linear() : curved();
}

[[gnu::always_inline]] static inline auto sq_bezier_distance_sq(const metal::float3x2 curve, const float2 point) -> float {
    return metal::length_squared(quadratic_closest(curve, point).offset);
}

#endif
