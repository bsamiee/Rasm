#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "effects.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/primitives.h"
#include "surface.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Surface_finish_kind : uint {
    foil,
    glitter,
    coat,
    sweep,
    glare,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant metal::float2x2 eighth_turn(float2(M_SQRT1_2_F), float2(-M_SQRT1_2_F, M_SQRT1_2_F));

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto foil_finish(const float2 uv, const half4 current_color, const shader_effect_uniforms uniforms, const half4 arg_primary) -> half4 {
#pragma METAL fp math_mode(fast)
    const float4 primary = unpremultiply(float4(arg_primary));
    const auto foiled = [&]() -> half4 {
        const auto [tilt_x, tilt_y, intensity] = uniforms.params0.xyw;
        const float scale = uniforms.params0.z;
        const float2 local = uv - 0.5F;
        const auto cracked = [](const Noise_sample first, const Noise_sample second) { return first.site.x * 0.5F + (second.value - first.value); };
        const auto spiral = [&] {
            const float radius = metal::fast::length(local * float2(1.0F, 1.65F));
            const float angle = metal::precise::atan2(local.y * 1.65F, local.x);
            return 0.3F * metal::cos(angle * 3.0F + metal::log2(metal::max(radius, 0.015F)) * 2.0F * scale) * metal::fast::exp(-3.0F * radius);
        };
        const auto flare = [&] {
            const float angle = metal::precise::atan2(local.y, local.x);
            return 0.44F * metal::cos(24.0F * angle) * metal::smoothstep(0.0F, 0.1F, metal::fast::length(local));
        };
        const auto galaxy = [&] {
            const float2 star_field = uv * (18.0F * scale);
            const float star = metal::smoothstep(0.96F, 1.0F, cell_draws(star_field, uniforms.seed).x);
            const float core = metal::max(1.0F - 3.0F * metal::fast::length(metal::fract(star_field) - 0.5F), 0.0F);
            return 0.22F * gradient_noise(uv * 4.0F * scale, uniforms.seed) + 0.55F * star * core;
        };
        const float depth = uniforms.params1.y;
        const float relief = depth == 0.0F         ? 0.0F
                             : uniforms.mode == 1U ? 0.25F * metal::fast::sin(uv.x * 24.0F * scale) * metal::fast::cos(uv.y * 24.0F * scale)
                             : uniforms.mode == 2U ? 0.35F * gradient_noise(uv * 6.0F * scale, uniforms.seed)
                             : uniforms.mode == 3U ? cell_ranked(2, float4(uv * 5.0F * scale, 0.0F, 0.0F), 2.0F, 1.0F, uniforms.seed, cracked)
                             : uniforms.mode == 4U ? galaxy()
                             : uniforms.mode == 5U ? spiral()
                             : uniforms.mode == 6U ? flare()
                                                   : 0.0F;
        const float phase = metal::dot(local, float2(tilt_x, tilt_y)) * scale + uniforms.time + relief * depth;
        const half3 foil = foil_interference(half(phase), half(uniforms.params1.x)) * half3(primary.rgb) * half(intensity * primary.a);
        return screen_surface(current_color, foil);
    };
    return current_color.a < 1e-4H || uniforms.params0.w <= 0.0F ? current_color : foiled();
}

static inline auto glitter_finish(const float2 uv, const half4 current_color, const shader_effect_uniforms uniforms, const half4 arg_primary) -> half4 {
#pragma METAL fp math_mode(fast)
    const float4 primary = unpremultiply(float4(arg_primary));
    const float2 scaled = uv * uniforms.params0.x;
    const float3 draw = unit_draws(pcg(uint3(as_type<uint2>(int2(metal::floor(scaled))), uniforms.seed + 17U)));
    const float align = metal::saturate(1.0F - metal::fast::distance((draw.yz - 0.5F) * 2.0F, uniforms.params0.zw));
    const float sparkle = align * align * align * align * (1.0F - metal::smoothstep(0.08F, 0.45F, metal::fast::length(metal::fract(scaled) - 0.5F)));
    const half glint = half(metal::select(sparkle, 0.0F, draw.x < uniforms.params0.y));
    return screen_surface(current_color, half3(primary.rgb) * (glint * half(primary.a)));
}

