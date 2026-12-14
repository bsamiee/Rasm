#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/light.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/primitives.h"
#include "surface.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant metal::float2x2 eighth_turn(float2(M_SQRT1_2_F), float2(-M_SQRT1_2_F, M_SQRT1_2_F));

// --- [MODELS] --------------------------------------------------------------------------

struct Bloom {
    shader_bloom record;

    auto operator()(const Layer_site at) const -> half4 {
        const auto gather = [&](const float2 heading, const float index) {
            const float reach = record.radius * metal::sqrt((index + 0.5F) / record.taps);
            const float3 tap = float3(at.tap(heading * reach).rgb);
            const float luma = rec709_luma(tap);
            return float4(tap * (soft_knee(luma, record.threshold, record.knee) / metal::max(luma, 1e-4F)), 1.0F) / (1.0F + 0.15F * reach);
        };
        const float4 bloom = record.intensity > 0.0F ? radial_sum(float4(0.0F), dithered_bearing(at.site.position), math_golden_angle, record.taps, gather) : float4(float3(0.0F), 1.0F);
        return screen_emission(at.center(), half3(at.site.straight(0U).rgb * (bloom.rgb / bloom.a * record.intensity)));
    }
};

struct Lens_flare {
    shader_lens_flare record;

    auto operator()(const Site at) const -> half4 {
        const float2 uv = at.uv();
        const float2 delta = metal::abs(uv - record.origin);
        const float dist = metal::length(delta);
        const float ring = (dist - 0.32F) * 16.0F;
        const float3 core_streak_halo = metal::exp(-float3(dist * 10.0F, metal::dot(delta, float2(3.5F / record.streak, 42.0F)), ring * ring));
        const auto apart = [&](const float along) { return metal::distance(uv, metal::mix(record.origin, 1.0F - record.origin, along)); };
        const float2 ghosts = 1.0F - metal::smoothstep(float2(0.04F, 0.02F), float2(0.16F, 0.12F), float2(apart(0.35F), apart(0.72F)));
        const float3 lit = at.straight(0U).rgb * metal::dot(core_streak_halo, float3(1.0F, 1.0F, 0.25F)) + at.straight(1U).rgb * metal::dot(ghosts, float2(0.35F, 0.25F));
        return screen_emission(at.color, half3(lit * record.intensity));
    }
};

struct God_rays {
    shader_god_rays record;

    auto operator()(const Layer_site at) const -> half4 {
        const float2 stride = (at.site.position - at.site.bounds.xy - at.site.bounds.zw * record.origin) * (record.density / float(record.steps));
        const float jitter = ign_dither(at.site.position);
        const auto marched = [&](const auto& self, const float3 beyond, const uint step) -> float3 {
            const float3 light = float3(at.tap(-stride * (float(step) + jitter)).rgb) + record.decay * beyond;
            return step > 1U ? self(self, light, step - 1U) : light;
        };
        return screen_emission(at.center(), half3(at.site.straight(0U).rgb * (record.weight * marched(marched, float3(0.0F), record.steps))));
    }
};

struct Rim_light {
    shader_rim_light record;

    auto operator()(const Layer_site at) const -> half4 {
        const half4 center = at.center();
        const auto rimmed = [&] {
            const auto alpha = [&](const float2 offset) { return float(at.tap(offset).a); };
            const float2 grad = -central_difference(alpha, float2(0.0F), record.width);
            const float edge = metal::saturate(metal::length(grad));
            const float facing = metal::saturate(metal::dot(safe_normalize(grad), record.facing));
            const float rim = metal::saturate(0.5F + 0.5F * erfinv(metal::clamp(metal::fma(edge, 1.9F, -0.95F), -0.98F, 0.98F))) * facing;
            return screen_surface(center, half3(at.site.straight(0U).rgb) * half(rim * record.intensity));
        };
        return center.a < 1e-4H ? center : rimmed();
    }
};

struct Layer_styles {
    shader_layer_styles record;

    auto enabled(const shader_layer_effect_flags flags) const -> bool { return (record.flags & flags) != 0U; }

