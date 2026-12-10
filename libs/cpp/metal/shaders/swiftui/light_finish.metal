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

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto foil_phase(const uint mode, const float phase_base, const float2 uv, const float scale, const uint seed) -> float {
    switch (mode) {
    case 1U:
        return phase_base + 0.25F * metal::sin(uv.x * 24.0F * scale) * metal::cos(uv.y * 24.0F * scale);
    case 2U:
        return phase_base + 0.35F * gradient_noise(2, float4(uv * 6.0F * scale, 0.0F, 0.0F), seed);
    case 3U: {
        const Ranked_sites cells = cell_ranked(2, float4(uv * 5.0F * scale, 0.0F, 0.0F), 2.0F, 1.0F, false, seed);
        return phase_base + cells.first.site.x * 0.5F + (cells.second.value - cells.first.value);
    }
    default:
        return phase_base;
    }
}

} // namespace

[[stitchable]] half4 iridescent_foil(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    if (current_color.a < 1e-4H) {
        return current_color;
    }
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float2 tilt = float2(uniforms.params0.x, uniforms.params0.y);
    const float scale = metal::max(uniforms.params0.z, 0.25F);
    const float intensity = metal::saturate(uniforms.params0.w);
    const float phase_base = metal::dot(uv - 0.5F, tilt) * scale + uniforms.time * 0.15F;
    const float phase = foil_phase(uniforms.mode, phase_base, uv, scale, uniforms.seed);

    const half3 spec = foil_interference(half(phase), half(uniforms.params1.x));
    const half3 straight = current_color.rgb / current_color.a;
    const half3 foil_rgb = spec * half3(uniforms.primary.rgb);
    const half3 blended = half3(screen(float3(straight), float3(foil_rgb * half(intensity))));
    return half4(blended * current_color.a, current_color.a);
}

[[stitchable]] half4 micro_glitter(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    if (current_color.a < 1e-4H) {
        return current_color;
    }
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float density = metal::clamp(uniforms.params0.x, 8.0F, 256.0F);
    const float threshold = metal::clamp(uniforms.params0.y, 0.05F, 0.99F);
    const float2 tilt = float2(uniforms.params0.z, uniforms.params0.w);
    const float2 scaled = uv * density;
    const int2 cell = int2(metal::floor(scaled));
    const float2 local = metal::fract(scaled) - 0.5F;
    const uint3 rnd = pcg3d(uint3(as_type<uint2>(cell), uniforms.seed + 17U));
    const float3 draw = unit_draws(rnd);
    if (draw.x < threshold) {
        return current_color;
    }
    const float2 normal_tilt = float2(draw.y - 0.5F, draw.z - 0.5F) * 2.0F;
    const float align = metal::saturate(1.0F - metal::length(normal_tilt - tilt));
    const float sparkle = metal::powr(align, 4.0F) * metal::smoothstep(0.45F, 0.08F, metal::length(local));
    const half3 glint = half3(uniforms.primary.rgb) * half(sparkle * uniforms.primary.a);
    return half4(current_color.rgb + glint * current_color.a, current_color.a);
}

[[stitchable]] half4 metallic_coat(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    if (current_color.a < 1e-4H) {
        return current_color;
    }
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float roughness = metal::clamp(uniforms.params0.x, 0.02F, 1.0F);
    const float metalness = metal::saturate(uniforms.params0.y);
    const float brush = uniforms.params0.z;
    const float2 light_uv = float2(uniforms.params1.x, uniforms.params1.y);
    const float grain = brush > 0.0F ? gradient_noise(2, float4(uv.x * 180.0F, uv.y * 12.0F, 0.0F, 0.0F), uniforms.seed) * brush : 0.0F;
    const float2 normal_xy = (uv - light_uv) * 2.0F + float2(grain * 0.25F, 0.0F);
    const float cos_theta = metal::saturate(1.0F - metal::length(normal_xy) * 0.5F);
    const float fresnel = fresnel_schlick(cos_theta, 0.85F);
    const float specular = metal::powr(cos_theta, metal::mix(64.0F, 4.0F, roughness));
    const half3 straight = current_color.rgb / current_color.a;
    const half3 coated = metal::mix(straight, straight * half3(uniforms.primary.rgb), half(metalness)) + half3(uniforms.secondary.rgb) * half((fresnel + specular) * 0.45F);
    return half4(coated * current_color.a, current_color.a);
}

