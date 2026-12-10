#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/msl/blend.h"
#include "metal/shaders/shared/msl/color.h"
#include "metal/shaders/shared/msl/math.h"
#include "metal/shaders/shared/msl/sdf.h"
#include "metal/shaders/shared/msl/swiftui.h"
#include "metal/shaders/shared/noise.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[stitchable]] half4 theme_backdrop(const float2 position, const half4, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float t = uniforms.time * metal::max(uniforms.params0.x, 0.0F);
    const float n = 0.5F + 0.5F * gradient_noise(2, float4(uv * 2.2F + t * float2(0.15F, -0.12F), 0.0F, 0.0F), uniforms.seed);
    const float radial = metal::fast::exp(-metal::length_squared((uv - float2(0.5F, 0.35F)) * 1.4F));
    const float glow = metal::saturate(radial * metal::saturate(uniforms.params0.y) + n * 0.12F);
    const half3 rgb = metal::mix(half3(uniforms.secondary.rgb), half3(uniforms.primary.rgb), half(glow));
    return half4(metal::max(rgb, 0.0H), 1.0H);
}

[[stitchable]] half4 warp_starfield_nebula(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds) - 0.5F;
    const float speed = uniforms.params0.x;
    const float density = metal::clamp(uniforms.params0.y, 8.0F, 128.0F);
    const float nebula_mix = metal::saturate(uniforms.params0.z);
    const float t = uniforms.time * speed;
    const auto star = [&](const uint layer) __attribute__((always_inline)) {
        const float depth = metal::fract(float(layer) / 3.0F + t * 0.25F);
        const float scale = metal::mix(density, density * 0.18F, depth);
        const float2 p = uv * scale + float2(19.3F, 7.1F) * float(layer);
        const float3 draw = unit_draws(pcg(uint3(as_type<uint2>(int2(metal::floor(p))), uniforms.seed + layer * 41U)));
        const float d = metal::fast::length(metal::fract(p) - 0.5F - (draw.yz - 0.5F) * 0.5F);
        return metal::select(0.0F, metal::smoothstep(0.18F, 0.01F, d) * metal::fast::sinpi(depth), draw.x > 0.94F);
    };
    const float stars = star(0U) + star(1U) + star(2U);
    const float neb = 0.5F + 0.5F * gradient_noise(2, float4(uv * 3.5F + float2(t * 0.1F, 0.0F), 0.0F, 0.0F), uniforms.seed + 5U);
    const half3 nebula = half3(uniforms.secondary.rgb) * half(neb * neb * nebula_mix * uniforms.secondary.a);
    const half3 star_rgb = half3(uniforms.primary.rgb) * half(stars * uniforms.primary.a);
    return half4(current_color.rgb + nebula + star_rgb, metal::max(current_color.a, 1.0H));
}

[[stitchable]] half4 volumetric_depth_fog(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float density = metal::clamp(uniforms.params0.x, 0.0F, 3.0F);
    const float scale = metal::max(uniforms.params0.y, 0.5F);
    const float t = uniforms.time * uniforms.params0.z;
    const float n0 = gradient_noise(2, float4(uv * scale + float2(t, t * 0.4F), 0.0F, 0.0F), uniforms.seed);
    const float n1 = gradient_noise(2, float4(uv * scale * 2.1F - float2(t * 0.6F, 0.0F), 0.0F, 0.0F), uniforms.seed + 7U);
    const float fbm_val = metal::saturate(0.5F + 0.35F * n0 + 0.2F * n1);
    const float transmittance = metal::fast::exp(-density * fbm_val * uv.y);
    const half4 fog = premul_safe(half4(uniforms.primary));
    return half4(metal::mix(fog.rgb, current_color.rgb, half(transmittance)), metal::max(current_color.a, half(1.0F - transmittance) * fog.a));
}

[[stitchable]] half4 multi_basis_noise_field(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float scale = metal::max(uniforms.params0.x, 1.0F);
    const float t = uniforms.time * uniforms.params0.y;
    const auto cells = [&] {
        return cell_ranked(2, float4(uv * scale + float2(t * 0.2F, 0.0F), 0.0F, 0.0F), 2.0F, 1.0F, uniforms.seed, [](const Noise_sample first, const Noise_sample second) {
            return metal::saturate(second.value - first.value);
        });
    };
    const auto gradients = [&] {
        const float level = gradient_noise(uniforms.mode == 0U ? 3 : 2, float4(uv * scale, t, 0.0F), uniforms.seed);
        return 0.5F + 0.5F * (uniforms.mode == 0U ? level : metal::fast::sin((uv.x + uv.y) * scale * M_PI_F + t + level * 3.0F));
    };
    const float val = uniforms.mode == 1U ? cells() : gradients();
    const half3 field_rgb = metal::mix(half3(uniforms.secondary.rgb), half3(uniforms.primary.rgb), half(val));
    return half4(metal::mix(current_color.rgb, field_rgb, half(metal::saturate(uniforms.params0.z))), metal::max(current_color.a, half(uniforms.params0.z)));
}

