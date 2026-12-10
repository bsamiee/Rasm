#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant float math_tau = 2.0F * M_PI_F;
constexpr constant float math_golden_angle = 2.39996323F;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename T>
inline auto safe_div(const T numerator, const T denominator, const T fallback = T(0)) -> T {
    return metal::select(fallback, numerator / denominator, metal::abs(denominator) > FLT_MIN);
}

template <typename T>
inline auto safe_normalize(const T vector) -> T {
    const float len_sq = metal::length_squared(vector);
    return metal::select(T(0), vector * metal::rsqrt(len_sq), T(len_sq) > FLT_MIN);
}

inline auto sq_bezier_winding(const metal::float3x2 curve, const float2 pos) -> int {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const metal::float3x2 local = curve - metal::float3x2(pos, pos, pos);
    const uint3 above = uint3(float3(local[0].y, local[1].y, local[2].y) > 0.0F) << uint3(1U, 2U, 3U);
    const uint code = (0x2E74U >> (above.x | above.y | above.z)) & 3U;
    const auto crossings = [=] {
        const float2 a = local[0] - 2.0F * local[1] + local[2];
        const float2 b = local[0] - local[1];
        const float2 c = local[0];
        const float disc = b.y * b.y - a.y * c.y;
        const float q = b.y + metal::copysign(metal::sqrt(disc), b.y);
        const float q_over_a = q / a.y;
        const float2 roots = float2(metal::select(q_over_a, c.y / q, disc != 0.0F && q != 0.0F), q_over_a);
        const float2 t = metal::select(metal::select(roots, roots.yx, bool2(b.y < 0.0F)), float2(c.y / (2.0F * b.y)), bool2(a.y == 0.0F));
        const uint2 crossed = (uint2(code) >> uint2(0U, 1U)) & uint2((a.x * t - 2.0F * b.x) * t + c.x > 0.0F);
        return int(crossed.x) - int(crossed.y);
    };
    return code != 0U ? crossings() : 0;
}

[[gnu::always_inline]] inline auto sq_bezier_distance_sq(const metal::float3x2 curve, const float2 pos) -> float {
    const float2 a = curve[1] - curve[0];
    const float2 b = curve[0] - 2.0F * curve[1] + curve[2];
    const float2 d = curve[0] - pos;
    const float kk = metal::dot(b, b);
    const auto segment = [=] {
        const float2 span = curve[2] - curve[0];
        const float denom = metal::dot(span, span);
        return metal::length_squared(d + span * metal::select(0.0F, metal::saturate(-metal::dot(d, span) / denom), denom > 0.0F));
    };
    const auto curved = [=]() __attribute__((always_inline)) {
        const float inv_kk = 1.0F / kk;
        const float kx = inv_kk * metal::dot(a, b);
        const float ky = inv_kk * (2.0F * metal::dot(a, a) + metal::dot(d, b)) * (1.0F / 3.0F);
        const float kz = inv_kk * metal::dot(d, a);
        const float p = ky - kx * kx;
        const float q = kx * (2.0F * kx * kx - 3.0F * ky) + kz;
        const float h = q * q + 4.0F * (p * p * p);
        const auto gap = [=](const float t) { return metal::length_squared(d + (a * 2.0F + b * t) * t); };
        const auto single = [=] {
            const float root = metal::sqrt(h);
            const float2 cubed = (float2(root, -root) - q) * 0.5F;
            const float2 uv = metal::copysign(metal::powr(metal::abs(cubed), 1.0F / 3.0F), cubed);
            return gap(metal::saturate(uv.x + uv.y - kx));
        };
        const auto triple = [=] {
            const float z = metal::sqrt(metal::max(-p, 0.0F));
            const float v = metal::acos(metal::clamp(q / (p * z * 2.0F), -1.0F, 1.0F)) * (1.0F / 3.0F);
            const float m = metal::cos(v);
            const float n = metal::sin(v) * 1.732050808F;
            const float2 t = metal::saturate(float2(m + m, -n - m) * z - kx);
            return metal::min(gap(t.x), gap(t.y));
        };
        return h >= 0.0F ? single() : triple();
    };
    return kk == 0.0F ? segment() : curved();
}

#endif
