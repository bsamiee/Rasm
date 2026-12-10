#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NONSEPARABLE]

inline auto lum(const float3 color) -> float { return metal::dot(color, float3(0.3F, 0.59F, 0.11F)); }

inline auto sat(const float3 color) -> float { return metal::max3(color.r, color.g, color.b) - metal::min3(color.r, color.g, color.b); }

inline auto set_sat(const float3 color, const float saturation) -> float3 {
    const float range = sat(color);
    return range > 0.0F ? (color - metal::min3(color.r, color.g, color.b)) * (saturation / range) : float3(0.0F);
}

inline auto clip_color(const float3 shifted, const float level) -> float3 {
    const float least = metal::min3(shifted.r, shifted.g, shifted.b);
    const float most = metal::max3(shifted.r, shifted.g, shifted.b);
    const float2 lower = least < 0.0F ? float2(level, level - least) : float2(1.0F);
    const float2 upper = most > 1.0F ? float2(1.0F - level, most - level) : float2(1.0F);
    const float2 reach = upper.x * lower.y < lower.x * upper.y ? upper : lower;
    return metal::mix(float3(level), shifted, reach.x / reach.y);
}

inline auto set_lum(const float3 color, const float level) -> float3 {
    const float3 shifted = color + (level - lum(color));
    return level >= 0.0F && level <= 1.0F ? clip_color(shifted, level) : shifted;
}

// --- [SEPARABLE]

inline auto screen(const float3 backdrop, const float3 source) -> float3 { return backdrop + source - backdrop * source; }

inline auto hard_light(const float3 backdrop, const float3 source) -> float3 { return metal::select(screen(backdrop, 2.0F * source - 1.0F), 2.0F * backdrop * source, source <= 0.5F); }

inline auto soft_light(const float3 backdrop, const float3 source) -> float3 {
    const float3 darkened = metal::select(metal::fast::sqrt(backdrop), ((16.0F * backdrop - 12.0F) * backdrop + 4.0F) * backdrop, backdrop <= 0.25F);
    const float3 slope = 2.0F * source - 1.0F;
    return backdrop + metal::select(slope * (darkened - backdrop), slope * backdrop * (1.0F - backdrop), source <= 0.5F);
}

inline auto color_dodge(const float3 backdrop, const float3 source) -> float3 {
    return metal::select(metal::select(metal::min(float3(1.0F), backdrop / (1.0F - source)), float3(1.0F), source >= 1.0F), float3(0.0F), backdrop == 0.0F);
}

inline auto color_burn(const float3 backdrop, const float3 source) -> float3 {
    return metal::select(metal::select(1.0F - metal::min(float3(1.0F), (1.0F - backdrop) / source), float3(0.0F), source <= 0.0F), float3(1.0F), backdrop >= 1.0F);
}

inline auto blend_normal_premul(const half4 backdrop, const half4 source) -> half4 { return metal::fma(backdrop, half4(1.0H - source.a), source); }

#endif
