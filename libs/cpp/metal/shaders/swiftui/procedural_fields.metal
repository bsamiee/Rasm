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

namespace {

inline auto sample_noise_basis(const uint mode, const float2 uv, const float4 pt, const float scale, const float t, const uint seed) -> float {
    switch (mode) {
    case 0U:
        return 0.5F + 0.5F * gradient_noise(3, pt, seed);
    case 1U: {
        const Ranked_sites cells = cell_ranked(2, float4(uv * scale + float2(t * 0.2F, 0.0F), 0.0F, 0.0F), 2.0F, 1.0F, false, seed);
        return metal::saturate(cells.second.value - cells.first.value);
    }
    default:
        return 0.5F + 0.5F * metal::sin((uv.x + uv.y) * scale * math_pi + t + gradient_noise(2, pt, seed) * 3.0F);
    }
}

inline auto pattern_coverage(const uint mode, const float2 local, const float spacing, const float stroke, const float dot_r, const float px_w) -> float {
    switch (mode) {
    case 0U: {
        const float2 cell = metal::abs(metal::fract(local / spacing) - 0.5F) * spacing;
        return sdf_aa_fill(metal::min(cell.x, cell.y) - stroke * 0.5F, px_w);
    }
    case 1U: {
        const float2 cell = (metal::fract(local / spacing) - 0.5F) * spacing;
        return sdf_aa_fill(metal::length(cell) - dot_r, px_w);
    }
    default: {
        const uint2 idx = uint2(metal::floor(local / spacing));
        return ((idx.x + idx.y) & 1U) == 0U ? 1.0F : 0.25F;
    }
    }
}

} // namespace

[[stitchable]] half4 theme_backdrop(const float2 position, const half4, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float t = uniforms.time * metal::max(uniforms.params0.x, 0.0F);
    const float n = 0.5F + 0.5F * gradient_noise(2, float4(uv * 2.2F + float2(t * 0.15F, -t * 0.12F), 0.0F, 0.0F), uniforms.seed);
    const float radial = metal::exp(-metal::length_squared((uv - float2(0.5F, 0.35F)) * 1.4F));
    const float glow = metal::saturate(radial * metal::clamp(uniforms.params0.y, 0.0F, 1.0F) + n * 0.12F);
    const half3 rgb = metal::mix(half3(uniforms.secondary.rgb), half3(uniforms.primary.rgb), half(glow));
    return half4(metal::max(rgb + dither_8bit_offset(position), half(0.0H)), half(1.0H));
}

[[stitchable]] half4 warp_starfield_nebula(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds) - 0.5F;
    const float speed = uniforms.params0.x;
    const float density = metal::clamp(uniforms.params0.y, 8.0F, 128.0F);
    const float nebula_mix = metal::saturate(uniforms.params0.z);
    const float t = uniforms.time * speed;

    float stars = 0.0F;
    for (uint layer_i = 0U; layer_i < 3U; ++layer_i) {
        const float depth = metal::fract(float(layer_i) / 3.0F + t * 0.25F);
        const float scale = metal::mix(density, density * 0.18F, depth);
        const float2 p = uv * scale + float2(float(layer_i) * 19.3F, float(layer_i) * 7.1F);
        const int2 cell = int2(metal::floor(p));
        const uint3 rnd = pcg3d(uint3(as_type<uint2>(cell), uniforms.seed + layer_i * 41U));
        const float3 draw = unit_draws(rnd);
        if (draw.x > 0.94F) {
            const float2 center_off = draw.yz - 0.5F;
            const float d = metal::length(metal::fract(p) - 0.5F - center_off * 0.5F);
            const float size_fade = metal::smoothstep(0.18F, 0.01F, d) * metal::sin(depth * math_pi);
            stars += size_fade;
        }
    }
    const float neb = 0.5F + 0.5F * gradient_noise(2, float4(uv * 3.5F + float2(t * 0.1F, 0.0F), 0.0F, 0.0F), uniforms.seed + 5U);
    const half3 nebula = half3(uniforms.secondary.rgb) * half(neb * neb * nebula_mix * uniforms.secondary.a);
    const half3 star_rgb = half3(uniforms.primary.rgb) * half(stars * uniforms.primary.a);
    return half4(current_color.rgb + nebula + star_rgb, metal::max(current_color.a, half(1.0H)));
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
    const float transmittance = metal::exp(-density * fbm_val * uv.y);
    const half3 fog_rgb = half3(uniforms.primary.rgb) * half(uniforms.primary.a);
    return half4(metal::mix(fog_rgb, current_color.rgb, half(transmittance)), metal::max(current_color.a, half(1.0F - transmittance) * half(uniforms.primary.a)));
}

