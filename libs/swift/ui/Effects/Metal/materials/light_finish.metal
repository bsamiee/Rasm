#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/light.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/primitives.h"
#include "surface.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Foil_pattern : uint { rainbow, etched, liquid, cracked, cosmos, galaxy, sunburst };

// --- [MODELS] --------------------------------------------------------------------------

template <Foil_pattern Pattern>
struct Foil {
    shader_foil record;

    auto relief(const float2 uv) const -> float {
        const float2 local = uv - 0.5F;
        const float2 field = uv * record.scale;
        const auto cracked = [](const Noise_sample first, const Noise_sample second) { return first.site.x * 0.5F + (second.value - first.value); };
        const auto spiral = [&] {
            const float radius = metal::length(local * float2(1.0F, 1.65F));
            const float angle = metal::precise::atan2(local.y * 1.65F, local.x);
            return 0.3F * metal::cos(angle * 3.0F + metal::log2(metal::max(radius, 0.015F)) * 2.0F * record.scale) * metal::exp(-3.0F * radius);
        };
        const auto stars = [&] {
            const float2 cell = field * 18.0F;
            const float star = metal::smoothstep(0.96F, 1.0F, cell_draws(cell, record.seed).x);
            const float core = metal::max(1.0F - 3.0F * metal::length(metal::fract(cell) - 0.5F), 0.0F);
            return 0.22F * gradient_noise(field * 4.0F, record.seed) + 0.55F * star * core;
        };
        const auto rays = [&] { return 0.44F * metal::cos(24.0F * metal::precise::atan2(local.y, local.x)) * metal::smoothstep(0.0F, 0.1F, metal::length(local)); };
        switch (Pattern) {
        case Foil_pattern::rainbow:
            return 0.0F;
        case Foil_pattern::etched:
            return 0.25F * metal::sin(field.x * 24.0F) * metal::cos(field.y * 24.0F);
        case Foil_pattern::liquid:
            return 0.35F * gradient_noise(field * 6.0F, record.seed);
        case Foil_pattern::cracked:
            return cell_ranked(field * 5.0F, 2.0F, 1.0F, record.seed, cracked);
        case Foil_pattern::cosmos:
            return stars();
        case Foil_pattern::galaxy:
            return spiral();
        case Foil_pattern::sunburst:
            return rays();
        }
    }

    auto operator()(const Site at) const -> half4 {
        const auto foiled = [&] {
            const float raised = Pattern == Foil_pattern::rainbow || record.depth == 0.0F ? 0.0F : relief(at.uv()) * record.depth;
            const float phase = metal::dot(at.uv() - 0.5F, record.tilt) * record.scale + record.turn + raised;
            return screen_surface(at.color, foil_interference(half(metal::fract(phase)), half(record.shift)) * at.colors[0].rgb * half(record.intensity));
        };
        return at.color.a < 1e-4H || record.intensity <= 0.0F ? at.color : foiled();
    }
};

struct Glitter {
    shader_glitter record;

    auto operator()(const Site at) const -> half4 {
        const float2 cell = at.uv() * record.density;
        const float3 draw = cell_draws(cell, record.seed + 17U);
        const float align = metal::saturate(1.0F - metal::distance((draw.yz - 0.5F) * 2.0F, record.tilt));
        const float sparkle = align * align * align * align * (1.0F - metal::smoothstep(0.08F, 0.45F, metal::length(metal::fract(cell) - 0.5F)));
        return screen_surface(at.color, at.colors[0].rgb * half(draw.x < record.threshold ? 0.0F : sparkle));
    }
};

struct Coat {
    shader_coat record;

    auto operator()(const Site at) const -> half4 {
        const auto coated = [&] {
            const float4 metal_tint = at.straight(0U);
            const float2 uv = at.uv();
            const float grain = record.brush > 0.0F ? gradient_noise(uv * float2(180.0F, 12.0F), 0U) * record.brush : 0.0F;
            const float cos_theta = metal::saturate(1.0F - metal::length(uv - record.highlight + float2(grain * 0.125F, 0.0F)));
            const half shine = half(fresnel_schlick(cos_theta, 0.85F) + metal::powr(cos_theta, metal::mix(64.0F, 4.0F, record.roughness)));
            const half3 tint = metal::mix(half3(1.0H), half3(metal_tint.rgb), half(record.metalness * metal_tint.a));
            return screen_surface(half4(at.color.rgb * tint, at.color.a), at.colors[1].rgb * (shine * 0.45H));
        };
        return at.color.a < 1e-4H ? at.color : coated();
    }
};

struct Sweep {
    shader_sweep record;

    auto operator()(const Site at) const -> half4 {
        return screen_surface(at.color, at.colors[0].rgb * (half(specular_sweep_band(at.uv(), record.axis, record.progress, record.width)) * half(record.intensity)));
    }
};

struct Glare {
    shader_glare record;

    auto operator()(const Site at) const -> half4 {
        const float2 distance = (at.uv() - record.center) * at.bounds.zw / metal::max(record.radius, FLT_MIN);
        const float gain = record.radius > 0.0F ? record.intensity * (1.0F - metal::smoothstep(0.0F, 1.0F, metal::length_squared(distance))) : 0.0F;
        return screen_surface(at.color, at.colors[0].rgb * half(gain));
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_EFFECT("foil_rainbow", color_effect, Foil<Foil_pattern::rainbow>);
INSTANTIATE_KERNEL("image_foil_rainbow", image_effect, Foil<Foil_pattern::rainbow>);
INSTANTIATE_EFFECT("foil_etched", color_effect, Foil<Foil_pattern::etched>);
INSTANTIATE_KERNEL("image_foil_etched", image_effect, Foil<Foil_pattern::etched>);
INSTANTIATE_EFFECT("foil_liquid", color_effect, Foil<Foil_pattern::liquid>);
INSTANTIATE_KERNEL("image_foil_liquid", image_effect, Foil<Foil_pattern::liquid>);
INSTANTIATE_EFFECT("foil_cracked", color_effect, Foil<Foil_pattern::cracked>);
INSTANTIATE_KERNEL("image_foil_cracked", image_effect, Foil<Foil_pattern::cracked>);
INSTANTIATE_EFFECT("foil_cosmos", color_effect, Foil<Foil_pattern::cosmos>);
INSTANTIATE_KERNEL("image_foil_cosmos", image_effect, Foil<Foil_pattern::cosmos>);
INSTANTIATE_EFFECT("foil_galaxy", color_effect, Foil<Foil_pattern::galaxy>);
INSTANTIATE_KERNEL("image_foil_galaxy", image_effect, Foil<Foil_pattern::galaxy>);
INSTANTIATE_EFFECT("foil_sunburst", color_effect, Foil<Foil_pattern::sunburst>);
INSTANTIATE_KERNEL("image_foil_sunburst", image_effect, Foil<Foil_pattern::sunburst>);
INSTANTIATE_EFFECT("glitter", color_effect, Glitter);
INSTANTIATE_KERNEL("image_glitter", image_effect, Glitter);
INSTANTIATE_EFFECT("metallic_coat", color_effect, Coat);
INSTANTIATE_KERNEL("image_metallic_coat", image_effect, Coat);
INSTANTIATE_EFFECT("specular_sweep", color_effect, Sweep);
INSTANTIATE_KERNEL("image_specular_sweep", image_effect, Sweep);
INSTANTIATE_EFFECT("point_glare", color_effect, Glare);
INSTANTIATE_KERNEL("image_point_glare", image_effect, Glare);