[[stitchable]] half4 plasma_energy_field(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float freq = metal::max(uniforms.params0.x, 1.0F);
    const float t = uniforms.time * uniforms.params0.y;
    const float intensity = metal::saturate(uniforms.params0.z);
    const float4 waves = metal::fast::sin(float4(uv, uv.x + uv.y, metal::fast::length(uv - 0.5F)) * freq * float4(1.0F, 1.0F, 0.7F, 1.8F) + t * float4(1.0F, -0.8F, 1.3F, -1.6F));
    const float norm = 0.5F + 0.5F * metal::fast::sin((waves.x + waves.y + waves.z + waves.w) * 0.85F);
    const half3 plasma = metal::mix(half3(uniforms.secondary.rgb), half3(uniforms.primary.rgb), half(norm));
    return half4(current_color.rgb + plasma * half(intensity), metal::max(current_color.a, half(intensity)));
}

[[stitchable]] half4 procedural_lightning_bolt(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float2 start = uniforms.params0.xy;
    const float2 axis = uniforms.params0.zw - start;
    const float len_sq = metal::max(metal::dot(axis, axis), 1e-4F);
    const float t_proj = metal::saturate(metal::dot(uv - start, axis) / len_sq);
    const float2 perp = safe_normalize(float2(-axis.y, axis.x));
    const float jitter = gradient_noise(2, float4(t_proj * 8.0F, uniforms.time * 6.0F, 0.0F, 0.0F), uniforms.seed) * uniforms.params1.x * metal::fast::sinpi(t_proj);
    const float reach = metal::fast::length((uv - (start + axis * t_proj)) - perp * jitter) / metal::max(uniforms.params1.y, 0.004F);
    const float core = metal::fast::exp(-reach);
    const float halo = metal::fast::exp(reach * -0.2F) * 0.45F;
    const half3 bolt = half3(uniforms.primary.rgb) * half(core) + half3(uniforms.secondary.rgb) * half(halo);
    return half4(current_color.rgb + bolt, metal::max(current_color.a, half(metal::saturate(core + halo))));
}

[[stitchable]] half4 aa_pattern_grid(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float spacing = metal::max(uniforms.params0.x, 4.0F);
    const float stroke = metal::max(uniforms.params0.y, 0.75F);
    const float dot_r = metal::max(uniforms.params0.z, 1.5F);
    const float2 cells = (position - bounds.xy) / spacing;
    const float2 offset = metal::abs(metal::fract(cells) - 0.5F) * spacing;
    const uint2 index = uint2(metal::floor(cells));
    const float px_w = swiftui_pixel_width(position);
    const float coverage = uniforms.mode > 1U ? metal::select(0.25F, 1.0F, ((index.x + index.y) & 1U) == 0U)
                                              : sdf_aa_fill(uniforms.mode == 0U ? metal::min(offset.x, offset.y) - stroke * 0.5F : metal::fast::length(offset) - dot_r, px_w);
    const half4 pattern = premul_safe(half4(half3(uniforms.primary.rgb), half(uniforms.primary.a * coverage)));
    return half4(blend_normal_premul(current_color, pattern).rgb, metal::max(current_color.a, pattern.a));
}

[[stitchable]] half4 sdf_shape_composer(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 center = swiftui_rect_center(bounds);
    const float2 half_size = swiftui_rect_half_size(bounds);
    const float2 local = position - center;
    const float radius = metal::max(uniforms.params0.x, 0.0F);
    const float morph_k = metal::max(uniforms.params0.y, 1.0F);
    const float2 sec_pos = (uniforms.params1.xy - 0.5F) * bounds.zw;
    const float sec_r = metal::max(uniforms.params1.z, 8.0F);
    const float d0 = sdf_continuous_squircle(local, half_size * 0.7F, radius);
    const float d1 = metal::fast::length(local - sec_pos) - sec_r;
    const float2 csg = sdf_smin_cubic_blend(d0, d1, morph_k);
    const float px_w = swiftui_pixel_width(position);
    const float fill = sdf_aa_fill(csg.x, px_w);
    const float rim = sdf_aa_stroke(csg.x, metal::max(uniforms.params0.z, 1.0F), px_w);
    const half3 shape_rgb = metal::mix(half3(uniforms.primary.rgb), half3(uniforms.secondary.rgb), half(csg.y));
    const half shape_a = half(metal::saturate(fill + rim));
    const half4 shape = half4(shape_rgb * half(fill) + half(rim * 0.35F) * shape_a, shape_a);
    return blend_normal_premul(current_color, shape);
}