    auto operator()(const Layer_site at) const -> half4 {
        const half4 center = at.center();
        const half inside = center.a;
        const auto alpha = [&](const float2 offset) { return at.tap(offset).a; };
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
        const half4 drop = enabled(shader_layer_effect_flags_drop_shadow) && inside < 1.0H ? at.site.colors[0] * coverage(-record.drop_shadow_offset, record.drop_shadow_radius) : half4(0.0H);
        const half4 outer = enabled(shader_layer_effect_flags_outer_glow) && inside < 1.0H ? at.site.colors[2] * metal::max(edge(record.outer_glow_radius).x - inside, 0.0H) : half4(0.0H);
        const auto details = [&] {
            const bool has_inner_shadow = enabled(shader_layer_effect_flags_inner_shadow);
            const bool has_satin = enabled(shader_layer_effect_flags_satin);
            const half shifted = has_inner_shadow || has_satin ? coverage(-record.inner_shadow_offset, record.inner_shadow_radius) : 0.0H;
            const half4 inset = has_inner_shadow ? at.site.colors[1] * (1.0H - shifted) : half4(0.0H);
            const half4 satin = has_satin ? at.site.colors[1] * metal::abs(shifted - coverage(record.inner_shadow_offset, record.inner_shadow_radius)) : half4(0.0H);
            const half4 glow = enabled(shader_layer_effect_flags_inner_glow) ? at.site.colors[3] * metal::max(inside - edge(record.inner_glow_radius).y, 0.0H) : half4(0.0H);
            const auto raised = [&] {
                const half lighting = alpha(float2(record.bevel_depth)) - alpha(float2(-record.bevel_depth));
                return at.site.colors[lighting >= 0.0H ? 5U : 6U] * metal::abs(lighting);
            };
            const half4 bevel = enabled(shader_layer_effect_flags_bevel) ? raised() : half4(0.0H);
            const half4 lit = blend_normal_premul(blend_normal_premul(blend_normal_premul(inset, glow), satin), bevel);
            return half4(lit.rgb * inside + center.rgb * (1.0H - lit.a), inside);
        };
        const auto outline = [&] {
            const half2 reach = edge(record.stroke_width * (record.stroke_position == shader_stroke_position_center ? 0.5F : 1.0F));
            const half outer_stroke = record.stroke_position == shader_stroke_position_inside ? 0.0H : metal::max(reach.x - inside, 0.0H);
            const half inner_stroke = record.stroke_position == shader_stroke_position_outside ? 0.0H : metal::max(inside - reach.y, 0.0H);
            return at.site.colors[4] * metal::saturate(outer_stroke + inner_stroke);
        };
        const half4 styled = blend_normal_premul(blend_normal_premul(drop, outer), inside > 0.0H ? details() : center);
        return enabled(shader_layer_effect_flags_stroke) ? blend_normal_premul(styled, outline()) : styled;
    }
};

struct Backlit_tile {
    shader_backlit_tile record;

    auto operator()(const Site at) const -> half4 {
        const float2 half_size = at.half_size();
        const float radius = metal::max(record.radius, metal::min(half_size.x, half_size.y) * 0.42F);
        const float d = sdf_continuous_squircle(at.centered(), half_size * 0.92F, radius);
        const float glow = metal::exp(-metal::max(d, 0.0F) / record.falloff) * record.strength;
        const half4 tile = at.colors[1] * half(sdf_aa_fill(d, at.pixel));
        const half4 lit = screen_emission(tile, at.colors[0].rgb * half(glow + sdf_aa_stroke(d, 1.25F, at.pixel) * 0.5F));
        return blend_normal_premul(lit, at.color);
    }
};

struct Ambient_wash {
    shader_ambient_wash record;

    auto operator()(const Site at) const -> half4 {
        const float2 phase = at.uv() * M_PI_F + record.phase * float2(1.0F, -0.7F);
        const half share = half(0.5F + 0.25F * (metal::sin(phase.x) + metal::cos(phase.y)));
        const half3 wash = metal::mix(half3(at.straight(0U).rgb), half3(at.straight(1U).rgb), share);
        return blend_normal_premul(at.color, premultiply(half4(metal::saturate(wash), half(record.opacity))));
    }
};

struct Radiance {
    shader_radiance record;

