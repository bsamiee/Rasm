#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/msl/blend.h"
#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/msl/math.h"
#include "metal/shaders/shared/msl/optics.h"
#include "metal/shaders/shared/msl/sdf.h"
#include "metal/shaders/shared/msl/swiftui.h"
#include "metal/shaders/shared/noise.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant float2 eighth_turn = float2(M_SQRT1_2_F);

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto turned(const float2 heading, const float2 turn) -> float2 { return turn.x * heading + turn.y * float2(-heading.y, heading.x); }

} // namespace

[[stitchable]] half4 iridescent_foil(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const auto foiled = [&]() -> half3 {
        const auto [tilt_x, tilt_y, scale, intensity] = uniforms.params0;
        const float2 uv = swiftui_normalized_uv(position, bounds);
        const auto cracked = [](const Noise_sample first, const Noise_sample second) { return first.site.x * 0.5F + (second.value - first.value); };
        const float relief = uniforms.mode == 1U   ? 0.25F * metal::fast::sin(uv.x * 24.0F * scale) * metal::fast::cos(uv.y * 24.0F * scale)
                             : uniforms.mode == 2U ? 0.35F * gradient_noise(2, float4(uv * 6.0F * scale, 0.0F, 0.0F), uniforms.seed)
                             : uniforms.mode == 3U ? cell_ranked(2, float4(uv * 5.0F * scale, 0.0F, 0.0F), 2.0F, 1.0F, uniforms.seed, cracked)
                                                   : 0.0F;
        const float phase = metal::dot(uv - 0.5F, float2(tilt_x, tilt_y)) * scale + uniforms.time * 0.15F + relief;
        const half3 foil = foil_interference(half(phase), half(uniforms.params1.x)) * half3(uniforms.primary.rgb * intensity);
        return metal::mix(current_color.rgb, half3(current_color.a), foil);
    };
    return half4(current_color.a < 1e-4H ? current_color.rgb : foiled(), current_color.a);
}

[[stitchable]] half4 micro_glitter(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 scaled = swiftui_normalized_uv(position, bounds) * uniforms.params0.x;
    const float3 draw = unit_draws(pcg(uint3(as_type<uint2>(int2(metal::floor(scaled))), uniforms.seed + 17U)));
    const float align = metal::saturate(1.0F - metal::fast::distance((draw.yz - 0.5F) * 2.0F, uniforms.params0.zw));
    const float sparkle = align * align * align * align * (1.0F - metal::smoothstep(0.08F, 0.45F, metal::fast::length(metal::fract(scaled) - 0.5F)));
    const float glint = metal::select(sparkle, 0.0F, draw.x < uniforms.params0.y);
    return half4(current_color.rgb + half3(uniforms.primary.rgb) * half(glint * uniforms.primary.a) * current_color.a, current_color.a);
}

[[stitchable]] half4 metallic_coat(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const auto coated = [&]() -> half3 {
        const auto [roughness, metalness, brush] = uniforms.params0.xyz;
        const float2 uv = swiftui_normalized_uv(position, bounds);
        const float grain = brush > 0.0F ? gradient_noise(2, float4(uv * float2(180.0F, 12.0F), 0.0F, 0.0F), uniforms.seed) * brush : 0.0F;
        const float cos_theta = metal::saturate(1.0F - metal::fast::length(uv - uniforms.params1.xy + float2(grain * 0.125F, 0.0F)));
        const float shine = fresnel_schlick(cos_theta, 0.85F) + metal::fast::powr(cos_theta, metal::mix(64.0F, 4.0F, roughness));
        const half3 tinted = current_color.rgb * half3(metal::mix(float3(1.0F), uniforms.primary.rgb, metalness));
        return tinted + half3(uniforms.secondary.rgb) * half(shine * 0.45F) * current_color.a;
    };
    return half4(current_color.a < 1e-4H ? current_color.rgb : coated(), current_color.a);
}

[[stitchable]] half4 specular_sweep(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float band = specular_sweep_band(swiftui_normalized_uv(position, bounds), uniforms.params0.xy, uniforms.params0.z, uniforms.params0.w);
    const half3 light = half3(uniforms.primary.rgb) * half(band * uniforms.params1.x * uniforms.primary.a);
    return half4(current_color.rgb + light * current_color.a, current_color.a);
}

