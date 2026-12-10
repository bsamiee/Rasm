#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/msl/math.h"
#include "metal/shaders/shared/msl/swiftui.h"
#include "metal/shaders/shared/noise.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto liquid_wipe_axis(const uint edge, const float2 uv, const uint rtl) -> float {
    switch (edge) {
    case 0U:
        return 1.0F - uv.y;
    case 1U:
        return uv.y;
    case 2U:
        return rtl != 0U ? 1.0F - uv.x : uv.x;
    default:
        return rtl != 0U ? uv.x : 1.0F - uv.x;
    }
}

} // namespace

[[stitchable]] half4 transition_liquid_wipe(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_transition_uniforms uniforms = load_uniforms<Swiftui_transition_uniforms>(ptr, size);
    const float progress = metal::saturate(uniforms.progress);
    if (progress <= 0.0F) {
        return swiftui_sample_clamped(layer, position, bounds);
    }
    if (progress >= 1.0F) {
        return half4(0.0H);
    }
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float axis_coord = liquid_wipe_axis(uniforms.edge, uv, uniforms.rtl);
    const float wave = gradient_noise(2, float4(uv * 6.0F, progress * 3.0F, 0.0F), 71U) * metal::max(uniforms.params.x, 0.01F);
    const float edge_pos = progress * 1.15F - 0.075F;
    const float signed_d = axis_coord + wave - edge_pos;
    const float mask = metal::smoothstep(-0.04F, 0.04F, signed_d);
    const float meniscus = metal::exp(-metal::powr(signed_d * 24.0F, 2.0F));
    const float2 refract_shift = float2(uniforms.edge >= 2U ? 1.0F : 0.0F, uniforms.edge < 2U ? 1.0F : 0.0F) * (meniscus * 8.0F);
    const half4 sampled = swiftui_sample_clamped(layer, position + refract_shift, bounds);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const half alpha_bound = metal::min(sampled.a, base.a);
    return half4(sampled.rgb * half(mask), alpha_bound * half(mask));
}

[[stitchable]] half4 transition_genie_warp(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_transition_uniforms uniforms = load_uniforms<Swiftui_transition_uniforms>(ptr, size);
    const float p = metal::saturate(uniforms.progress);
    if (p <= 0.0F) {
        return swiftui_sample_clamped(layer, position, bounds);
    }
    if (p >= 1.0F) {
        return half4(0.0H);
    }
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float target_x = metal::clamp(uniforms.params.x, 0.05F, 0.95F);
    const float y_pinch = metal::smoothstep(0.0F, 1.0F, uv.y);
    const float squeeze = metal::mix(1.0F, metal::mix(1.0F, 0.08F, y_pinch * y_pinch), p);
    const float center_x = metal::mix(0.5F, target_x, p * y_pinch);
    const float src_x = (uv.x - center_x) / metal::max(squeeze, 0.04F) + 0.5F;
    const float src_y = (uv.y - p * 0.85F) / metal::max(1.0F - p * 0.85F, 0.08F);
    if (src_x < 0.0F || src_x > 1.0F || src_y < 0.0F || src_y > 1.0F) {
        return half4(0.0H);
    }
    const half4 sampled = swiftui_sample_clamped(layer, bounds.xy + float2(src_x, src_y) * bounds.zw, bounds);
    return half4(sampled.rgb * half(1.0F - p * 0.35F), sampled.a * half(1.0F - p));
}

[[stitchable]] half4 transition_crosswarp(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_transition_uniforms uniforms = load_uniforms<Swiftui_transition_uniforms>(ptr, size);
    const float p = metal::saturate(uniforms.progress);
    if (p <= 0.0F) {
        return swiftui_sample_clamped(layer, position, bounds);
    }
    if (p >= 1.0F) {
        return half4(0.0H);
    }
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float dir = uniforms.rtl != 0U ? -1.0F : 1.0F;
    const float x = (uv.x - p * dir) / metal::max(1.0F - p * 0.35F, 0.1F) + 0.5F * p * dir;
    const float curve = metal::sin(p * math_pi) * 0.15F * dir;
    const float2 src_uv = float2(x + curve * (uv.y - 0.5F), uv.y);
    if (src_uv.x < 0.0F || src_uv.x > 1.0F) {
        return half4(0.0H);
    }
    const half4 sampled = swiftui_sample_clamped(layer, bounds.xy + src_uv * bounds.zw, bounds);
    const half fade = half(1.0F - p);
    return half4(sampled.rgb * fade, sampled.a * fade);
}

[[stitchable]] half4 transition_swirl(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_transition_uniforms uniforms = load_uniforms<Swiftui_transition_uniforms>(ptr, size);
    const float p = metal::saturate(uniforms.progress);
    if (p <= 0.0F) {
        return swiftui_sample_clamped(layer, position, bounds);
    }
    if (p >= 1.0F) {
        return half4(0.0H);
    }
    const float2 uv = swiftui_normalized_uv(position, bounds) - 0.5F;
    const float dist = metal::length(uv);
    const float radius = metal::max(uniforms.params.x, 0.1F);
    const float factor = metal::max(radius - dist, 0.0F) / radius;
    const float theta = factor * factor * 8.0F * p;
    float cs = 0.0F;
    const float sn = metal::sincos(theta, cs);
    const float2 rotated = float2(uv.x * cs - uv.y * sn, uv.x * sn + uv.y * cs) + 0.5F;
    const half4 sampled = swiftui_sample_clamped(layer, bounds.xy + rotated * bounds.zw, bounds);
    const half fade = half(1.0F - p);
    return half4(sampled.rgb * fade, sampled.a * fade);
}

