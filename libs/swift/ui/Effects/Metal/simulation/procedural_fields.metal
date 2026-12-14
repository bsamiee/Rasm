#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "graphics/effects/effects.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "surface.h"

#pragma METAL fp math_mode(relaxed)

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SHARED]

static inline auto veiled(const half4 base, const float3 color, const float opacity) -> half4 { return blend_normal_premul(base, premultiply(half4(metal::saturate(float4(color, opacity))))); }

static inline auto scattered(const float2 at, const uint field, const float jitter) -> float3 {
    const uint3 words = pcg(uint3(as_type<uint2>(int2(metal::floor(at))), field));
    const float4 draw = unit_draws(uint4(words, pcg(words).x));
    return float3(draw.x, metal::fast::length(metal::fract(at) - 0.5F - (draw.yz - 0.5F) * jitter), draw.w);
}

// --- [BACKDROPS]

[[stitchable]] half4 theme_backdrop(const float2 position, const half4, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary, const half4 arg_secondary) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const float4 secondary = unpremultiply(float4(arg_secondary));
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float haze = gradient_noise(uv * 2.2F + uniforms.time * uniforms.params0.x * float2(0.15F, -0.12F), uniforms.seed);
    const float glow = uniforms.params0.y * metal::fast::exp(-1.96F * metal::length_squared(uv - float2(0.5F, 0.35F))) + 0.06F + 0.06F * haze;
    return half4(half3(metal::saturate(metal::mix(secondary.rgb, primary.rgb, metal::saturate(glow)))), 1.0H);
}

[[stitchable]] half4 warp_starfield_nebula(
    const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary, const half4 arg_secondary) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const float4 secondary = unpremultiply(float4(arg_secondary));
    const float2 uv = swiftui_normalized_uv(position, bounds) - 0.5F;
    const float travel = uniforms.time * uniforms.params0.x;
    const auto star = [&](const uint layer) __attribute__((always_inline)) {
        const float depth = metal::fract(float(layer) / 3.0F + travel * 0.25F);
        const float2 at = uv * (uniforms.params0.y * (1.0F - 0.82F * depth)) + float2(19.3F, 7.1F) * float(layer);
        const auto [rank, reach] = scattered(at, uniforms.seed + layer * 41U, 0.5F).xy;
        return metal::select(0.0F, metal::smoothstep(0.18F, 0.01F, reach) * metal::fast::sinpi(depth), rank > 0.94F);
    };
    const float cloud = 0.5F + 0.5F * gradient_noise(uv * 3.5F + float2(travel * 0.1F, 0.0F), uniforms.seed + 5U);
    const float2 amounts = float2(star(0U) + star(1U) + star(2U), cloud * cloud * uniforms.params0.z) * float2(primary.a, secondary.a);
    return screen_emission(half4(current_color.rgb, 1.0H), half3(primary.rgb * amounts.x + secondary.rgb * amounts.y));
}

[[stitchable]] half4 volumetric_depth_fog(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const auto [density, scale, speed] = uniforms.params0.xyz;
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float2 wind = uniforms.time * speed * float2(1.0F, 0.4F);
    const float near = gradient_noise(uv * scale + wind, uniforms.seed);
    const float far = gradient_noise(uv * scale * 2.1F - float2(wind.x * 0.6F, 0.0F), uniforms.seed + 7U);
    const float depth = density * uv.y * metal::saturate(0.5F + 0.35F * near + 0.2F * far);
    return veiled(current_color, primary.rgb, primary.a * (1.0F - metal::fast::exp(-depth)));
}

[[stitchable]] half4 multi_basis_noise_field(
    const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary, const half4 arg_secondary) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const float4 secondary = unpremultiply(float4(arg_secondary));
    const auto [scale, speed, opacity] = uniforms.params0.xyz;
    const float2 at = swiftui_normalized_uv(position, bounds) * scale;
    const float phase = uniforms.time * speed;
    const auto ridge = [](const Noise_sample first, const Noise_sample second) { return metal::saturate(second.value - first.value); };
    const float level = uniforms.mode == 1U   ? cell_ranked(2, float4(at.x + phase * 0.2F, at.y, 0.0F, 0.0F), 2.0F, 1.0F, uniforms.seed, ridge)
                        : uniforms.mode == 2U ? 0.5F + 0.5F * metal::fast::sin((at.x + at.y) * M_PI_F + phase + 3.0F * gradient_noise(at, uniforms.seed))
                                              : 0.5F + 0.5F * gradient_noise(3, float4(at, phase, 0.0F), uniforms.seed);
    return veiled(current_color, metal::mix(secondary.rgb, primary.rgb, level), opacity);
}

