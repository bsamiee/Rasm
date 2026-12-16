#pragma once

#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "graphics/shading/perceptual.h"

#pragma METAL fp math_mode(relaxed)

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
    const auto reach = [=](const int row) { return int(metal::fast::sqrt(float(radius * radius - row * row) + 0.5F)); };
    const auto nearest = [&](const int2 cell, const float2 held) {
        const float4 nearby_b = compare_vector(b(float2(cell)), encoding);
        const float4 nearby_a = compare_vector(a(float2(cell)), encoding);
        return metal::min(held, float2(metal::length_squared(lab_a - nearby_b), metal::length_squared(lab_b - nearby_a)));
    };
    const auto search = [&](const auto& self, const int2 cell, const int limit, const float2 held) -> float2 {
        const int2 step = cell.x < limit ? int2(cell.x + 1, cell.y) : int2(cell.y < radius ? -reach(cell.y + 1) : 0, cell.y + 1);
        return cell.y <= radius ? self(self, step, cell.x < limit ? limit : -step.x, metal::any(cell != 0) ? nearest(cell, held) : held) : held;
    };
    const float2 best = search(search, int2(0, -radius), 0, float2(metal::length_squared(residual)));
    return float2(metal::fast::sqrt(metal::max(best.x, best.y)), residual.x);
}
