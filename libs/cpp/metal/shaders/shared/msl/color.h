#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "metal/shaders/shared/msl/math.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant float3 color_rec709_luma = float3(0.2126F, 0.7152F, 0.0722F);

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto premul_safe(const half4 straight) -> half4 { return half4(straight.rgb * straight.a, straight.a); }

inline auto premul_masked(const half4 color, const half mask) -> half4 { return premul_safe(half4(color.rgb, color.a * mask)); }

inline auto ign_dither(const float2 pixel) -> float { return metal::fract(52.9829189F * metal::fract(metal::dot(pixel, float2(0.06711056F, 0.00583715F)))); }

inline auto triangular_ign_dither(const float2 pixel) -> float {
    const float n1 = ign_dither(pixel);
    const float n2 = ign_dither(pixel + float2(17.0F, 59.0F));
    return n1 + n2 - 1.0F;
}

inline auto dither_8bit_offset(const float2 pixel) -> half { return half(triangular_ign_dither(pixel) * (0.5F / 255.0F)); }

#endif