[[stitchable]] half4 specular_sweep(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    if (current_color.a < 1e-4H) {
        return current_color;
    }
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    float cos_a = 0.0F;
    const float sin_a = metal::sincos(uniforms.params0.x, cos_a);
    const float band = specular_sweep_band(uv, float2(cos_a, sin_a), uniforms.params0.y, uniforms.params0.z);
    const half3 add_rgb = half3(uniforms.primary.rgb) * half(band * uniforms.params0.w * uniforms.primary.a);
    return half4(current_color.rgb + add_rgb * current_color.a, current_color.a);
}

[[stitchable]] half4 physical_bloom(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const float threshold = metal::clamp(uniforms.params0.x, 0.0F, 2.0F);
    const float intensity = metal::max(uniforms.params0.y, 0.0F);
    const float radius = metal::clamp(uniforms.params0.z, 1.0F, 48.0F);
    const float knee = metal::max(uniforms.params0.w, 0.1F);
    if (intensity <= 0.0F) {
        return base;
    }

    float3 bloom = float3(0.0F);
    float w_sum = 0.0F;
    const float jitter = ign_dither(position) * math_tau;
    for (uint i = 0U; i < 16U; ++i) {
        const float r = radius * metal::sqrt((float(i) + 0.5F) / 16.0F);
        const float theta = jitter + float(i) * math_golden_angle;
        float cs = 0.0F;
        const float sn = metal::sincos(theta, cs);
        const float4 tap = float4(swiftui_sample_clamped(layer, position + float2(cs, sn) * r, bounds));
        const float luma = metal::dot(tap.rgb, color_rec709_luma);
        const float soft = metal::clamp(luma - threshold + knee, 0.0F, 2.0F * knee);
        const float soft_w = (soft * soft) / (4.0F * knee);
        const float excess = metal::max(luma - threshold, soft_w);
        const float w = 1.0F / (1.0F + 0.15F * r);
        bloom += safe_div(tap.rgb * excess, float3(metal::max(luma, 1e-4F)), float3(0.0F)) * w;
        w_sum += w;
    }
    const half3 glow = half3(bloom / metal::max(w_sum, 1e-4F)) * half(intensity) * half3(uniforms.primary.rgb);
    return half4(base.rgb + glow, metal::max(base.a, metal::saturate(metal::max3(glow.r, glow.g, glow.b))));
}

[[stitchable]] half4 procedural_lens_flare(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float2 light_uv = float2(uniforms.params0.x, uniforms.params0.y);
    const float intensity = metal::max(uniforms.params0.z, 0.0F);
    const float streak_scale = metal::max(uniforms.params0.w, 0.1F);
    const float2 delta = uv - light_uv;
    const float dist = metal::length(delta);
    const float core = metal::exp(-dist * 10.0F);
    const float streak = metal::exp(-metal::abs(delta.y) * 42.0F) * metal::exp(-metal::abs(delta.x) * 3.5F / streak_scale);
    const float2 ghost_uv = float2(1.0F) - light_uv;
    const float ghost0 = metal::smoothstep(0.16F, 0.04F, metal::length(uv - metal::mix(light_uv, ghost_uv, 0.35F))) * 0.35F;
    const float ghost1 = metal::smoothstep(0.12F, 0.02F, metal::length(uv - metal::mix(light_uv, ghost_uv, 0.72F))) * 0.25F;
    const float halo = metal::exp(-metal::powr(metal::abs(dist - 0.32F) * 16.0F, 2.0F)) * 0.25F;
    const half3 flare = half3(uniforms.primary.rgb) * half((core + streak + halo) * intensity) + half3(uniforms.secondary.rgb) * half((ghost0 + ghost1) * intensity);
    return half4(base.rgb + flare, metal::max(base.a, metal::saturate(metal::max3(flare.r, flare.g, flare.b))));
}