[[stitchable]] half4 physical_bloom(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float intensity = uniforms.params0.y;
    const float jitter = 2.0F * ign_dither(position);
    const float2 golden = float2(metal::cos(math_golden_angle), metal::sin(math_golden_angle));
    const auto gathered = [&](const auto& self, const float4 held, const float2 heading, const uint index) -> float4 {
        constexpr uint taps = 16U;
        const float threshold = uniforms.params0.x;
        const float knee = uniforms.params0.w;
        const float reach = metal::max(uniforms.params0.z, 1.0F) * metal::fast::sqrt((float(index) + 0.5F) / float(taps));
        const float3 tap = float3(swiftui_sample_clamped(layer, position + heading * reach, bounds).rgb);
        const float luma = metal::dot(tap, color_rec709_luma);
        const float soft = metal::clamp(luma - threshold + knee, 0.0F, 2.0F * knee);
        const float excess = metal::max(luma - threshold, soft * soft / (4.0F * knee));
        const float4 light = held + float4(tap * (excess / metal::max(luma, 1e-4F)), 1.0F) / (1.0F + 0.15F * reach);
        return index + 1U < taps ? self(self, light, turned(heading, golden), index + 1U) : light;
    };
    const float4 bloom = intensity > 0.0F ? gathered(gathered, float4(0.0F), float2(metal::fast::cospi(jitter), metal::fast::sinpi(jitter)), 0U) : float4(float3(0.0F), 1.0F);
    const half3 glow = half3(uniforms.primary.rgb * (bloom.rgb / bloom.a * intensity));
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    return half4(base.rgb + glow, metal::max(base.a, metal::saturate(metal::max3(glow.r, glow.g, glow.b))));
}

[[stitchable]] half4 procedural_lens_flare(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float2 light_uv = uniforms.params0.xy;
    const float2 delta = metal::abs(uv - light_uv);
    const float dist = metal::fast::length(delta);
    const float ring = (dist - 0.32F) * 16.0F;
    const float3 core_streak_halo = metal::fast::exp(-float3(dist * 10.0F, metal::dot(delta, float2(3.5F / uniforms.params0.w, 42.0F)), ring * ring));
    const auto apart = [&](const float along) { return metal::fast::distance(uv, metal::mix(light_uv, 1.0F - light_uv, along)); };
    const float2 ghosts = 1.0F - metal::smoothstep(float2(0.04F, 0.02F), float2(0.16F, 0.12F), float2(apart(0.35F), apart(0.72F)));
    const float3 lit = uniforms.primary.rgb * metal::dot(core_streak_halo, float3(1.0F, 1.0F, 0.25F)) + uniforms.secondary.rgb * metal::dot(ghosts, float2(0.35F, 0.25F));
    const half3 flare = half3(lit * uniforms.params0.z);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    return half4(base.rgb + flare, metal::max(base.a, metal::saturate(metal::max3(flare.r, flare.g, flare.b))));
}

[[stitchable]] half4 volumetric_god_rays(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    constexpr uint steps = 16U;
    const float2 stride = (position - bounds.xy - bounds.zw * uniforms.params0.xy) * (uniforms.params0.z / float(steps));
    const float jitter = ign_dither(position);
    const auto marched = [&](const auto& self, const float3 beyond, const uint step) -> float3 {
        const float3 light = float3(swiftui_sample_clamped(layer, position - stride * (float(step) + jitter), bounds).rgb) + uniforms.params0.w * beyond;
        return step > 1U ? self(self, light, step - 1U) : light;
    };
    const half3 rays = half3(uniforms.primary.rgb * (uniforms.params1.x * marched(marched, float3(0.0F), steps)));
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    return half4(base.rgb + rays, metal::max(base.a, metal::saturate(metal::max3(rays.r, rays.g, rays.b))));
}

[[stitchable]] half4 subject_rim_light(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 center = swiftui_sample_clamped(layer, position, bounds);
    const auto rimmed = [&]() -> half4 {
        const auto [width, intensity] = uniforms.params0.xw;
        const float2 reach = float2(metal::max(width, 1.0F), 0.0F);
        const auto alpha = [&](const float2 offset) { return float(swiftui_sample_clamped(layer, position + offset, bounds).a); };
        const float2 grad = float2(alpha(-reach.xy) - alpha(reach.xy), alpha(-reach.yx) - alpha(reach.yx));
        const float edge = metal::saturate(metal::fast::length(grad));
        const float facing = metal::saturate(metal::dot(safe_normalize(grad), uniforms.params0.yz));
        const float rim = metal::saturate(0.5F * (1.0F + M_SQRT1_2_F * normal_quantile(metal::fma(0.95F, edge, 0.025F)))) * facing;
        return half4(center.rgb + half3(uniforms.primary.rgb) * half(rim * intensity * float(center.a)), center.a);
    };
    return center.a < 1e-4H ? center : rimmed();
}