[[stitchable]] half4 reaction_diffusion_pattern(
    const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary, const half4 arg_secondary) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const float4 secondary = unpremultiply(float4(arg_secondary));
    const auto [scale, feed, opacity] = uniforms.params0.xyz;
    const float2 at = swiftui_normalized_uv(position, bounds) * scale;
    const float drift = uniforms.time * 0.4F;
    const float2 warp = float2(gradient_noise(at + drift, uniforms.seed), gradient_noise(at + 13.7F - drift, uniforms.seed + 5U));
    const float ratio = metal::fast::sqrt(metal::max(uniforms.params1.x, 0.02F) / metal::max(uniforms.params1.y, 0.02F));
    const float kill = uniforms.params0.w;
    const float2 phase = at * (5.5F * ratio) + warp * (1.5F + 48.0F * feed) + float2(40.0F * feed, -25.0F * kill);
    const float edge = metal::saturate(12.0F * (kill - feed));
    const float band = metal::smoothstep(0.35F + 0.25F * edge, 0.65F + 0.25F * edge, 0.5F + 0.5F * metal::fast::sin(phase.x) * metal::fast::cos(phase.y));
    return veiled(current_color, metal::mix(secondary.rgb, primary.rgb, band), opacity);
}

// --- [LIGHTS]

[[stitchable]] half4 plasma_energy_field(
    const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary, const half4 arg_secondary) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const float4 secondary = unpremultiply(float4(arg_secondary));
    const auto [frequency, speed, intensity] = uniforms.params0.xyz;
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float4 waves = float4(uv, uv.x + uv.y, metal::fast::length(uv - 0.5F)) * frequency * float4(1.0F, 1.0F, 0.7F, 1.8F) + uniforms.time * speed * float4(1.0F, -0.8F, 1.3F, -1.6F);
    const float level = 0.5F + 0.5F * metal::fast::sin(metal::dot(metal::fast::sin(waves), float4(0.85F)));
    return screen_emission(current_color, half3(metal::mix(secondary.rgb, primary.rgb, level) * intensity));
}

[[stitchable]] half4 procedural_lightning_bolt(
    const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary, const half4 arg_secondary) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const float4 secondary = unpremultiply(float4(arg_secondary));
    const auto [jitter, thickness] = uniforms.params1.xy;
    const float2 from = swiftui_normalized_uv(position, bounds) - uniforms.params0.xy;
    const float2 axis = uniforms.params0.zw - uniforms.params0.xy;
    const float along = metal::saturate(metal::dot(from, axis) / metal::max(metal::length_squared(axis), 1e-4F));
    const float sway = gradient_noise(float2(along * 8.0F, uniforms.time * 6.0F), uniforms.seed) * jitter * metal::fast::sinpi(along);
    const float reach = metal::fast::length(from - axis * along - safe_normalize(float2(-axis.y, axis.x)) * sway) / thickness;
    return screen_emission(current_color, half3(primary.rgb * metal::fast::exp(-reach) + secondary.rgb * (0.45F * metal::fast::exp(-0.2F * reach))));
}

[[stitchable]] half4 fluid_dust_veil(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const auto [scale, speed, intensity] = uniforms.params0.xyz;
    const float2 at = swiftui_normalized_uv(position, bounds) * scale;
    const float drift = uniforms.time * speed;
    const auto stream = [&](const float2 point) { return gradient_noise(point, uniforms.seed); };
    const float2 slope = central_difference(stream, at + drift, 0.02F * scale);
    const float grain = metal::saturate(0.5F + 0.5F * gradient_noise(6.0F * (at + 0.375F * scale * float2(slope.y, -slope.x)) - drift * 0.5F, uniforms.seed + 19U));
    const float cubed = grain * grain * grain;
    return screen_emission(current_color, half3(primary.rgb * (cubed * cubed * intensity)));
}