static inline auto coat_finish(const float2 uv, const half4 current_color, const shader_effect_uniforms uniforms, const half4 arg_primary, const half4 arg_secondary) -> half4 {
#pragma METAL fp math_mode(fast)
    const float4 primary = unpremultiply(float4(arg_primary));
    const float4 secondary = unpremultiply(float4(arg_secondary));
    const auto coated = [&]() -> half4 {
        const auto [roughness, metalness, brush] = uniforms.params0.xyz;
        const float grain = brush > 0.0F ? gradient_noise(2, float4(uv * float2(180.0F, 12.0F), 0.0F, 0.0F), uniforms.seed) * brush : 0.0F;
        const float cos_theta = metal::saturate(1.0F - metal::fast::length(uv - uniforms.params1.xy + float2(grain * 0.125F, 0.0F)));
        const half shine = half(fresnel_schlick(cos_theta, 0.85F) + metal::fast::powr(cos_theta, metal::mix(64.0F, 4.0F, roughness)));
        const half3 tint = metal::mix(half3(1.0H), half3(primary.rgb), half(metalness * primary.a));
        const half4 tinted = half4(current_color.rgb * tint, current_color.a);
        return screen_surface(tinted, half3(secondary.rgb) * (shine * half(0.45F * secondary.a)));
    };
    return current_color.a < 1e-4H ? current_color : coated();
}

static inline auto sweep_finish(const float2 uv, const half4 current_color, const shader_effect_uniforms uniforms, const half4 arg_primary) -> half4 {
#pragma METAL fp math_mode(fast)
    const float4 primary = unpremultiply(float4(arg_primary));
    const half band = half(specular_sweep_band(uv, uniforms.params0.xy, uniforms.params0.z, uniforms.params0.w));
    const half3 light = half3(primary.rgb) * (band * half(uniforms.params1.x * primary.a));
    return screen_surface(current_color, light);
}

static inline auto glare_finish(const float2 delta, const half4 current_color, const shader_effect_uniforms uniforms, const half4 arg_primary) -> half4 {
    const auto [radius, intensity] = uniforms.params0.zw;
    const float2 distance = delta / metal::max(radius, FLT_MIN);
    const float gain = radius > 0.0F ? intensity * (1.0F - metal::smoothstep(0.0F, 1.0F, metal::length_squared(distance))) : 0.0F;
    return screen_surface(current_color, arg_primary.rgb * half(gain));
}

static inline auto coated_color(
    const Surface_finish_kind kind, const float2 uv, const float2 extent, const half4 current_color, const shader_effect_uniforms uniforms, const half4 primary, const half4 secondary) -> half4 {
    switch (kind) {
    case Surface_finish_kind::foil:
        return foil_finish(uv, current_color, uniforms, primary);
    case Surface_finish_kind::glitter:
        return glitter_finish(uv, current_color, uniforms, primary);
    case Surface_finish_kind::coat:
        return coat_finish(uv, current_color, uniforms, primary, secondary);
    case Surface_finish_kind::sweep:
        return sweep_finish(uv, current_color, uniforms, primary);
    case Surface_finish_kind::glare:
        return glare_finish((uv - uniforms.params0.xy) * extent, current_color, uniforms, primary);
    }
    return current_color;
}

static inline auto masked_finish(
    const float2 uv, const float2 extent, const half4 current_color, const device void* const ptr, const int size, const half4 primary, const half4 secondary, const float kind, const float coverage)
    -> half4 {
    const auto mixed = [&]() {
        const auto result = coated_color(Surface_finish_kind(uint(kind)), uv, extent, current_color, load_uniforms<shader_effect_uniforms>(ptr, size), primary, secondary);
        return coverage >= 1.0F ? result : half4(half3(metal::mix(float3(current_color.rgb), float3(result.rgb), coverage)), current_color.a);
    };
    return coverage > 0.0F ? mixed() : current_color;
}

