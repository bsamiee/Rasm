#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/glass.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/primitives.h"
#include "surface.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Organic_glass {
    shader_organic_glass record;

    auto operator()(const Layer_site at) const -> half4 {
        const float2 half_size = at.site.half_size();
        const float min_side = metal::min(half_size.x, half_size.y);
        const float2 local = at.site.centered();
        const float2 drifted = float2(metal::cos(record.time * 1.4F), metal::sin(record.time * 1.1F)) * min_side * 0.35F;
        const float2 drop = record.pointed != 0U ? (record.pointer - 0.5F) * at.site.bounds.zw : drifted;
        const float body = sdf_continuous_squircle(local, half_size * 0.78F, min_side * 0.32F);
        const auto [d, share] = sdf_smin_cubic_blend(body, metal::length(local - drop) - min_side * record.droplet, record.smoothness);
        const float shadow = sdf_analytic_shadow(d - 2.0F, record.shadow);
        const float fill = sdf_aa_fill(d, metal::max(at.site.pixel, 1.0F));
        const float rim = metal::smoothstep(-min_side * 0.35F, 0.0F, d);
        const half sheen = half(sdf_aa_stroke(d, 1.5F, at.site.pixel) * 0.45F + rim * 0.18F);
        const float2 shift = safe_normalize(local - drop * share) * (rim * record.refraction);
        const half4 base = at.clamped(at.site.position);
        const half4 shadowed = blend_normal_premul(base, at.site.colors[1] * half(shadow));
        const auto lit = [&] { return screen_surface(blend_normal_premul(at.clamped(at.site.position - shift), at.site.colors[0]), half3(sheen)); };
        return fill > 0.0F ? metal::mix(shadowed, lit(), half(fill)) : shadow > 0.005F ? shadowed : base;
    }
};

struct Liquid_drops {
    shader_liquid_drops record;

    auto operator()(const Layer_site at) const -> half4 {
        const float4 tint = at.site.straight(0U);
        const float2 local = at.site.centered();
        const float min_side = metal::min(at.site.bounds.z, at.site.bounds.w) * 0.5F;
        const float radius = metal::min(record.radius, min_side * 0.5F);
        const float orbit = metal::min(record.orbit, min_side * 0.85F);
        const metal::float2x2 turn = rotation(record.time * 0.15F + math_tau / float(record.count));
        const auto merged = [&](const auto& self, const float3 held, const float2 heading, const uint index) -> float3 {
            const float2 delta = local - heading * orbit;
            const auto [nearest, share] = sdf_smin_cubic_blend(held.z, metal::length(delta) - radius, record.smoothness);
            const float3 state = float3(metal::mix(held.xy, safe_normalize(delta), share), nearest);
            return index > 1U ? self(self, state, turn * heading, index - 1U) : state;
        };
        const float3 drops = merged(merged, float3(0.0F, 0.0F, FLT_MAX), bearing(record.time * 0.9F), record.count);
        const float fill = sdf_aa_fill(drops.z, at.site.pixel);
        const half4 base = at.clamped(at.site.position);
        const auto lit = [&] {
            const float rim = metal::smoothstep(-radius * 0.8F, 0.0F, drops.z);
            const float light = fresnel_schlick(1.0F - rim, 0.04F) * tint.a + sdf_aa_stroke(drops.z, 1.0F, at.site.pixel) * 0.35F;
            const half4 refracted = at.clamped(at.site.position - drops.xy * (rim * radius * 0.55F * record.refraction));
            return screen_surface(refracted, half3(tint.rgb) * half(light));
        };
        return fill > 0.0F ? metal::mix(base, lit(), half(fill)) : base;
    }
};

struct Jelly {
    shader_jelly record;

