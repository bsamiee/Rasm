#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant float math_pi = M_PI_F;
constexpr constant float math_tau = 2.0F * M_PI_F;
constexpr constant float math_golden_angle = 2.39996323F;
constexpr constant float math_continuous_extent = 1.52866495F;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename T>
inline auto safe_div(const T numerator, const T denominator, const T fallback = T(0)) -> T {
    return metal::select(fallback, numerator / denominator, metal::abs(denominator) > FLT_MIN);
}

template <typename T>
inline auto safe_normalize(const T vector) -> T {
    const float len_sq = metal::length_squared(vector);
    return len_sq > FLT_MIN ? vector * metal::rsqrt(len_sq) : T(0);
}

inline auto sq_bezier_winding(const float2 q0, const float2 q1, const float2 q2) -> int {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const uint shift = ((q0.y > 0.0F) ? 2U : 0U) + ((q1.y > 0.0F) ? 4U : 0U) + ((q2.y > 0.0F) ? 8U : 0U);
    const uint code = (0x2E74U >> shift) & 3U;
    if (code == 0U) {
        return 0;
    }
    const float2 a = q0 - 2.0F * q1 + q2;
    const float2 b = q0 - q1;
    const float2 c = q0;
    const bool linear_y = (a.y == 0.0F);
    const float linear_root = b.y != 0.0F ? c.y / (2.0F * b.y) : 0.0F;
    const float disc = b.y * b.y - a.y * c.y;
    if (disc < 0.0F) {
        return 0;
    }
    const float s = metal::sqrt(disc);
    const float q = b.y + metal::copysign(s, b.y);
    const float q_over_a = !linear_y ? q / a.y : linear_root;
    const float c_over_q = disc != 0.0F && q != 0.0F ? c.y / q : q_over_a;
    const float t1 = metal::select(b.y < 0.0F ? q_over_a : c_over_q, linear_root, linear_y);
    const float t2 = metal::select(b.y < 0.0F ? c_over_q : q_over_a, linear_root, linear_y);
    const float x1 = (a.x * t1 - 2.0F * b.x) * t1 + c.x;
    const float x2 = (a.x * t2 - 2.0F * b.x) * t2 + c.x;
    return int((code & 1U) != 0U && x1 > 0.0F) - int((code & 2U) != 0U && x2 > 0.0F);
}

inline auto sq_bezier_distance_sq(const float2 pos, const float2 p0, const float2 p1, const float2 p2) -> float {
    const float2 a = p1 - p0;
    const float2 b = p0 - 2.0F * p1 + p2;
    const float kk = metal::dot(b, b);
    if (kk == 0.0F) {
        const float2 segment = p2 - p0;
        const float denom = metal::dot(segment, segment);
        const float h = denom > 0.0F ? metal::saturate(metal::dot(pos - p0, segment) / denom) : 0.0F;
        return metal::length_squared((pos - p0) - segment * h);
    }
    const float2 c = a * 2.0F;
    const float2 d = p0 - pos;
    const float inv_kk = 1.0F / kk;
    const float kx = inv_kk * metal::dot(a, b);
    const float ky = inv_kk * (2.0F * metal::dot(a, a) + metal::dot(d, b)) * (1.0F / 3.0F);
    const float kz = inv_kk * metal::dot(d, a);
    const float p = ky - kx * kx;
    const float p3 = p * p * p;
    const float q = kx * (2.0F * kx * kx - 3.0F * ky) + kz;
    float h = q * q + 4.0F * p3;
    if (h >= 0.0F) {
        h = metal::sqrt(h);
        const float2 x = (float2(h, -h) - q) * 0.5F;
        const float2 uv = metal::sign(x) * metal::powr(metal::abs(x), 1.0F / 3.0F);
        const float t = metal::saturate(uv.x + uv.y - kx);
        const float2 vec = d + (c + b * t) * t;
        return metal::dot(vec, vec);
    }
    const float z = metal::sqrt(metal::max(-p, 0.0F));
    const float v = metal::acos(metal::clamp(q / (p * z * 2.0F), -1.0F, 1.0F)) * (1.0F / 3.0F);
    const float m = metal::cos(v);
    const float n = metal::sin(v) * 1.732050808F;
    const float2 t = metal::saturate(float2(m + m, -n - m) * z - kx);
    const float2 q1 = d + (c + b * t.x) * t.x;
    const float2 q2 = d + (c + b * t.y) * t.y;
    return metal::min(metal::dot(q1, q1), metal::dot(q2, q2));
}

#endif