[[stitchable]] half4 surface_finish(const float2 position,
    const half4 current_color,
    const float4 bounds,
    const device void* const ptr,
    const int size,
    const half4 primary,
    const half4 secondary,
    const float kind,
    const float4 shape,
    const float4 control) {
    return masked_finish(swiftui_normalized_uv(position, bounds), bounds.zw, current_color, ptr, size, primary, secondary, kind, analytic_coverage(position, bounds, shape, control));
}

[[stitchable]] half4 image_surface_finish(const float2 position,
    const half4 current_color,
    const float4 bounds,
    const device void* const ptr,
    const int size,
    const half4 primary,
    const half4 secondary,
    const float kind,
    const float4,
    const float4 control,
    const metal::texture2d<half> image) {
    const float2 uv = swiftui_normalized_uv(position, bounds);
    return masked_finish(uv, bounds.zw, current_color, ptr, size, primary, secondary, kind, texture_coverage(uv, bounds.zw, control, image));
}

[[stitchable]] half4 iridescent_foil(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size, const half4 primary) {
    return foil_finish(swiftui_normalized_uv(position, bounds), current_color, load_uniforms<shader_effect_uniforms>(ptr, size), primary);
}

[[stitchable]] half4 micro_glitter(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size, const half4 primary) {
    return glitter_finish(swiftui_normalized_uv(position, bounds), current_color, load_uniforms<shader_effect_uniforms>(ptr, size), primary);
}

[[stitchable]] half4 metallic_coat(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size, const half4 primary, const half4 secondary) {
    return coat_finish(swiftui_normalized_uv(position, bounds), current_color, load_uniforms<shader_effect_uniforms>(ptr, size), primary, secondary);
}

[[stitchable]] half4 specular_sweep(const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size, const half4 primary) {
    return sweep_finish(swiftui_normalized_uv(position, bounds), current_color, load_uniforms<shader_effect_uniforms>(ptr, size), primary);
}

[[stitchable]] half4 physical_bloom(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary) {
#pragma METAL fp math_mode(fast)
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const float intensity = uniforms.params0.y;
    const metal::float2x2 golden = rotation(math_golden_angle);
    const uint taps = uint(metal::max(1.0F, uniforms.params1.x));
    const float threshold = uniforms.params0.x;
    const float knee = uniforms.params0.w;
    const float radius = metal::max(uniforms.params0.z, 1.0F);
    const auto gathered = [&](const auto& self, const float4 held, const float2 heading, const uint index) -> float4 {
        const float reach = radius * metal::fast::sqrt((float(index) + 0.5F) / float(taps));
        const float3 tap = float3(swiftui_sample_inside(layer, position + heading * reach, bounds).rgb);
        const float luma = rec709_luma(tap);
        const float excess = soft_knee(luma, threshold, knee);
        const float4 light = held + float4(tap * (excess / metal::max(luma, 1e-4F)), 1.0F) / (1.0F + 0.15F * reach);
        return index + 1U < taps ? self(self, light, golden * heading, index + 1U) : light;
    };
    const float4 bloom = intensity > 0.0F ? gathered(gathered, float4(0.0F), dithered_bearing(position), 0U) : float4(float3(0.0F), 1.0F);
    const half3 glow = half3(primary.rgb * (bloom.rgb / bloom.a * intensity));
    return screen_emission(swiftui_sample_inside(layer, position, bounds), glow);
}