[[stitchable]] half4 transition_pixellate(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_transition_uniforms uniforms = load_uniforms<Swiftui_transition_uniforms>(ptr, size);
    const float p = metal::saturate(uniforms.progress);
    if (p <= 0.0F) {
        return swiftui_sample_clamped(layer, position, bounds);
    }
    if (p >= 1.0F) {
        return half4(0.0H);
    }
    const float max_block = metal::max(uniforms.params.x, 1.0F);
    const float block = 1.0F + max_block * metal::sin(p * math_pi);
    const float2 snapped = (metal::floor((position - bounds.xy) / block) + 0.5F) * block + bounds.xy;
    const half4 sampled = swiftui_sample_clamped(layer, snapped, bounds);
    const half fade = half(1.0F - p);
    return half4(sampled.rgb * fade, sampled.a * fade);
}

[[stitchable]] half4 transition_radial_sweep(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_transition_uniforms uniforms = load_uniforms<Swiftui_transition_uniforms>(ptr, size);
    const float p = metal::saturate(uniforms.progress);
    const half4 sampled = swiftui_sample_clamped(layer, position, bounds);
    if (p <= 0.0F) {
        return sampled;
    }
    if (p >= 1.0F) {
        return half4(0.0H);
    }
    const float2 uv = swiftui_normalized_uv(position, bounds) - 0.5F;
    const float angle = (metal::atan2(uv.y, uv.x) + math_pi) / math_tau;
    const float feather = metal::max(uniforms.params.x, 0.01F);
    const float mask = metal::smoothstep(p - feather, p + feather, angle);
    return half4(sampled.rgb * half(mask), sampled.a * half(mask));
}

[[stitchable]] half4 transition_wind_dissolve(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_transition_uniforms uniforms = load_uniforms<Swiftui_transition_uniforms>(ptr, size);
    const float p = metal::saturate(uniforms.progress);
    if (p <= 0.0F) {
        return swiftui_sample_clamped(layer, position, bounds);
    }
    if (p >= 1.0F) {
        return half4(0.0H);
    }
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float dir_x = uniforms.rtl != 0U ? (1.0F - uv.x) : uv.x;
    const float rnd = unit_draws(pcg3d(uint3(uint(position.x * 0.5F), uint(position.y * 0.5F), 37U))).x;
    const float threshold = dir_x * 0.7F + rnd * 0.3F;
    const float mask = metal::smoothstep(p - 0.08F, p + 0.08F, threshold);
    const half4 sampled = swiftui_sample_clamped(layer, position + float2((uniforms.rtl != 0U ? -1.0F : 1.0F) * p * 18.0F, 0.0F), bounds);
    return half4(sampled.rgb * half(mask), sampled.a * half(mask));
}

[[stitchable]] half4 transition_geometric_grid(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_transition_uniforms uniforms = load_uniforms<Swiftui_transition_uniforms>(ptr, size);
    const float p = metal::saturate(uniforms.progress);
    const half4 sampled = swiftui_sample_clamped(layer, position, bounds);
    if (p <= 0.0F) {
        return sampled;
    }
    if (p >= 1.0F) {
        return half4(0.0H);
    }
    const float cell_size = metal::max(uniforms.params.x, 4.0F);
    const float2 grid_uv = (position - bounds.xy) / cell_size;
    const float2 cell_f = metal::abs(metal::fract(grid_uv) - 0.5F);
    const float dist = (cell_f.x + cell_f.y) * M_SQRT1_2_F;
    const float delay = metal::dot(swiftui_normalized_uv(position, bounds), float2(0.5F));
    const float local_p = metal::saturate((p * 1.4F) - delay * 0.4F);
    const float mask = metal::smoothstep(local_p - 0.04F, local_p + 0.04F, 1.0F - dist);
    return half4(sampled.rgb * half(mask), sampled.a * half(mask));
}

[[stitchable]] half4 transition_fluid_dust(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_transition_uniforms uniforms = load_uniforms<Swiftui_transition_uniforms>(ptr, size);
    const float p = metal::saturate(uniforms.progress);
    if (p <= 0.0F) {
        return swiftui_sample_clamped(layer, position, bounds);
    }
    if (p >= 1.0F) {
        return half4(0.0H);
    }
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float nx = gradient_noise(2, float4(uv * 5.0F, p * 2.0F, 0.0F), 91U);
    const float ny = gradient_noise(2, float4(uv * 5.0F + 7.3F, p * 2.0F, 0.0F), 97U);
    const float2 advected = position + float2(nx, ny) * (p * metal::max(uniforms.params.x, 4.0F));
    const half4 sampled = swiftui_sample_clamped(layer, advected, bounds);
    const float dust = unit_draws(pcg3d(uint3(uint(position.x), uint(position.y), 101U))).x;
    const float mask = metal::smoothstep(p - 0.1F, p + 0.1F, dust * 0.85F + (1.0F - uv.y) * 0.15F) * (1.0F - p * 0.5F);
    return half4(sampled.rgb * half(mask), sampled.a * half(mask));
}