[[stitchable]] half4 multi_basis_noise_field(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float scale = metal::max(uniforms.params0.x, 1.0F);
    const float t = uniforms.time * uniforms.params0.y;
    const float4 pt = float4(uv * scale, t, 0.0F);
    const float val = sample_noise_basis(uniforms.mode, uv, pt, scale, t, uniforms.seed);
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
    const float v =
        metal::sin(uv.x * freq + t) + metal::sin(uv.y * freq - t * 0.8F) + metal::sin((uv.x + uv.y) * freq * 0.7F + t * 1.3F) + metal::sin(metal::length(uv - 0.5F) * freq * 1.8F - t * 1.6F);
    const float norm = 0.5F + 0.5F * metal::sin(v * 0.85F);
    const half3 plasma = metal::mix(half3(uniforms.secondary.rgb), half3(uniforms.primary.rgb), half(norm));
    return half4(current_color.rgb + plasma * half(intensity), metal::max(current_color.a, half(intensity)));
}

[[stitchable]] half4 procedural_lightning_bolt(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float2 start = float2(uniforms.params0.x, uniforms.params0.y);
    const float2 end = float2(uniforms.params0.z, uniforms.params0.w);
    const float2 axis = end - start;
    const float len_sq = metal::max(metal::dot(axis, axis), 1e-4F);
    const float t_proj = metal::saturate(metal::dot(uv - start, axis) / len_sq);
    const float2 perp = safe_normalize(float2(-axis.y, axis.x));
    const float jitter = gradient_noise(2, float4(t_proj * 8.0F, uniforms.time * 6.0F, 0.0F, 0.0F), uniforms.seed) * uniforms.params1.x * metal::sin(t_proj * math_pi);
    const float d = metal::length((uv - (start + axis * t_proj)) - perp * jitter);
    const float thickness = metal::max(uniforms.params1.y, 0.004F);
    const float core = metal::exp(-d / thickness);
    const float halo = metal::exp(-d / (thickness * 5.0F)) * 0.45F;
    const half3 bolt = half3(uniforms.primary.rgb) * half(core) + half3(uniforms.secondary.rgb) * half(halo);
    return half4(current_color.rgb + bolt, metal::max(current_color.a, half(metal::saturate(core + halo))));
}

[[stitchable]] half4 aa_pattern_grid(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float spacing = metal::max(uniforms.params0.x, 4.0F);
    const float stroke = metal::max(uniforms.params0.y, 0.75F);
    const float dot_r = metal::max(uniforms.params0.z, 1.5F);
    const float2 local = position - bounds.xy;
    const float px_w = swiftui_pixel_width(position);
    const float coverage = pattern_coverage(uniforms.mode, local, spacing, stroke, dot_r, px_w);
    const half4 pattern = premul_safe(half4(half3(uniforms.primary.rgb), half(uniforms.primary.a * coverage)));
    return half4(current_color.rgb * (1.0H - pattern.a) + pattern.rgb, metal::max(current_color.a, pattern.a));
}

[[stitchable]] half4 sdf_shape_composer(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 center = swiftui_rect_center(bounds);
    const float2 half_size = swiftui_rect_half_size(bounds);
    const float2 local = position - center;
    const float radius = metal::max(uniforms.params0.x, 0.0F);
    const float morph_k = metal::max(uniforms.params0.y, 1.0F);
    const float2 sec_pos = (float2(uniforms.params1.x, uniforms.params1.y) - 0.5F) * bounds.zw;
    const float sec_r = metal::max(uniforms.params1.z, 8.0F);
    const float d0 = sdf_continuous_squircle(local, half_size * 0.7F, radius);
    const float d1 = metal::length(local - sec_pos) - sec_r;
    const float2 csg = sdf_smin_cubic_blend(d0, d1, morph_k);
    const float px_w = swiftui_pixel_width(position);
    const float fill = sdf_aa_fill(csg.x, px_w);
    const float rim = sdf_aa_stroke(csg.x, metal::max(uniforms.params0.z, 1.0F), px_w);
    const half3 shape_rgb = metal::mix(half3(uniforms.primary.rgb), half3(uniforms.secondary.rgb), half(csg.y));
    const half shape_a = half(metal::saturate(fill + rim));
    const half4 shape = half4(shape_rgb * half(fill) + half3(1.0H) * half(rim * 0.35F) * shape_a, shape_a);
    return blend_normal_premul(current_color, shape);
}

