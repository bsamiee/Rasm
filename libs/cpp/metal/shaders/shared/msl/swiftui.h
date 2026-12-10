#pragma once

#ifdef __METAL_VERSION__
#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/shader_types.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Swiftui_effect_uniforms {
    float4 primary;
    float4 secondary;
    float4 params0;
    float4 params1;
    float4 params2;
    uint flags;
    uint mode;
    uint seed;
    float time;
};

struct Swiftui_ripple_wave {
    float4 origin_time;
    float4 amp_freq_speed_decay;
};

struct Swiftui_ripple_uniforms {
    Swiftui_ripple_wave waves[8];
    uint count;
    float time;
    float peak_offset;
    float reserved;
};

struct Swiftui_transition_uniforms {
    float4 color;
    float4 params;
    float progress;
    uint mode;
    uint edge;
    uint rtl;
};

struct Luma_reduce_result {
    metal::atomic_uint sum_luma_fixed;
    metal::atomic_uint sum_weight_fixed;
};

static_assert(sizeof(Swiftui_effect_uniforms) == 96U, "Swiftui_effect_uniforms size");
static_assert(__builtin_offsetof(Swiftui_effect_uniforms, flags) == 80U, "Swiftui_effect_uniforms flags offset");
static_assert(sizeof(Swiftui_ripple_uniforms) == 272U, "Swiftui_ripple_uniforms size");
static_assert(__builtin_offsetof(Swiftui_ripple_uniforms, count) == 256U, "Swiftui_ripple_uniforms count offset");
static_assert(sizeof(Swiftui_transition_uniforms) == 48U, "Swiftui_transition_uniforms size");
static_assert(__builtin_offsetof(Swiftui_transition_uniforms, progress) == 32U, "Swiftui_transition_uniforms progress offset");

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto swiftui_rect_center(const float4 bounds) -> float2 { return bounds.xy + 0.5F * bounds.zw; }

inline auto swiftui_rect_half_size(const float4 bounds) -> float2 { return metal::max(0.5F * bounds.zw, float2(1e-4F)); }

inline auto swiftui_normalized_uv(const float2 position, const float4 bounds) -> float2 { return (position - bounds.xy) / metal::max(bounds.zw, float2(1e-4F)); }

inline auto swiftui_clamp_position(const float2 position, const float4 bounds) -> float2 {
    const float2 low = bounds.xy + 0.5F;
    const float2 high = metal::max(low, bounds.xy + bounds.zw - 0.5F);
    return metal::clamp(position, low, high);
}

inline auto swiftui_unpremul(const half4 color) -> half4 { return color.a > 1e-4H ? half4(color.rgb / color.a, color.a) : half4(0.0H); }

inline auto swiftui_pixel_width(const float2 position) -> float { return metal::max(metal::length(metal::fwidth(position)) * M_SQRT1_2_F, 0.25F); }

inline auto swiftui_sample_clamped(const SwiftUI::Layer layer, const float2 position, const float4 bounds) -> half4 { return layer.sample(swiftui_clamp_position(position, bounds)); }

inline auto swiftui_luma(const half3 rgb) -> half { return metal::dot(rgb, half3(color_rec709_luma)); }

#endif
