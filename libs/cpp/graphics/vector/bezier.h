#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "../shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto sq_bezier_winding(const metal::float3x2 curve, const float2 pos) -> int {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const uint3 above = uint3(float3(curve[0].y, curve[1].y, curve[2].y) > pos.y) << uint3(1U, 2U, 3U);
    const uint code = (0x2E74U >> (above.x | above.y | above.z)) & 3U;
    const auto crossings = [=] {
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

[[gnu::always_inline]] static inline auto sq_bezier_distance_sq(const metal::float3x2 curve, const float2 pos) -> float {
#pragma METAL fp math_mode(safe)
    const float2 a = curve[1] - curve[0];
    const float2 b = (curve[2] - curve[1]) - a;
    const float2 d = curve[0] - pos;
    const float kk = metal::dot(b, b);
    const auto curved = [=]() __attribute__((always_inline)) {
        const float inv_kk = 1.0F / kk;
        const float kx = inv_kk * metal::dot(a, b);
        const float ky = inv_kk * (2.0F * metal::dot(a, a) + metal::dot(d, b)) * (1.0F / 3.0F);
        const float kz = inv_kk * metal::dot(d, a);
        const float p = metal::fma(-kx, kx, ky);
        const float q = metal::fma(-kx, ky + 2.0F * p, kz);
        const float h = metal::fma(4.0F * p, p * p, q * q);
        const auto gap = [=](const float root) __attribute__((always_inline)) {
            const float t = metal::saturate(root - kx);
            const float2 half_slope = metal::fma(b, float2(t), a);
            const float2 point = metal::fma(a + half_slope, float2(t), d);
            const float derivative = 2.0F * metal::length_squared(half_slope) + metal::dot(point, b);
            const float step = derivative > 0.0F ? metal::dot(point, half_slope) / derivative : 0.0F;
            const float refined = metal::saturate(t - step);
            const float2 improved = metal::fma(metal::fma(b, float2(refined), 2.0F * a), float2(refined), d);
            return metal::min(metal::length_squared(point), metal::length_squared(improved));
        };
        const auto single = [=]() __attribute__((always_inline)) {
            const float cube = -0.5F * (q + metal::copysign(metal::precise::sqrt(h), q));
            const float root = metal::copysign(metal::precise::powr(metal::abs(cube), 1.0F / 3.0F), cube);
            return gap(root == 0.0F ? 0.0F : root - p / root);
        };
        const auto triple = [=]() __attribute__((always_inline)) {
            const float z = metal::precise::sqrt(-p);
            const float angle = metal::acos(metal::clamp(q / (p * z * 2.0F), -1.0F, 1.0F)) / 3.0F;
            const float2 turn = bearing(angle);
            return metal::min(gap(2.0F * turn.x * z), gap((-1.732050808F * turn.y - turn.x) * z));
        };
        return metal::min3(metal::length_squared(d), metal::distance_squared(curve[2], pos), h >= 0.0F ? single() : triple());
    };
    const float chord_sq = metal::distance_squared(curve[2], curve[0]);
    return kk <= chord_sq * (4.0F / (32767.0F * 32767.0F)) ? metal::length_squared(segment_offset(pos, curve[0], curve[2])) : curved();
}

#endif
