#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto sdf_rounded_box(const float2 point, const float2 half_size, const float radius) -> float {
    const float min_side = metal::max(metal::min(half_size.x, half_size.y), 0.0F);
    const float r = metal::clamp(radius, 0.0F, min_side);
    const float2 q = metal::abs(point) - half_size + r;
    return metal::length(metal::max(q, 0.0F)) + metal::min(metal::max(q.x, q.y), 0.0F) - r;
}

inline auto sdf_continuous_squircle(const float2 point, const float2 half_size, const float radius) -> float {
    constexpr float exponent = 3.2588473F;
    constexpr float extent_scale = 1.52866495F;
    const float min_side = metal::max(metal::min(half_size.x, half_size.y), 0.0F);
    const float clamped = metal::clamp(radius, 0.0F, min_side * (1.0F / extent_scale));
    const float extent = clamped * extent_scale;
    const float2 edges = metal::abs(point) - half_size;
    const float2 q = metal::abs(point) - (half_size - extent);
    const auto corner = [&] {
        const float far = metal::max(q.x, q.y);
        const float2 powered = metal::fast::exp2(float2(exponent, 2.0F * exponent - 2.0F) * metal::fast::log2(metal::min(q.x, q.y) / far));
        const float sum = 1.0F + powered.x;
        return (far - extent * metal::fast::powr(sum, -1.0F / exponent)) * sum * metal::fast::rsqrt(1.0F + powered.y);
    };
    return clamped > 1e-4F && metal::all(q > 0.0F) ? corner() : metal::length(metal::max(edges, 0.0F)) + metal::min(metal::max(edges.x, edges.y), 0.0F);
}

inline auto sdf_shape_distance(const float2 local, const float2 half_size, const float4 radii, const bool continuous) -> float {
    const float2 selected = metal::select(radii.xz, radii.yw, local.x > 0.0F);
    const float radius = metal::select(selected.x, selected.y, local.y > 0.0F);
    return continuous ? sdf_continuous_squircle(local, half_size, radius) : sdf_rounded_box(local, half_size, radius);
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

inline auto sdf_aa_fill(const float distance, const float pixel_width) -> float { return metal::saturate(0.5F - distance * (1.0F / metal::max(pixel_width, 1e-4F))); }

inline auto sdf_aa_stroke(const float distance, const float stroke_width, const float pixel_width) -> float {
    const float pw = metal::max(pixel_width, 1e-4F);
    const float w = metal::max(stroke_width, 0.0F);
    return metal::saturate(w * (1.0F / pw)) * sdf_aa_fill(metal::abs(distance) - 0.5F * metal::max(w, pw), pixel_width);
}

inline auto sdf_analytic_shadow(const float distance, const float feather) -> float {
    constexpr float a = 0.147F;
    const float x = distance / (M_SQRT2_F * metal::max(feather, 0.5F));
    const float x2 = x * x;
    const float ax2 = a * x2;
    const float erf = metal::copysign(metal::fast::sqrt(metal::max(0.0F, 1.0F - metal::fast::exp(-x2 * (4.0F / M_PI_F + ax2) / (1.0F + ax2)))), x);
    return 0.5F - 0.5F * erf;
}

#endif