[[stitchable]] half4 procedural_lens_flare(
    const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary, const half4 arg_secondary) {
#pragma METAL fp math_mode(fast)
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const float4 secondary = unpremultiply(float4(arg_secondary));
    const float2 uv = swiftui_normalized_uv(position, bounds);
    const float2 light_uv = uniforms.params0.xy;
    const float2 delta = metal::abs(uv - light_uv);
    const float dist = metal::fast::length(delta);
    const float ring = (dist - 0.32F) * 16.0F;
    const float3 core_streak_halo = metal::fast::exp(-float3(dist * 10.0F, metal::dot(delta, float2(3.5F / uniforms.params0.w, 42.0F)), ring * ring));
    const auto apart = [&](const float along) { return metal::fast::distance(uv, metal::mix(light_uv, 1.0F - light_uv, along)); };
    const float2 ghosts = 1.0F - metal::smoothstep(float2(0.04F, 0.02F), float2(0.16F, 0.12F), float2(apart(0.35F), apart(0.72F)));
    const float3 lit = primary.rgb * metal::dot(core_streak_halo, float3(1.0F, 1.0F, 0.25F)) + secondary.rgb * metal::dot(ghosts, float2(0.35F, 0.25F));
    return screen_emission(current_color, half3(lit * uniforms.params0.z));
}

[[stitchable]] half4 volumetric_god_rays(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary) {
#pragma METAL fp math_mode(fast)
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const uint steps = uint(metal::max(1.0F, uniforms.params1.y));
    const float2 stride = (position - bounds.xy - bounds.zw * uniforms.params0.xy) * (uniforms.params0.z / float(steps));
    const float jitter = ign_dither(position);
    const auto marched = [&](const auto& self, const float3 beyond, const uint step) -> float3 {
        const float3 light = float3(swiftui_sample_inside(layer, position - stride * (float(step) + jitter), bounds).rgb) + uniforms.params0.w * beyond;
        return step > 1U ? self(self, light, step - 1U) : light;
    };
    const half3 rays = half3(primary.rgb * (uniforms.params1.x * marched(marched, float3(0.0F), steps)));
    return screen_emission(swiftui_sample_inside(layer, position, bounds), rays);
}

[[stitchable]] half4 subject_rim_light(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary) {
#pragma METAL fp math_mode(fast)
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const half4 center = swiftui_sample_inside(layer, position, bounds);
    const auto rimmed = [&]() -> half4 {
        const auto [width, intensity] = uniforms.params0.xw;
        const float2 reach = float2(metal::max(width, 1.0F), 0.0F);
        const auto alpha = [&](const float2 offset) { return float(swiftui_sample_inside(layer, position + offset, bounds).a); };
        const float2 grad = float2(alpha(-reach.xy) - alpha(reach.xy), alpha(-reach.yx) - alpha(reach.yx));
        const float edge = metal::saturate(metal::fast::length(grad));
        const float facing = metal::saturate(metal::dot(safe_normalize(grad), uniforms.params0.yz));
        const float rim = metal::saturate(0.5F + 0.5F * erfinv(metal::clamp(metal::fma(edge, 1.9F, -0.95F), -0.98F, 0.98F))) * facing;
        return screen_surface(center, half3(primary.rgb) * half(rim * intensity));
    };
    return center.a < 1e-4H ? center : rimmed();
}

