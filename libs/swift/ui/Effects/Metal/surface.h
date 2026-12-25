#pragma once

#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto swiftui_rect_center(const float4 bounds) -> float2 { return bounds.xy + 0.5F * bounds.zw; }

static inline auto swiftui_normalized_uv(const float2 position, const float4 bounds) -> float2 { return (position - bounds.xy) / metal::max(bounds.zw, float2(1e-4F)); }

static inline auto swiftui_pixel_width(const float2 position) -> float { return metal::max(metal::fast::length(metal::fwidth(position)) * M_SQRT1_2_F, 0.25F); }

static inline auto swiftui_display_encoding(const half4 gray, const half4 red) -> metal_display_encoding {
    const bool wide = red.g > 0.01H;
    return gray.r > 0.4H ? (wide ? metal_display_encoding_display_p3 : metal_display_encoding_srgb) : (wide ? metal_display_encoding_linear_display_p3 : metal_display_encoding_linear_srgb);
}

static inline auto swiftui_sample_clamped(const SwiftUI::Layer layer, const float2 position, const float4 bounds) -> half4 {
    return layer.sample(metal::clamp(position, bounds.xy, bounds.xy + bounds.zw));
}

static inline auto swiftui_contains(const float2 position, const float4 bounds) -> bool {
    const float2 local = position - bounds.xy;
    return metal::all(local >= 0.0F && local < bounds.zw);
}

static inline auto swiftui_sample_inside(const SwiftUI::Layer layer, const float2 position, const float4 bounds) -> half4 {
    return swiftui_contains(position, bounds) ? layer.sample(position) : half4(0.0H);
}

template <typename Join>
static inline auto blended_as_stored(const metal_display_encoding encoding, const Blending_parameters blending, const half4 under, const half4 over, const Join join) -> half4 {
    const bool stored = blending.space == blending_space_code_signal || (blending.space == blending_space_code_display && blending.white == 1.0F && transferred(encoding));
    const auto entered = [&](const half4 color) { return stored ? float4(color) : display_decoded_premultiplied(float4(color), encoding); };
    const float4 joined = join(stored ? signal_blending(blending.mode, blending.white) : blending, entered(under), entered(over));
    return half4(stored ? joined : display_encoded_premultiplied(joined, encoding));
}

static inline auto lit(const metal_display_encoding encoding, const float4 matter, const float3 light) -> float4 {
    return display_encoded_premultiplied(float4(matter.rgb + transmitted(light, float3(matter.a)), matter.a), encoding);
}

static inline auto lit_matter(const metal_display_encoding encoding, const float4 matter, const float3 light) -> half4 {
    return half4(lit(encoding, matter, light) + float4(transmitted(display_encoded(light, encoding), float3(1.0F - matter.a)), 0.0F));
}

static inline auto lit_surface(const metal_display_encoding encoding, const half4 base, const float3 light) -> half4 {
    return half4(lit(encoding, display_decoded_premultiplied(float4(base), encoding), light));
}

static inline auto lit_space(const metal_display_encoding encoding, const half4 base, const float3 light) -> half4 {
    return lit_matter(encoding, display_decoded_premultiplied(float4(base), encoding), light);
}

template <typename Map>
static inline auto map_straight(const half4 color, const Map map) -> half4 {
    return color.a < 1e-4H ? color : premultiply(half4(half3(map(color.rgb / color.a)), color.a));
}