[[stitchable]] half4 layer_styles_sdf(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const auto extremes = [&](const auto& self, const float2 held, const float2 offset, const uint index) -> float2 {
        constexpr uint taps = 8U;
        const float alpha = float(swiftui_sample_clamped(layer, position + offset, bounds).a);
        const float2 reach = metal::max(held, float2(alpha, -alpha));
        return index + 1U < taps ? self(self, reach, turned(offset, eighth_turn), index + 1U) : reach;
    };
    const half4 center = swiftui_sample_clamped(layer, position, bounds);
    const float alpha = float(center.a);
    const auto [outer, inner] = metal::saturate(extremes(extremes, float2(0.0F, -1.0F), float2(uniforms.params0.x, 0.0F), 0U) + float2(-alpha, alpha)) * uniforms.params0.yz;
    const half4 glow = premul_safe(half4(uniforms.primary), half(outer));
    const half3 rgb = center.rgb + half3(uniforms.secondary.rgb) * half(inner * alpha);
    return half4(rgb + glow.rgb * (1.0H - center.a), metal::max(center.a, glow.a));
}

[[stitchable]] half4 backlit_icon_tile(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 half_size = swiftui_rect_half_size(bounds);
    const float radius = metal::max(uniforms.params0.x, metal::min(half_size.x, half_size.y) * 0.42F);
    const float d = sdf_continuous_squircle(position - swiftui_rect_center(bounds), half_size * 0.92F, radius);
    const float px_w = swiftui_pixel_width(position);
    const float glow = metal::fast::exp(-metal::max(d, 0.0F) / metal::max(uniforms.params0.y, 4.0F)) * uniforms.params0.z;
    const float rim = sdf_aa_stroke(d, 1.25F, px_w);
    const half4 tile = premul_safe(half4(uniforms.secondary), half(sdf_aa_fill(d, px_w)));
    const half3 light = half3(uniforms.primary.rgb) * half(uniforms.primary.a * (glow + rim * 0.5F));
    const half4 lit = half4(tile.rgb + light, metal::max(tile.a, half(glow * 0.6F * uniforms.primary.a)));
    return blend_normal_premul(lit, swiftui_sample_clamped(layer, position, bounds));
}

[[stitchable]] half4 ambient_wash_mesh(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 phase = swiftui_normalized_uv(position, bounds) * M_PI_F + uniforms.time * uniforms.params0.x * float2(1.0F, -0.7F);
    const float share = 0.5F + 0.25F * (metal::fast::sin(phase.x) + metal::fast::cos(phase.y));
    const float3 wash = metal::mix(uniforms.primary.rgb, uniforms.secondary.rgb, share);
    return blend_normal_premul(current_color, premul_safe(half4(float4(wash, uniforms.params0.y))));
}

[[stitchable]] half4 radiance_cascades_gi(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float jitter = 2.0F * ign_dither(position);
    const auto marched = [&](const auto& self, const float2 ray, const uint step) -> float3 {
        constexpr uint steps = 4U;
        const float dist = float(step) / float(steps) * metal::max(uniforms.params0.x, 4.0F);
        const half4 tap = swiftui_sample_clamped(layer, position + ray * dist, bounds);
        const float excess = float(swiftui_luma(tap.rgb)) - uniforms.params0.z;
        const bool lit = excess > 0.0F && tap.a > 0.05H;
        const float3 light = metal::select(float3(0.0F), float3(tap.rgb) * (excess / (1.0F + 0.08F * dist)), bool3(lit));
        return lit || step == steps ? light : self(self, ray, step + 1U);
    };
    const auto gathered = [&](const auto& self, const float3 sum, const float2 ray, const uint index) -> float3 {
        constexpr uint rays = 8U;
        const float3 next = sum + marched(marched, ray, 1U);
        return index + 1U < rays ? self(self, next, turned(ray, eighth_turn), index + 1U) : next / float(rays);
    };
    const float3 gi = gathered(gathered, float3(0.0F), float2(metal::fast::cospi(jitter), metal::fast::sinpi(jitter)), 0U) * uniforms.params0.y;
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    return half4(base.rgb + half3(gi), base.a);
}

[[stitchable]] half4 screen_space_indirect_lighting(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const float jitter = 2.0F * ign_dither(position);
    const float2 heading = float2(metal::fast::cospi(jitter), metal::fast::sinpi(jitter)) * metal::max(uniforms.params0.x, 2.0F);
    const auto traced = [&](const float2 ray) -> float4 {
        const half4 tap = swiftui_sample_clamped(layer, position + ray, bounds);
        const float rise = float(swiftui_luma(tap.rgb)) - float(swiftui_luma(base.rgb));
        return float4(float3(tap.rgb) * metal::max(rise, 0.0F), metal::saturate(float(tap.a) - float(base.a) - rise * 0.5F));
    };
    const auto gathered = [&](const auto... axis) { return (... + (traced(axis) + traced(-axis))) / float(2U * sizeof...(axis)); };
    const float2 tilted = turned(heading, eighth_turn);
    const float4 light = gathered(heading, tilted, float2(-heading.y, heading.x), float2(-tilted.y, tilted.x));
    return half4(base.rgb * half(1.0F - light.a * uniforms.params0.y) + half3(light.rgb * uniforms.params0.z) * base.a, base.a);
}
