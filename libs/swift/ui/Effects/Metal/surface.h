#pragma once

#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto swiftui_rect_center(const float4 bounds) -> float2 { return bounds.xy + 0.5F * bounds.zw; }

static inline auto swiftui_rect_half_size(const float4 bounds) -> float2 { return metal::max(0.5F * bounds.zw, float2(1e-4F)); }

static inline auto swiftui_normalized_uv(const float2 position, const float4 bounds) -> float2 { return (position - bounds.xy) / metal::max(bounds.zw, float2(1e-4F)); }

static inline auto swiftui_pixel_width(const float2 position) -> float { return metal::max(metal::fast::length(metal::fwidth(position)) * M_SQRT1_2_F, 0.25F); }

static inline auto swiftui_display_encoding(const half4 gray, const half4 red) -> uint {
    return gray.r > 0.4H ? (red.g > 0.01H ? 2U : 3U) : uint(red.g > 0.01H);
}

static inline auto coverage_value(const float value, const float inverted) -> float { return inverted > 0.5F ? 1.0F - metal::saturate(value) : metal::saturate(value); }

static inline auto analytic_coverage(const float2 position, const float4 bounds, const float4 shape, const float4 control) -> float {
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float2 axis = shape.zw - shape.xy;
    const auto rounded = [&]() {
        const float2 local = position - bounds.xy - shape.xy * bounds.zw;
        const float distance = sdf_continuous_squircle(local, shape.zw * bounds.zw, control.z);
        return 1.0F - metal::smoothstep(-0.5F, 0.5F, distance / metal::max(control.w, 1e-4F));
    };
    const float value = control.x == 0.0F ? shape.x : control.x == 1.0F ? safe_div(metal::dot(uv - shape.xy, axis), metal::length_squared(axis), 0.0F) : rounded();
    return coverage_value(value, control.y);
}

static inline auto texture_coverage(const float2 uv, const float2 extent, const float4 control, const metal::texture2d<half> image) -> float {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);
    const float2 target = metal::max(extent, float2(1e-4F));
    const float2 size = float2(image.get_width(), image.get_height());
    const float2 scales = target / metal::max(size, 1.0F);
    const float2 filled = control.z == 0.0F ? target : size * (control.z == 1.0F ? metal::min(scales.x, scales.y) : metal::max(scales.x, scales.y));
    const float2 source = 0.5F + (uv - 0.5F) * target / metal::max(filled, 1e-4F);
    return coverage_value(float(image.sample(linear, source).a), control.y);
}

static inline auto swiftui_sample_clamped(const SwiftUI::Layer layer, const float2 position, const float4 bounds) -> half4 {
    return layer.sample(metal::clamp(position, bounds.xy, bounds.xy + bounds.zw));
}

static inline auto swiftui_contains(const float2 position, const float4 bounds) -> bool {
    const float2 local = position - bounds.xy;
    return metal::all(local >= 0.0F) && metal::all(local < bounds.zw);
}

static inline auto swiftui_sample_inside(const SwiftUI::Layer layer, const float2 position, const float4 bounds) -> half4 {
    return swiftui_contains(position, bounds) ? layer.sample(position) : half4(0.0H);
}

static inline auto tapped(const SwiftUI::Layer layer, const float2 position, const float4 bounds) {
    return [=](const float2 offset) __attribute__((always_inline)) { return swiftui_sample_inside(layer, position + offset, bounds); };
}

static inline auto dithered_bearing(const float2 position) -> float2 {
    const float turn = 2.0F * ign_dither(position);
    return float2(metal::fast::cospi(turn), metal::fast::sinpi(turn));
}

static inline auto cell_draws(const float2 cell, const uint field) -> float3 { return unit_draws(pcg(uint3(as_type<uint2>(int2(metal::floor(cell))), field))); }

static inline auto clamp_premultiplied(const half4 color) -> half4 { return half4(metal::clamp(color.rgb, 0.0H, color.a), color.a); }

static inline auto screen_surface(const half4 base, const half3 light) -> half4 { return half4(metal::fma(metal::max(base.a - base.rgb, 0.0H), metal::saturate(light), base.rgb), base.a); }

static inline auto screen_emission(const half4 base, const half3 light) -> half4 {
    const half3 glow = metal::saturate(light);
    return metal::fma(metal::max(1.0H - base, 0.0H), half4(glow, metal::max3(glow.r, glow.g, glow.b)), base);
}

template <typename Map>
static inline auto map_straight(const half4 color, const Map map) -> half4 {
    return color.a < 1e-4H ? color : premultiply(half4(half3(map(color.rgb / color.a)), color.a));
}