[[stitchable]] half4 jump_flood_outline(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 center = swiftui_sample_clamped(layer, position, bounds);
    const float max_dist = metal::clamp(uniforms.params0.x, 1.0F, 24.0F);
    const float stroke_w = metal::clamp(uniforms.params0.y, 0.5F, 8.0F);
    const float px_w = swiftui_pixel_width(position);
    const auto alpha = [&](const float2 offset) { return swiftui_sample_clamped(layer, position + offset, bounds).a; };
    const auto turns = [&](const float2 spoke) __attribute__((always_inline)) { return half4(alpha(spoke), alpha(float2(-spoke.y, spoke.x)), alpha(-spoke), alpha(float2(spoke.y, -spoke.x))); };
    const auto reached = [&](const float reach) __attribute__((always_inline)) {
        constexpr float2 spoke = float2(0.8660254F, 0.5F);
        return metal::any(metal::max3(turns(float2(reach, 0.0F)), turns(spoke * reach), turns(spoke.yx * reach)) > 0.5H);
    };
    const auto nearest = [&] {
        const float2 rings = float2(1.0F / 3.0F, 2.0F / 3.0F) * max_dist;
        return reached(rings.x) ? rings.x : reached(rings.y) ? rings.y : max_dist;
    };
    const float outline = center.a < 0.5H ? sdf_aa_stroke(nearest() - stroke_w * 0.5F, stroke_w, px_w) : 0.0F;
    const half4 glow = premul_safe(half4(half3(uniforms.primary.rgb), half(outline * uniforms.primary.a)));
    return half4(blend_normal_premul(glow, center).rgb, metal::max(center.a, glow.a));
}

[[stitchable]] half4 reaction_diffusion_pattern(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float scale = metal::max(uniforms.params0.x, 2.0F);
    const float feed = metal::clamp(uniforms.params0.y, 0.01F, 0.12F);
    const float t = uniforms.time * 0.4F;
    const float warp_x = gradient_noise(2, float4(uv * scale, t, 0.0F), uniforms.seed);
    const float warp_y = gradient_noise(2, float4(uv * scale + 13.7F, t, 0.0F), uniforms.seed + 5U);
    const float2 p = uv * scale * 2.5F + float2(warp_x, warp_y) * 1.4F;
    const float pattern = 0.5F + 0.5F * metal::fast::sin(p.x * 3.1F + feed * 40.0F) * metal::fast::cos(p.y * 3.1F - feed * 25.0F);
    const float band = metal::smoothstep(0.35F, 0.65F, pattern);
    const half3 rd_rgb = metal::mix(half3(uniforms.secondary.rgb), half3(uniforms.primary.rgb), half(band));
    return half4(metal::mix(current_color.rgb, rd_rgb, half(metal::saturate(uniforms.params0.z))), metal::max(current_color.a, half(uniforms.params0.z)));
}

[[stitchable]] half4 fluid_dust_veil(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float scale = metal::max(uniforms.params0.x, 2.0F);
    const float t = uniforms.time * uniforms.params0.y;
    constexpr float eps = 0.02F;
    const float4 shift = gradient_shift(uniforms.seed);
    const auto stream = [&](const float2 offset) { return gradient_noise(2, float4((uv + offset) * scale, t, 0.0F), uniforms.seed, shift); };
    const float2 curl = float2(stream(float2(0.0F, eps)) - stream(float2(0.0F, -eps)), stream(float2(-eps, 0.0F)) - stream(float2(eps, 0.0F)));
    const float2 advected = uv + curl * (0.015F / (2.0F * eps));
    const float base = metal::saturate(0.5F + 0.5F * gradient_noise(2, float4(advected * scale * 6.0F, t * 0.5F, 0.0F), uniforms.seed + 19U));
    const float cubed = base * base * base;
    const half speck = half(cubed * cubed * uniforms.params0.z);
    return half4(current_color.rgb + half3(uniforms.primary.rgb) * speck, metal::max(current_color.a, speck));
}

[[stitchable]] half4 bokeh_particle_field(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float count_scale = metal::clamp(uniforms.params0.x, 3.0F, 18.0F);
    const float radius = metal::clamp(uniforms.params0.y, 0.08F, 0.45F);
    const float t = uniforms.time * uniforms.params0.z;
    const auto orb = [&](const uint layer) __attribute__((always_inline)) {
        const float2 grid_uv = uv * (count_scale * (1.0F + 0.4F * float(layer))) + float2(t * (0.12F + 0.05F * float(layer)), -t * 0.08F);
        const uint3 words = pcg(uint3(as_type<uint2>(int2(metal::floor(grid_uv))), uniforms.seed + layer * 13U));
        const float4 draw = unit_draws(uint4(words, pcg(words).x));
        const float d = metal::fast::length(metal::fract(grid_uv) - 0.5F - (draw.yz - 0.5F) * 0.45F);
        const float glow = metal::smoothstep(radius, radius * 0.7F, d) * (0.4F + 0.6F * metal::smoothstep(0.0F, radius, d));
        return metal::select(half3(0.0H), metal::mix(half3(uniforms.secondary.rgb), half3(uniforms.primary.rgb), half(draw.w)) * half(glow * 0.35F), draw.x > 0.65F);
    };
    const half3 bokeh = orb(0U) + orb(1U);
    return half4(current_color.rgb + bokeh, metal::max(current_color.a, metal::max3(bokeh.r, bokeh.g, bokeh.b)));
}