[[stitchable]] half4 layer_styles_sdf(const float2 position,
    const SwiftUI::Layer layer,
    const float4 bounds,
    const device void* const ptr,
    const int size,
    const half4 shadow_tone,
    const half4 inset_tone,
    const half4 outer_tone,
    const half4 inner_tone,
    const half4 stroke_tone,
    const half4 highlight,
    const half4 shade) {
#pragma METAL fp math_mode(fast)
    const auto u = load_uniforms<shader_layer_effect_uniforms>(ptr, size);
    const auto tap = tapped(layer, position, bounds);
    const half4 center = tap(float2(0.0F));
    const half inside = center.a;
    const auto alpha = [&](const float2 offset) { return tap(offset).a; };
    const auto enabled = [&](const shader_layer_effect_flags flags) { return (u.flags & flags) != 0U; };
    const auto ring = [&](const float2 offset, const float radius) {
        const float2 x = float2(radius, 0.0F);
        return half4(alpha(offset + x.xy), alpha(offset - x.xy), alpha(offset + x.yx), alpha(offset - x.yx));
    };
    const auto coverage = [&](const float2 offset, const float radius) {
        return radius > 0.0F ? (metal::dot(ring(offset, radius * 0.707F), half4(1.0H)) + 2.0H * alpha(offset)) / 6.0H : alpha(offset);
    };
    const auto edge = [&](const float radius) {
        const half4 samples = ring(float2(0.0F), radius);
        return half2(metal::max(metal::max(samples.x, samples.y), metal::max(samples.z, samples.w)), metal::min(metal::min(samples.x, samples.y), metal::min(samples.z, samples.w)));
    };
    const half4 drop = enabled(shader_layer_effect_flags_drop_shadow) ? shadow_tone * coverage(-u.drop_shadow_offset, u.drop_shadow_radius) : half4(0.0H);
    const half4 outer = enabled(shader_layer_effect_flags_outer_glow) && inside < 1.0H ? outer_tone * metal::max(edge(u.outer_glow_radius).x - inside, 0.0H) : half4(0.0H);
    const half4 backdrop = blend_normal_premul(drop, outer);
    const auto details = [&] {
        const bool has_inner_shadow = enabled(shader_layer_effect_flags_inner_shadow);
        const bool has_satin = enabled(shader_layer_effect_flags_satin);
        const half shifted = has_inner_shadow || has_satin ? coverage(-u.inner_shadow_offset, u.inner_shadow_radius) : 0.0H;
        const half4 inset = has_inner_shadow ? inset_tone * (1.0H - shifted) : half4(0.0H);
        const half4 satin = has_satin ? inset_tone * metal::abs(shifted - coverage(u.inner_shadow_offset, u.inner_shadow_radius)) : half4(0.0H);
        const half4 glow = enabled(shader_layer_effect_flags_inner_glow) ? inner_tone * metal::max(inside - edge(u.inner_glow_radius).y, 0.0H) : half4(0.0H);
        const auto raised = [&] {
            const half2 gradient = half2(alpha(float2(-u.bevel_depth)), alpha(float2(u.bevel_depth)));
            const half lighting = gradient.y - gradient.x;
            return (lighting >= 0.0H ? highlight : shade) * metal::abs(lighting);
        };
        const half4 bevel = enabled(shader_layer_effect_flags_bevel) ? raised() : half4(0.0H);
        const half4 lit = blend_normal_premul(blend_normal_premul(blend_normal_premul(inset, glow), satin), bevel);
        return half4(lit.rgb * inside + center.rgb * (1.0H - lit.a), inside);
    };
    const auto outline = [&] {
        const half2 reach = edge(u.stroke_width * (u.stroke_position == shader_stroke_position_center ? 0.5F : 1.0F));
        const half outer_stroke = u.stroke_position == shader_stroke_position_inside ? 0.0H : metal::max(reach.x - inside, 0.0H);
        const half inner_stroke = u.stroke_position == shader_stroke_position_outside ? 0.0H : metal::max(inside - reach.y, 0.0H);
        return stroke_tone * metal::saturate(outer_stroke + inner_stroke);
    };
    const half4 styled = blend_normal_premul(backdrop, inside > 0.0H ? details() : center);
    return enabled(shader_layer_effect_flags_stroke) ? blend_normal_premul(styled, outline()) : styled;
}

[[stitchable]] half4 backlit_icon_tile(
    const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary, const half4 arg_secondary) {
#pragma METAL fp math_mode(fast)
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const float4 secondary = unpremultiply(float4(arg_secondary));
    const float2 half_size = swiftui_rect_half_size(bounds);
    const float radius = metal::max(uniforms.params0.x, metal::min(half_size.x, half_size.y) * 0.42F);
    const float d = sdf_continuous_squircle(position - swiftui_rect_center(bounds), half_size * 0.92F, radius);
    const float px_w = swiftui_pixel_width(position);
    const float glow = metal::fast::exp(-metal::max(d, 0.0F) / metal::max(uniforms.params0.y, 4.0F)) * uniforms.params0.z;
    const float rim = sdf_aa_stroke(d, 1.25F, px_w);
    const half4 tile = premultiply(half4(secondary), half(sdf_aa_fill(d, px_w)));
    const half4 lit = screen_emission(tile, half3(primary.rgb) * half(primary.a * (glow + rim * 0.5F)));
    return blend_normal_premul(lit, current_color);
}