[[stitchable]] half4 volumetric_god_rays(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const float2 origin = bounds.xy + bounds.zw * float2(uniforms.params0.x, uniforms.params0.y);
    const float density = metal::clamp(uniforms.params0.z, 0.1F, 1.5F);
    const float decay = metal::clamp(uniforms.params0.w, 0.75F, 0.99F);
    const float weight = metal::clamp(uniforms.params1.x, 0.0F, 0.4F);
    const float2 step_vec = (position - origin) * (density / 16.0F);
    float2 sample_pos = position - step_vec * ign_dither(position);
    float illum_decay = 1.0F;
    float3 accum = float3(0.0F);
    for (int i = 0; i < 16; ++i) {
        sample_pos -= step_vec;
        const half4 tap = swiftui_sample_clamped(layer, sample_pos, bounds);
        accum += float3(tap.rgb) * illum_decay * weight;
        illum_decay *= decay;
    }
    const half3 rays = half3(accum) * half3(uniforms.primary.rgb);
    return half4(base.rgb + rays, metal::max(base.a, metal::saturate(metal::max3(rays.r, rays.g, rays.b))));
}

[[stitchable]] half4 subject_rim_light(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 center = swiftui_sample_clamped(layer, position, bounds);
    if (center.a < 1e-4H) {
        return center;
    }
    const float width = metal::clamp(uniforms.params0.x, 1.0F, 16.0F);
    const float angle = uniforms.params0.y;
    const float intensity = metal::max(uniforms.params0.z, 0.0F);
    float cs = 0.0F;
    const float sn = metal::sincos(angle, cs);
    const float ax = float(swiftui_sample_clamped(layer, position + float2(width, 0.0F), bounds).a) - float(swiftui_sample_clamped(layer, position - float2(width, 0.0F), bounds).a);
    const float ay = float(swiftui_sample_clamped(layer, position + float2(0.0F, width), bounds).a) - float(swiftui_sample_clamped(layer, position - float2(0.0F, width), bounds).a);
    const float2 grad = float2(-ax, -ay);
    const float edge = metal::saturate(metal::length(grad));
    const float dir_match = metal::saturate(metal::dot(safe_normalize(grad), float2(cs, sn)));
    const float rim = metal::saturate(0.5F * (1.0F + erfinv(metal::clamp(edge * 1.9F - 0.95F, -0.98F, 0.98F), 1.0F))) * dir_match;
    return half4(center.rgb + half3(uniforms.primary.rgb) * half(rim * intensity * float(center.a)), center.a);
}

[[stitchable]] half4 layer_styles_sdf(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 center = swiftui_sample_clamped(layer, position, bounds);
    const float glow_radius = metal::clamp(uniforms.params0.x, 1.0F, 18.0F);
    const float outer_strength = metal::max(uniforms.params0.y, 0.0F);
    const float inner_strength = metal::max(uniforms.params0.z, 0.0F);
    float neighbor_a = 0.0F;
    float min_a = 1.0F;
    for (uint i = 0U; i < 8U; ++i) {
        float cs = 0.0F;
        const float sn = metal::sincos(float(i) * (math_tau / 8.0F), cs);
        const float a = float(swiftui_sample_clamped(layer, position + float2(cs, sn) * glow_radius, bounds).a);
        neighbor_a = metal::max(neighbor_a, a);
        min_a = metal::min(min_a, a);
    }
    const float outer_glow = metal::saturate(neighbor_a - float(center.a)) * outer_strength;
    const float inner_glow = metal::saturate(float(center.a) - min_a) * inner_strength;
    half3 rgb = center.rgb + half3(uniforms.secondary.rgb) * half(inner_glow * float(center.a));
    const half4 outer_color = premul_safe(half4(half3(uniforms.primary.rgb), half(outer_glow * uniforms.primary.a)));
    return half4(rgb + outer_color.rgb * (half(1.0H) - center.a), metal::max(center.a, outer_color.a));
}