[[stitchable]] half4 jump_flood_outline(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const half4 center = swiftui_sample_clamped(layer, position, bounds);
    const float max_dist = metal::clamp(uniforms.params0.x, 1.0F, 24.0F);
    const float stroke_w = metal::clamp(uniforms.params0.y, 0.5F, 8.0F);
    const float px_w = swiftui_pixel_width(position);
    float min_d = center.a > 0.5H ? 0.0F : max_dist;
    for (uint i = 0U; i < 12U; ++i) {
        const float angle = float(i) * (math_tau / 12.0F);
        float cs = 0.0F;
        const float sn = metal::sincos(angle, cs);
        for (uint step = 1U; step <= 3U; ++step) {
            const float d = (float(step) / 3.0F) * max_dist;
            const half a = swiftui_sample_clamped(layer, position + float2(cs, sn) * d, bounds).a;
            if (a > 0.5H) {
                min_d = metal::min(min_d, d);
                break;
            }
        }
    }
    const float outline = sdf_aa_stroke(min_d - stroke_w * 0.5F, stroke_w, px_w) * float(center.a < 0.5H);
    const half4 glow = premul_safe(half4(half3(uniforms.primary.rgb), half(outline * uniforms.primary.a)));
    return half4(center.rgb + glow.rgb * (1.0H - center.a), metal::max(center.a, glow.a));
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
    const float pattern = 0.5F + 0.5F * metal::sin(p.x * 3.1F + feed * 40.0F) * metal::cos(p.y * 3.1F - feed * 25.0F);
    const float band = metal::smoothstep(0.35F, 0.65F, pattern);
    const half3 rd_rgb = metal::mix(half3(uniforms.secondary.rgb), half3(uniforms.primary.rgb), half(band));
    return half4(metal::mix(current_color.rgb, rd_rgb, half(metal::saturate(uniforms.params0.z))), metal::max(current_color.a, half(uniforms.params0.z)));
}

[[stitchable]] half4 fluid_dust_veil(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float scale = metal::max(uniforms.params0.x, 2.0F);
    const float t = uniforms.time * uniforms.params0.y;
    const float eps = 0.02F;
    const float n_x1 = gradient_noise(2, float4((uv + float2(eps, 0.0F)) * scale, t, 0.0F), uniforms.seed);
    const float n_x0 = gradient_noise(2, float4((uv - float2(eps, 0.0F)) * scale, t, 0.0F), uniforms.seed);
    const float n_y1 = gradient_noise(2, float4((uv + float2(0.0F, eps)) * scale, t, 0.0F), uniforms.seed);
    const float n_y0 = gradient_noise(2, float4((uv - float2(0.0F, eps)) * scale, t, 0.0F), uniforms.seed);
    const float2 curl = float2(n_y1 - n_y0, -(n_x1 - n_x0)) / (2.0F * eps);
    const float2 advected = uv + curl * 0.015F;
    const float speck = metal::powr(metal::saturate(0.5F + 0.5F * gradient_noise(2, float4(advected * scale * 6.0F, t * 0.5F, 0.0F), uniforms.seed + 19U)), 6.0F);
    return half4(current_color.rgb + half3(uniforms.primary.rgb) * half(speck * uniforms.params0.z), metal::max(current_color.a, half(speck * uniforms.params0.z)));
}

[[stitchable]] half4 bokeh_particle_field(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const Swiftui_effect_uniforms uniforms = load_uniforms<Swiftui_effect_uniforms>(ptr, size);
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float count_scale = metal::clamp(uniforms.params0.x, 3.0F, 18.0F);
    const float radius = metal::clamp(uniforms.params0.y, 0.08F, 0.45F);
    const float t = uniforms.time * uniforms.params0.z;
    half3 bokeh = half3(0.0H);
    for (uint layer_i = 0U; layer_i < 2U; ++layer_i) {
        const float2 grid_uv = uv * (count_scale * (1.0F + 0.4F * float(layer_i))) + float2(t * (0.12F + 0.05F * float(layer_i)), -t * 0.08F);
        const int2 cell = int2(metal::floor(grid_uv));
        const float2 f = metal::fract(grid_uv) - 0.5F;
        const float4 draw = unit_draws(uint4(pcg3d(uint3(as_type<uint2>(cell), uniforms.seed + layer_i * 13U)), 0U));
        if (draw.x > 0.65F) {
            const float2 center_off = (draw.yz - 0.5F) * 0.45F;
            const float d = metal::length(f - center_off);
            const float orb = metal::smoothstep(radius, radius * 0.7F, d) * (0.4F + 0.6F * metal::smoothstep(0.0F, radius, d));
            bokeh += metal::mix(half3(uniforms.secondary.rgb), half3(uniforms.primary.rgb), half(draw.w)) * half(orb * 0.35F);
        }
    }
    return half4(current_color.rgb + bokeh, metal::max(current_color.a, half(metal::max3(bokeh.r, bokeh.g, bokeh.b))));
}