[[stitchable]] half4 ambient_wash_mesh(
    const float2 position, const half4 current_color, const float4 bounds, const device void* const ptr, const int size, const half4 arg_primary, const half4 arg_secondary) {
#pragma METAL fp math_mode(fast)
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const float4 primary = unpremultiply(float4(arg_primary));
    const float4 secondary = unpremultiply(float4(arg_secondary));
    const float2 phase = swiftui_normalized_uv(position, bounds) * M_PI_F + uniforms.time * uniforms.params0.x * float2(1.0F, -0.7F);
    const half share = half(0.5F + 0.25F * (metal::fast::sin(phase.x) + metal::fast::cos(phase.y)));
    const half3 wash = metal::mix(half3(primary.rgb), half3(secondary.rgb), share);
    return blend_normal_premul(current_color, premultiply(half4(metal::saturate(wash), half(metal::saturate(uniforms.params0.y)))));
}

[[stitchable]] half4 radiance_cascades_gi(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const auto marched = [&](const auto& self, const float2 ray, const uint step) -> float3 {
        constexpr uint steps = 4U;
        const float dist = float(step) / float(steps) * metal::max(uniforms.params0.x, 4.0F);
        const half4 tap = swiftui_sample_inside(layer, position + ray * dist, bounds);
        const float excess = float(rec709_luma(tap.rgb)) - uniforms.params0.z;
        const bool lit = excess > 0.0F && tap.a > 0.05H;
        const float3 light = metal::select(float3(0.0F), float3(tap.rgb) * (excess / (1.0F + 0.08F * dist)), bool3(lit));
        return lit || step == steps ? light : self(self, ray, step + 1U);
    };
    const auto gathered = [&](const auto& self, const float3 sum, const float2 ray, const uint index) -> float3 {
        constexpr uint rays = 8U;
        const float3 next = sum + marched(marched, ray, 1U);
        return index + 1U < rays ? self(self, next, eighth_turn * ray, index + 1U) : next / float(rays);
    };
    const half3 gi = half3(gathered(gathered, float3(0.0F), dithered_bearing(position), 0U) * uniforms.params0.y);
    return screen_emission(swiftui_sample_inside(layer, position, bounds), gi);
}

[[stitchable]] half4 screen_space_indirect_lighting(const float2 position, const SwiftUI::Layer layer, const float4 bounds, const device void* const ptr, const int size) {
#pragma METAL fp math_mode(fast)
    const shader_effect_uniforms uniforms = load_uniforms<shader_effect_uniforms>(ptr, size);
    const half4 base = swiftui_sample_inside(layer, position, bounds);
    const float2 heading = dithered_bearing(position) * metal::max(uniforms.params0.x, 2.0F);
    const auto traced = [&](const float2 ray) -> float4 {
        const half4 tap = swiftui_sample_inside(layer, position + ray, bounds);
        const float rise = float(rec709_luma(tap.rgb)) - float(rec709_luma(base.rgb));
        return float4(float3(tap.rgb) * metal::max(rise, 0.0F), metal::saturate(float(tap.a) - float(base.a) - rise * 0.5F));
    };
    const auto gathered = [&](const auto... axis) { return (... + (traced(axis) + traced(-axis))) / float(2U * sizeof...(axis)); };
    const float2 tilted = eighth_turn * heading;
    const float4 light = gathered(heading, tilted, float2(-heading.y, heading.x), float2(-tilted.y, tilted.x));
    const half4 occluded = half4(base.rgb * half(metal::saturate(1.0F - light.a * uniforms.params0.y)), base.a);
    return screen_surface(occluded, half3(light.rgb * uniforms.params0.z));
}
