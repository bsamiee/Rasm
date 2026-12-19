#pragma once

#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "graphics/shading/perceptual.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto compare_vector(const float4 pixel, const metal_display_encoding encoding) -> float4 {
    const float3 rgb = display_decoded(unpremultiply(pixel).rgb, encoding);
    return float4(rgb_to_oklab(rgb) * pixel.a, pixel.a);
}

template <typename Reference, typename Candidate>
static inline auto compare_magnitude(const Reference a, const Candidate b, const int radius, const metal_display_encoding encoding) -> float2 {
    const float4 lab_a = compare_vector(a(float2(0.0F)), encoding);
    const float4 lab_b = compare_vector(b(float2(0.0F)), encoding);
    const float4 residual = lab_a - lab_b;
    const float4 best = fold(0U, radius > 0 ? uint(2 * radius + 1) : 0U, 1U, float4(float2(metal::length_squared(residual)), float2(residual.x)), [&](const uint row, const float4 held) {
        const int y = int(row) - radius;
        const int reach = int(metal::fast::sqrt(float(radius * radius - y * y) + 0.5F));
        return fold(0U, uint(2 * reach + 1), 1U, held, [&](const uint column, const float4 closest) {
            const float2 shift(int(column) - reach, y);
            const auto nearest = [&] {
                const float4 forward = lab_a - compare_vector(b(shift), encoding);
                const float4 reverse = compare_vector(a(shift), encoding) - lab_b;
                const float2 distances(metal::length_squared(forward), metal::length_squared(reverse));
                const bool2 nearer = distances < closest.xy;
                return float4(metal::select(closest.xy, distances, nearer), metal::select(closest.zw, float2(forward.x, reverse.x), nearer));
            };
            return metal::any(shift != 0.0F) ? nearest() : closest;
        });
    });
    const float tied = 0.5F * (best.z + best.w);
    const float lightness = best.x > best.y ? best.z : best.y > best.x ? best.w : tied != 0.0F ? tied : residual.x;
    return float2(metal::fast::sqrt(metal::max(best.x, best.y)), lightness);
}
