#pragma once

#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "graphics/shading/perceptual.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto compare_vector(const float4 pixel, const bool encoded) -> float4 {
    return float4(rgb_to_oklab(display_decoded(unpremultiply(pixel).rgb, encoded ? 3U : 0U)) * pixel.a, pixel.a);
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