[[stitchable]] half4 bokeh_particle_field(
    const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary, const half4 arg_secondary) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const float4 secondary = unpremultiply(float4(arg_secondary));
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const auto orb = [&](const uint layer) __attribute__((always_inline)) {
        const float radius = uniforms.params0.y;
        const float2 drift = uniforms.time * uniforms.params0.z * float2(0.12F + 0.05F * float(layer), -0.08F);
        const auto [rank, reach, shade] = scattered(uv * (uniforms.params0.x * (1.0F + 0.4F * float(layer))) + drift, uniforms.seed + layer * 13U, 0.45F);
        const float glow = metal::smoothstep(radius, radius * 0.7F, reach) * (0.14F + 0.21F * metal::smoothstep(0.0F, radius, reach));
        return metal::mix(secondary.rgb, primary.rgb, shade) * metal::select(0.0F, glow, rank > 0.65F);
    };
    return screen_emission(current_color, half3(orb(0U) + orb(1U)));
}

// --- [SHAPES]

[[stitchable]] half4 aa_pattern_grid(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const auto [spacing, stroke, radius] = uniforms.params0.xyz;
    const float2 cell = (position - bounds.xy) / spacing;
    const float2 offset = metal::abs(metal::fract(cell) - 0.5F) * spacing;
    const float pixel = swiftui_pixel_width(position);
    const float lines = sdf_aa_fill(metal::min(offset.x, offset.y) - stroke * 0.5F, pixel);
    const float dots = sdf_aa_fill(metal::fast::length(offset) - radius, pixel);
    const float checks = metal::select(0.25F, 1.0F, ((uint(cell.x) ^ uint(cell.y)) & 1U) == 0U);
    return veiled(current_color, primary.rgb, primary.a * float3(lines, dots, checks)[uniforms.mode]);
}

[[stitchable]] half4 sdf_shape_composer(
    const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary, const half4 arg_secondary) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const float4 secondary = unpremultiply(float4(arg_secondary));
    const auto [corner, smoothing, rim] = uniforms.params0.xyz;
    const float2 local = position - swiftui_rect_center(bounds);
    const float panel = sdf_continuous_squircle(local, swiftui_rect_half_size(bounds) * 0.7F, corner);
    const float disc = metal::fast::length(local - (uniforms.params1.xy - 0.5F) * bounds.zw) - uniforms.params1.z;
    const auto [distance, share] = sdf_smin_cubic_blend(panel, disc, smoothing);
    const float pixel = swiftui_pixel_width(position);
    const half4 filled = half4(half3(metal::saturate(metal::mix(primary.rgb, secondary.rgb, share))), 1.0H) * half(sdf_aa_fill(distance, pixel));
    return blend_normal_premul(current_color, screen_emission(filled, half3(half(0.35F * sdf_aa_stroke(distance, rim, pixel)))));
}

[[stitchable]] half4 jump_flood_outline(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary) {
    const auto uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const half4 center = swiftui_sample_inside(layer, position, bounds);
    const auto alpha = [&](const float2 offset) { return swiftui_sample_inside(layer, position + offset, bounds).a; };
    const auto turns = [&](const float2 spoke) __attribute__((always_inline)) { return half4(alpha(spoke), alpha(float2(-spoke.y, spoke.x)), alpha(-spoke), alpha(float2(spoke.y, -spoke.x))); };
    const auto ring = [&](const float radius) __attribute__((always_inline)) {
        constexpr float2 spoke = float2(0.8660254F, 0.5F);
        return metal::max3(turns(float2(radius, 0.0F)), turns(spoke * radius), turns(spoke.yx * radius));
    };
    const auto dilated = [&] {
        const float reach = metal::min(uniforms.params0.x, uniforms.params0.y);
        const half4 most = metal::max(ring(reach), ring(reach * 0.5F));
        return float(metal::max3(most.x, most.y, metal::max(most.z, most.w)));
    };
    return blend_normal_premul(veiled(half4(0.0H), primary.rgb, primary.a * (center.a < 1.0H ? dilated() : 0.0F)), center);
}