    auto operator()(const Layer_site at) const -> half4 {
        const auto marched = [&](const auto& self, const float2 ray, const uint step) -> float3 {
            constexpr uint steps = 4U;
            const float dist = float(step) / float(steps) * record.reach;
            const half4 tap = at.tap(ray * dist);
            const float excess = float(rec709_luma(tap.rgb)) - record.threshold;
            const bool lit = excess > 0.0F && tap.a > 0.05H;
            const float3 light = lit ? float3(tap.rgb) * (excess / (1.0F + 0.08F * dist)) : float3(0.0F);
            return lit || step == steps ? light : self(self, ray, step + 1U);
        };
        const auto traced = [&](const float2 ray, const float) { return marched(marched, ray, 1U); };
        const float3 gathered = radial_sum(float3(0.0F), dithered_bearing(at.site.position), M_PI_4_F, 8.0F, traced) / 8.0F;
        return screen_emission(at.center(), half3(gathered * record.intensity));
    }
};

struct Indirect_light {
    shader_indirect_light record;

    auto operator()(const Layer_site at) const -> half4 {
        const half4 base = at.center();
        const float2 heading = dithered_bearing(at.site.position) * record.radius;
        const auto traced = [&](const float2 ray) {
            const half4 tap = at.tap(ray);
            const float rise = float(rec709_luma(tap.rgb)) - float(rec709_luma(base.rgb));
            return float4(float3(tap.rgb) * metal::max(rise, 0.0F), metal::saturate(float(tap.a) - float(base.a) - rise * 0.5F));
        };
        const auto gathered = [&](const auto... axis) { return (... + (traced(axis) + traced(-axis))) / float(2U * sizeof...(axis)); };
        const float2 tilted = eighth_turn * heading;
        const float4 light = gathered(heading, tilted, float2(-heading.y, heading.x), float2(-tilted.y, tilted.x));
        const half4 occluded = half4(base.rgb * half(metal::saturate(1.0F - light.a * record.occlusion)), base.a);
        return screen_surface(occluded, half3(light.rgb * record.bounce));
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template [[host_name("bloom")]] [[stitchable]] decltype(layer_effect<Bloom>) layer_effect<Bloom>;
template [[host_name("image_bloom")]] [[kernel]] decltype(image_effect<Bloom>) image_effect<Bloom>;
template [[host_name("lens_flare")]] [[stitchable]] decltype(color_effect<Lens_flare>) color_effect<Lens_flare>;
template [[host_name("image_lens_flare")]] [[kernel]] decltype(image_effect<Lens_flare>) image_effect<Lens_flare>;
template [[host_name("god_rays")]] [[stitchable]] decltype(layer_effect<God_rays>) layer_effect<God_rays>;
template [[host_name("image_god_rays")]] [[kernel]] decltype(image_effect<God_rays>) image_effect<God_rays>;
template [[host_name("rim_light")]] [[stitchable]] decltype(layer_effect<Rim_light>) layer_effect<Rim_light>;
template [[host_name("image_rim_light")]] [[kernel]] decltype(image_effect<Rim_light>) image_effect<Rim_light>;
template [[host_name("layer_styles")]] [[stitchable]] decltype(layer_effect<Layer_styles>) layer_effect<Layer_styles>;
template [[host_name("backlit_tile")]] [[stitchable]] decltype(color_effect<Backlit_tile>) color_effect<Backlit_tile>;
template [[host_name("image_backlit_tile")]] [[kernel]] decltype(image_effect<Backlit_tile>) image_effect<Backlit_tile>;
template [[host_name("ambient_wash")]] [[stitchable]] decltype(color_effect<Ambient_wash>) color_effect<Ambient_wash>;
template [[host_name("image_ambient_wash")]] [[kernel]] decltype(image_effect<Ambient_wash>) image_effect<Ambient_wash>;
template [[host_name("radiance")]] [[stitchable]] decltype(layer_effect<Radiance>) layer_effect<Radiance>;
template [[host_name("image_radiance")]] [[kernel]] decltype(image_effect<Radiance>) image_effect<Radiance>;
template [[host_name("indirect_light")]] [[stitchable]] decltype(layer_effect<Indirect_light>) layer_effect<Indirect_light>;
template [[host_name("image_indirect_light")]] [[kernel]] decltype(image_effect<Indirect_light>) image_effect<Indirect_light>;