    auto operator()(const Layer_site at) const -> half4 {
        const float4 tint = at.site.straight(0U);
        const float2 local = at.site.centered();
        const float2 extent = at.site.half_size() * 0.72F;
        const float2 inverse_stretch = 1.0F / (1.0F + record.squash * float2(1.0F, -0.5F));
        const auto edge = [&](const float2 point) { return sdf_rounded_box(point * inverse_stretch, extent, metal::min(extent.x, extent.y) * 0.35F); };
        const float rounding = metal::max(edge(local), 0.0F);
        const auto lit = [&] {
            constexpr float frequency = 0.08F;
            constexpr float reach = 0.6F;
            const float2 phase = local * frequency + record.time * float2(3.0F, -2.4F);
            const float2 sine = metal::sin(phase);
            const float2 cosine = metal::cos(phase);
            const float swell = 0.06F * record.thickness;
            const float2 profile = float2(rounding, metal::sqrt(4.0F - rounding * rounding));
            const float depth = record.thickness - swell * sine.x * cosine.y + profile.y;
            const float2 side = rounding > 0.0F ? central_difference(edge, local, reach) / (2.0F * reach) : float2(0.0F);
            const float2 ripple = swell * frequency * float2(cosine.x * cosine.y, -sine.x * sine.y);
            const float3 n = safe_normalize(float3(profile.x * side + profile.y * ripple, profile.y));
            const float3 absorb = metal::exp((tint.rgb - 1.0F) * (record.absorption * 2.0F * depth));
            const float spec = metal::powr(metal::saturate(metal::dot(n, safe_normalize(float3(-0.5F, -0.6F, 0.8F)))), 18.0F);
            const half4 refracted = at.clamped(at.site.position + n.xy * (record.thickness * 0.65F));
            const half alpha = metal::max(refracted.a, half(metal::saturate(tint.a)));
            return screen_surface(half4(metal::min(refracted.rgb * half3(absorb), half3(alpha)), alpha), at.site.colors[1].rgb * half(spec));
        };
        return rounding < 2.0F ? lit() : at.clamped(at.site.position);
    }
};

struct Caustics {
    shader_caustics record;

    auto operator()(const Layer_site at) const -> half4 {
        const float2 uv = at.site.uv() * record.scale;
        const auto octave = [&](const float2 level) {
            const float4 wave = gradient_noise_slope(float3(uv * level.x + record.drift * float2(0.4F, -0.35F), record.drift * 0.5F), 0U);
            return level.y * float3(wave.xy, metal::powr(1.0F - metal::saturate(metal::abs(wave.w)), 4.0F));
        };
        constexpr float2 ratio = float2(1.85F, 0.55F);
        const float3 waves = octave(float2(1.0F)) + octave(ratio) + octave(ratio * ratio) + octave(ratio * ratio * ratio);
        const half4 refracted = at.clamped(at.site.position + waves.xy * record.amplitude);
        return swiftui_contains(at.site.position, at.site.bounds) ? screen_surface(refracted, half3(at.site.straight(0U).rgb) * half(waves.z * record.gain)) : half4(0.0H);
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template [[host_name("organic_glass")]] [[stitchable]] decltype(layer_effect<Organic_glass>) layer_effect<Organic_glass>;
template [[host_name("image_organic_glass")]] [[kernel]] decltype(image_effect<Organic_glass>) image_effect<Organic_glass>;
template [[host_name("liquid_drops")]] [[stitchable]] decltype(layer_effect<Liquid_drops>) layer_effect<Liquid_drops>;
template [[host_name("image_liquid_drops")]] [[kernel]] decltype(image_effect<Liquid_drops>) image_effect<Liquid_drops>;
template [[host_name("jelly")]] [[stitchable]] decltype(layer_effect<Jelly>) layer_effect<Jelly>;
template [[host_name("image_jelly")]] [[kernel]] decltype(image_effect<Jelly>) image_effect<Jelly>;
template [[host_name("caustics")]] [[stitchable]] decltype(layer_effect<Caustics>) layer_effect<Caustics>;
template [[host_name("image_caustics")]] [[kernel]] decltype(image_effect<Caustics>) image_effect<Caustics>;
