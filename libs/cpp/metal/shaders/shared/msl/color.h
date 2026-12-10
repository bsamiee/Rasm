#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant float3 color_rec709_luma = float3(0.2126F, 0.7152F, 0.0722F);

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto premul_safe(const half4 straight, const half coverage = 1.0H) -> half4 {
    const half alpha = straight.a * coverage;
    return half4(straight.rgb * alpha, alpha);
}

inline auto ign_dither(const float2 pixel) -> float { return metal::fract(52.9829189F * metal::fract(metal::dot(pixel, float2(0.06711056F, 0.00583715F)))); }

inline auto dither_8bit_offset(const float2 pixel) -> half { return half((ign_dither(pixel) + ign_dither(pixel + float2(17.0F, 59.0F)) - 1.0F) * (0.5F / 255.0F)); }

#endif
