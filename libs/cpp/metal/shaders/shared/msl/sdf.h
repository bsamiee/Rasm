#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "metal/shaders/shared/msl/math.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto sdf_corner_radius(const float2 point, const float4 radii) -> float {
    const float2 selected = metal::select(radii.xz, radii.yw, point.x > 0.0F);
    return metal::select(selected.x, selected.y, point.y > 0.0F);
}

inline auto sdf_rounded_box(const float2 point, const float2 half_size, const float radius) -> float {
    const float min_side = metal::max(metal::min(half_size.x, half_size.y), 0.0F);
    const float r = metal::clamp(radius, 0.0F, min_side);
    const float2 q = metal::abs(point) - half_size + r;
    return metal::length(metal::max(q, 0.0F)) + metal::min(metal::max(q.x, q.y), 0.0F) - r;
}

inline auto sdf_continuous_squircle(const float2 point, const float2 half_size, const float radius) -> float {
    const float min_side = metal::max(metal::min(half_size.x, half_size.y), 0.0F);
    const float clamped = metal::clamp(radius, 0.0F, min_side / math_continuous_extent);
    const float extent = clamped * math_continuous_extent;
    const float2 edges = metal::abs(point) - half_size;
    const float box_dist = metal::length(metal::max(edges, 0.0F)) + metal::min(metal::max(edges.x, edges.y), 0.0F);
    const float2 q = metal::abs(point) - (half_size - extent);
    const bool in_corner = (clamped > 1e-4F) && (q.x > 0.0F) && (q.y > 0.0F);
    constexpr float exponent = 3.2588473F;
    const float2 safe_q = metal::max(q, 0.0F);
    const float safe_extent = metal::max(extent, 1e-4F);
    const float max_q = metal::max(metal::max(safe_q.x, safe_q.y), 1e-6F);
    const float2 unit = safe_q / max_q;
    const float2 powered = metal::powr(unit, exponent);
    const float u_sum = powered.x + powered.y;
    const float u_norm = metal::powr(u_sum, 1.0F / exponent);
    const float p_norm = u_norm * (max_q / safe_extent);
    const float2 grad = metal::powr(unit / u_norm, exponent - 1.0F);
    const float squircle_dist = (p_norm - 1.0F) * safe_extent / metal::max(metal::length(grad), 1e-4F);
    return metal::select(box_dist, squircle_dist, in_corner);
}

inline auto sdf_shape_distance(const float2 local, const float2 half_size, const float4 radii, const bool continuous) -> float {
    const float radius = sdf_corner_radius(local, radii);
    return metal::select(sdf_rounded_box(local, half_size, radius), sdf_continuous_squircle(local, half_size, radius), continuous);
}

inline auto sdf_smin_cubic_blend(const float a, const float b, const float k) -> float2 {
    const float safe_k = metal::max(k, 1e-5F);
    const float h = metal::max(safe_k - metal::abs(a - b), 0.0F) / safe_k;
    const float m = h * h * h * 0.5F;
    const float s = m * safe_k * (1.0F / 3.0F);
    const bool a_lt_b = a < b;
    const float dist = metal::select(b - s, a - s, a_lt_b);
    const float blend = metal::select(1.0F - m, m, a_lt_b);
    return metal::select(float2(metal::min(a, b), metal::select(1.0F, 0.0F, a_lt_b)), float2(dist, blend), k > 0.0F);
}

inline auto sdf_aa_fill(const float distance, const float pixel_width) -> float {
    const float w = metal::max(pixel_width, 1e-4F);
    return metal::saturate(0.5F - distance / w);
}

inline auto sdf_aa_stroke(const float distance, const float stroke_width, const float pixel_width) -> float {
    const float pw = metal::max(pixel_width, 1e-4F);
    const float w = metal::max(stroke_width, 0.0F);
    const float effective_w = metal::max(w, pw);
    const float subpixel_alpha = metal::saturate(w / pw);
    return metal::select(0.0F, subpixel_alpha * sdf_aa_fill(metal::abs(distance) - 0.5F * effective_w, pw), w > 0.0F);
}

inline auto erf_winitzki(const float x) -> float {
    constexpr float a = 0.147F;
    const float x2 = x * x;
    const float ax2 = a * x2;
    const float inner = -x2 * (4.0F / M_PI_F + ax2) / (1.0F + ax2);
    return metal::copysign(metal::sqrt(metal::max(0.0F, 1.0F - metal::exp(inner))), x);
}

inline auto sdf_analytic_shadow(const float distance, const float feather) -> float {
    const float sigma = metal::max(feather, 0.5F);
    return 1.0F - 0.5F * (1.0F + erf_winitzki(distance / (M_SQRT2_F * sigma)));
}

#endif
