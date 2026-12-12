#pragma once

#include "graphics/shading/noise.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto particle_curl(const float2 position, const float scale, const uint seed) -> float2 {
    constexpr float epsilon = 0.015625F;
    const float4 p = float4(position / scale, 0.0F, 0.0F);
    const float4 shift = gradient_shift(seed);
    const float4 dx(epsilon, 0.0F, 0.0F, 0.0F);
    const float4 dy = dx.yxzw;
    const auto sample = [&](const float4 at) { return gradient_noise(2, at, seed, shift); };
    return float2(sample(p + dy) - sample(p - dy), sample(p - dx) - sample(p + dx)) / (2.0F * epsilon);
}