[[stitchable]] half4 backlit_icon_tile(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const float2 half_size = swiftui_rect_half_size(bounds);
    const float2 local = position - swiftui_rect_center(bounds);
    const float radius = metal::max(uniforms.params0.x, metal::min(half_size.x, half_size.y) * 0.42F);
    const float d = sdf_continuous_squircle(local, half_size * 0.92F, radius);
    const float px_w = swiftui_pixel_width(position);
    const float tile_fill = sdf_aa_fill(d, px_w);
    const float glow = metal::exp(-metal::max(d, 0.0F) / metal::max(uniforms.params0.y, 4.0F)) * uniforms.params0.z;
    const float rim = sdf_aa_stroke(d, 1.25F, px_w);
    const half4 tile_bg = premul_safe(half4(half3(uniforms.secondary.rgb), half(uniforms.secondary.a * tile_fill)));
    const half4 lit = half4(tile_bg.rgb + half3(uniforms.primary.rgb) * half(uniforms.primary.a * (glow + rim * 0.5F)), metal::max(tile_bg.a, half(glow * 0.6F * uniforms.primary.a)));
    return blend_normal_premul(lit, base);
}

[[stitchable]] half4 ambient_wash_mesh(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float t = uniforms.time * metal::max(uniforms.params0.x, 0.0F);
    const float w0 = 0.5F + 0.5F * metal::sin(uv.x * math_pi + t);
    const float w1 = 0.5F + 0.5F * metal::cos(uv.y * math_pi - t * 0.7F);
    const half3 wash = metal::mix(half3(uniforms.primary.rgb), half3(uniforms.secondary.rgb), half(0.5F * (w0 + w1)));
    const half mix_amount = half(metal::saturate(uniforms.params0.y));
    half4 result = blend_normal_premul(current_color, premul_safe(half4(wash, mix_amount)));
    result.rgb = metal::max(result.rgb + dither_8bit_offset(position) * result.a, half(0.0H));
    return result;
}

[[stitchable]] half4 radiance_cascades_gi(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const float reach = metal::clamp(uniforms.params0.x, 4.0F, 96.0F);
    const float intensity = metal::max(uniforms.params0.y, 0.0F);
    const float emission_threshold = metal::clamp(uniforms.params0.z, 0.0F, 1.5F);
    float3 gi = float3(0.0F);
    const float jitter = ign_dither(position) * math_tau;
    for (uint dir = 0U; dir < 8U; ++dir) {
        const float angle = jitter + float(dir) * (math_tau / 8.0F);
        float cs = 0.0F;
        const float sn = metal::sincos(angle, cs);
        const float2 ray = float2(cs, sn);
        for (uint step = 1U; step <= 4U; ++step) {
            const float dist = (float(step) / 4.0F) * reach;
            const half4 tap = swiftui_sample_clamped(layer, position + ray * dist, bounds);
            const float luma = float(swiftui_luma(tap.rgb));
            if (luma > emission_threshold && tap.a > 0.05H) {
                gi += float3(tap.rgb) * ((luma - emission_threshold) / (1.0F + 0.08F * dist));
                break;
            }
        }
    }
    return half4(base.rgb + half3(gi * (intensity / 8.0F)), base.a);
}

[[stitchable]] half4 screen_space_indirect_lighting(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 base = swiftui_sample_clamped(layer, position, bounds);
    const float radius = metal::clamp(uniforms.params0.x, 2.0F, 36.0F);
    const float ao_strength = metal::saturate(uniforms.params0.y);
    const float bounce_strength = metal::max(uniforms.params0.z, 0.0F);
    const float base_luma = float(swiftui_luma(base.rgb));
    float occlusion = 0.0F;
    float3 bounce = float3(0.0F);
    const float jitter = ign_dither(position) * math_tau;
    for (uint i = 0U; i < 8U; ++i) {
        const float angle = jitter + float(i) * (math_tau / 8.0F);
        float cs = 0.0F;
        const float sn = metal::sincos(angle, cs);
        const half4 tap = swiftui_sample_clamped(layer, position + float2(cs, sn) * radius, bounds);
        const float tap_luma = float(swiftui_luma(tap.rgb));
        occlusion += metal::saturate(float(tap.a) - float(base.a) + (base_luma - tap_luma) * 0.5F);
        bounce += float3(tap.rgb) * metal::max(tap_luma - base_luma, 0.0F);
    }
    const float ao = 1.0F - (occlusion / 8.0F) * ao_strength;
    return half4(base.rgb * half(ao) + half3(bounce * (bounce_strength / 8.0F)) * base.a, base.a);
}
