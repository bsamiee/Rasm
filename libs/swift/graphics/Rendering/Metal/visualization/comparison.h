#pragma once

#include <metal_stdlib>

#include "graphics/shading/color.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto comparison_lab(const float3 linear) -> float3 {
    constexpr metal::float3x3 lms(float3(0.4122214708F, 0.2119034982F, 0.0883024619F), float3(0.5363325363F, 0.6806995451F, 0.2817188376F), float3(0.0514459929F, 0.1073969566F, 0.6299787005F));
    constexpr metal::float3x3 lab(float3(0.2104542553F, 1.9779984951F, 0.0259040371F), float3(0.7936177850F, -2.4285922050F, 0.7827717662F), float3(-0.0040720468F, 0.4505937099F, -0.8086757660F));
    const float3 channels = lms * linear;
    return lab * metal::copysign(metal::fast::powr(metal::abs(channels), 1.0F / 3.0F), channels);
}

static inline auto compare_vector(const float4 pixel, const bool encoded = false) -> float4 {
    const float3 rgb = unpremultiply(pixel).rgb;
    const float3 input = encoded ? metal::copysign(metal::select(metal::fast::powr((metal::abs(rgb) + 0.055F) / 1.055F, 2.4F), metal::abs(rgb) / 12.92F, metal::abs(rgb) <= 0.04045F), rgb) : rgb;
    return float4(comparison_lab(input) * pixel.a, pixel.a);
}

template <typename Reference, typename Candidate>
static inline auto compare_magnitude(const Reference a, const Candidate b, const int radius, const bool encoded) -> float2 {
    const float4 lab_a = compare_vector(a(float2(0.0F)), encoded);
    const float4 lab_b = compare_vector(b(float2(0.0F)), encoded);
    const float4 residual = lab_a - lab_b;
    const int diameter = 2 * radius + 1;
    const auto test = [&](const auto& self, const int index, const float2 distances) -> float2 {
        const int2 cell = int2(index % diameter, index / diameter) - radius;
        const auto nearest = [&]() {
            const float4 nearby_b = compare_vector(b(float2(cell)), encoded);
            const float4 nearby_a = compare_vector(a(float2(cell)), encoded);
            return metal::min(distances, float2(metal::length_squared(lab_a - nearby_b), metal::length_squared(lab_b - nearby_a)));
        };
        return index < diameter * diameter ? self(self, index + 1, (cell.x * cell.x + cell.y * cell.y) > radius * radius ? distances : nearest()) : distances;
    };
    const float2 exact = float2(metal::length_squared(residual));
    const float2 best = radius == 0 ? exact : test(test, 0, exact);
    return float2(metal::fast::sqrt(metal::max(best.x, best.y)), residual.x);
}
