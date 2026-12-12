#pragma once

#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "graphics/shading/hash.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto swiftui_rect_center(const float4 bounds) -> float2 { return bounds.xy + 0.5F * bounds.zw; }

static inline auto swiftui_rect_half_size(const float4 bounds) -> float2 { return metal::max(0.5F * bounds.zw, float2(1e-4F)); }

static inline auto swiftui_normalized_uv(const float2 position, const float4 bounds) -> float2 { return (position - bounds.xy) / metal::max(bounds.zw, float2(1e-4F)); }

static inline auto swiftui_pixel_width(const float2 position) -> float { return metal::max(metal::fast::length(metal::fwidth(position)) * M_SQRT1_2_F, 0.25F); }

static inline auto swiftui_sample_clamped(const SwiftUI::Layer layer, const float2 position, const float4 bounds) -> half4 {
    const float2 low = bounds.xy + 0.5F;
    return layer.sample(metal::clamp(position, low, metal::max(low, bounds.xy + bounds.zw - 0.5F)));
}

static inline auto tapped(const SwiftUI::Layer layer, const float2 position, const float4 bounds) {
    return [=](const float2 offset) { return swiftui_sample_clamped(layer, position + offset, bounds); };
}

static inline auto dithered_bearing(const float2 position) -> float2 {
    const float turn = 2.0F * ign_dither(position);
    return float2(metal::fast::cospi(turn), metal::fast::sinpi(turn));
}

static inline auto cell_draws(const float2 cell, const uint field) -> float3 { return unit_draws(pcg(uint3(as_type<uint2>(int2(metal::floor(cell))), field))); }

static inline auto clamp_premultiplied(const half4 color) -> half4 { return half4(metal::clamp(color.rgb, 0.0H, color.a), color.a); }

static inline auto screen_surface(const half4 base, const half3 light) -> half4 {
    return half4(metal::fma(metal::max(base.a - base.rgb, 0.0H), metal::saturate(light), base.rgb), base.a);
}

static inline auto screen_emission(const half4 base, const half3 light) -> half4 {
    const half3 glow = metal::saturate(light);
    return metal::fma(metal::max(1.0H - base, 0.0H), half4(glow, metal::max3(glow.r, glow.g, glow.b)), base);
}

template <typename Map>
static inline auto map_straight(const half4 color, const Map map) -> half4 {
    return color.a < 1e-4H ? color : premultiply(half4(half3(map(color.rgb / color.a)), color.a));
}
