#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "effect.h"
#include "graphics/effects/procedural.h"
#include "graphics/shading/blend.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "surface.h"

#pragma METAL fp math_mode(relaxed)

// --- [MODELS] --------------------------------------------------------------------------

struct Cell_draw {
    float rank;
    float reach;
    float shade;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto veiled(const half4 base, const float3 color, const float opacity) -> half4 { return blend_normal_premul(base, premultiply(half4(metal::saturate(float4(color, opacity))))); }

static inline auto scattered(const float2 at, const uint field, const float jitter) -> Cell_draw {
    const uint3 words = pcg(uint3(as_type<uint2>(int2(metal::floor(at))), field));
    const float4 draw = unit_draws(uint4(words, pcg(words).x));
    return {draw.x, metal::fast::length(metal::fract(at) - 0.5F - (draw.yz - 0.5F) * jitter), draw.w};
}

// --- [BACKDROPS]

struct Theme_backdrop {
    shader_theme_backdrop record;

    auto operator()(const Site at) const -> half4 {
        const float2 uv = at.uv();
        const float haze = gradient_noise(uv * 2.2F + record.travel * float2(0.15F, -0.12F), record.seed);
        const float glow = record.accent * metal::fast::exp(-1.96F * metal::length_squared(uv - float2(0.5F, 0.35F))) + 0.06F + 0.06F * haze;
        return half4(half3(metal::saturate(metal::mix(at.straight(1U).rgb, at.straight(0U).rgb, metal::saturate(glow)))), 1.0H);
    }
};

struct Starfield {
    shader_starfield record;

    auto operator()(const Site at) const -> half4 {
        const float4 star_color = at.straight(0U);
        const float4 nebula_color = at.straight(1U);
        const float2 uv = at.uv() - 0.5F;
        const auto star = [&](const uint layer) __attribute__((always_inline)) {
            const float depth = metal::fract(float(layer) / 3.0F + record.travel * 0.25F);
            const Cell_draw found = scattered(uv * (record.density * (1.0F - 0.82F * depth)) + float2(19.3F, 7.1F) * float(layer), record.seed + layer * 41U, 0.5F);
            return metal::select(0.0F, metal::smoothstep(0.18F, 0.01F, found.reach) * metal::fast::sinpi(depth), found.rank > 0.94F);
        };
        const float cloud = 0.5F + 0.5F * gradient_noise(uv * 3.5F + float2(record.travel * 0.1F, 0.0F), record.seed + 5U);
        const float2 amounts = float2(star(0U) + star(1U) + star(2U), cloud * cloud * record.nebula) * float2(star_color.a, nebula_color.a);
        return screen_emission(half4(at.color.rgb, 1.0H), half3(star_color.rgb * amounts.x + nebula_color.rgb * amounts.y));
    }
};

struct Depth_fog {
    shader_depth_fog record;

    auto operator()(const Site at) const -> half4 {
        const float4 fog = at.straight(0U);
        const float2 uv = at.uv();
        const float2 wind = record.travel * float2(1.0F, 0.4F);
        const float near = gradient_noise(uv * record.scale + wind, record.seed);
        const float far = gradient_noise(uv * record.scale * 2.1F - float2(wind.x * 0.6F, 0.0F), record.seed + 7U);
        const float depth = record.density * uv.y * metal::saturate(0.5F + 0.35F * near + 0.2F * far);
        return veiled(at.color, fog.rgb, fog.a * (1.0F - metal::fast::exp(-depth)));
    }
};

struct Noise_field {
    shader_noise_field record;

    auto level(const float2 at) const -> float {
        const auto ridge = [](const Noise_sample first, const Noise_sample second) { return metal::saturate(second.value - first.value); };
        switch (record.basis) {
        case shader_field_basis_gradient:
            return 0.5F + 0.5F * gradient_noise(float3(at, record.phase), record.seed);
        case shader_field_basis_voronoi:
            return cell_ranked(float2(at.x + record.phase * 0.2F, at.y), 2.0F, 1.0F, record.seed, ridge);
        case shader_field_basis_wave:
            return 0.5F + 0.5F * metal::fast::sin((at.x + at.y) * M_PI_F + record.phase + 3.0F * gradient_noise(at, record.seed));
        }
    }

    auto operator()(const Site at) const -> half4 { return veiled(at.color, metal::mix(at.straight(1U).rgb, at.straight(0U).rgb, level(at.uv() * record.scale)), record.opacity); }
};

struct Reaction_pattern {
    shader_reaction_pattern record;

    auto operator()(const Site at) const -> half4 {
        const float2 point = at.uv() * record.scale;
        const float2 warp = float2(gradient_noise(point + record.drift, record.seed), gradient_noise(point + 13.7F - record.drift, record.seed + 5U));
        const float ratio = metal::fast::sqrt(metal::max(record.diffusion_a, 0.02F) / metal::max(record.diffusion_b, 0.02F));
        const float2 phase = point * (5.5F * ratio) + warp * (1.5F + 48.0F * record.feed) + float2(40.0F * record.feed, -25.0F * record.kill);
        const float edge = metal::saturate(12.0F * (record.kill - record.feed));
        const float band = metal::smoothstep(0.35F + 0.25F * edge, 0.65F + 0.25F * edge, 0.5F + 0.5F * metal::fast::sin(phase.x) * metal::fast::cos(phase.y));
        return veiled(at.color, metal::mix(at.straight(1U).rgb, at.straight(0U).rgb, band), record.opacity);
    }
};

// --- [LIGHTS]

struct Plasma_field {
    shader_plasma_field record;

    auto operator()(const Site at) const -> half4 {
        const float2 uv = at.uv();
        const float4 waves = float4(uv, uv.x + uv.y, metal::fast::length(uv - 0.5F)) * record.frequency * float4(1.0F, 1.0F, 0.7F, 1.8F) + record.phase * float4(1.0F, -0.8F, 1.3F, -1.6F);
        const float level = 0.5F + 0.5F * metal::fast::sin(metal::dot(metal::fast::sin(waves), float4(0.85F)));
        return screen_emission(at.color, half3(metal::mix(at.straight(1U).rgb, at.straight(0U).rgb, level) * record.intensity));
    }
};

struct Lightning {
    shader_lightning record;

    auto operator()(const Site at) const -> half4 {
        const float2 from = at.uv() - record.start;
        const float2 axis = record.end - record.start;
        const float along = metal::saturate(metal::dot(from, axis) / metal::max(metal::length_squared(axis), 1e-4F));
        const float sway = gradient_noise(float2(along * 8.0F, record.phase), record.seed) * record.jitter * metal::fast::sinpi(along);
        const float reach = metal::fast::length(from - axis * along - safe_normalize(float2(-axis.y, axis.x)) * sway) / record.thickness;
        return screen_emission(at.color, half3(at.straight(0U).rgb * metal::fast::exp(-reach) + at.straight(1U).rgb * (0.45F * metal::fast::exp(-0.2F * reach))));
    }
};

struct Dust_veil {
    shader_dust_veil record;

    auto operator()(const Site at) const -> half4 {
        const float2 point = at.uv() * record.scale;
        const auto stream = [&](const float2 place) { return gradient_noise(place, record.seed); };
        const float2 slope = central_difference(stream, point + record.drift, 0.02F * record.scale);
        const float grain = metal::saturate(0.5F + 0.5F * gradient_noise(6.0F * (point + 0.375F * record.scale * float2(slope.y, -slope.x)) - record.drift * 0.5F, record.seed + 19U));
        const float cubed = grain * grain * grain;
        return screen_emission(at.color, half3(at.straight(0U).rgb * (cubed * cubed * record.intensity)));
    }
};

struct Bokeh_field {
    shader_bokeh_field record;

    auto operator()(const Site at) const -> half4 {
        const float3 near = at.straight(0U).rgb;
        const float3 far = at.straight(1U).rgb;
        const float2 uv = at.uv();
        const auto orb = [&](const uint layer) __attribute__((always_inline)) {
            const float2 drift = record.travel * float2(0.12F + 0.05F * float(layer), -0.08F);
            const Cell_draw found = scattered(uv * (record.density * (1.0F + 0.4F * float(layer))) + drift, record.seed + layer * 13U, 0.45F);
            const float glow = metal::smoothstep(record.radius, record.radius * 0.7F, found.reach) * (0.14F + 0.21F * metal::smoothstep(0.0F, record.radius, found.reach));
            return metal::mix(far, near, found.shade) * metal::select(0.0F, glow, found.rank > 0.65F);
        };
        return screen_emission(at.color, half3(orb(0U) + orb(1U)));
    }
};

// --- [SHAPES]

struct Pattern_grid {
    shader_pattern_grid record;

    auto ink(const float2 local, const float pixel) const -> float {
        const float2 cell = local / record.spacing;
        const float2 offset = metal::abs(metal::fract(cell) - 0.5F) * record.spacing;
        switch (record.pattern) {
        case shader_grid_pattern_grid:
            return sdf_aa_fill(metal::min(offset.x, offset.y) - record.stroke * 0.5F, pixel);
        case shader_grid_pattern_dots:
            return sdf_aa_fill(metal::fast::length(offset) - record.radius, pixel);
        case shader_grid_pattern_checker:
            return metal::select(0.25F, 1.0F, ((uint(cell.x) ^ uint(cell.y)) & 1U) == 0U);
        }
    }

    auto operator()(const Site at) const -> half4 {
        const float4 line = at.straight(0U);
        return veiled(at.color, line.rgb, line.a * ink(at.position - at.bounds.xy, at.pixel));
    }
};

struct Shape_composer {
    shader_shape_composer record;

    auto operator()(const Site at) const -> half4 {
        const float2 local = at.centered();
        const float panel = sdf_continuous_squircle(local, at.half_size() * 0.7F, record.corner);
        const float disc = metal::fast::length(local - (record.center - 0.5F) * at.bounds.zw) - record.radius;
        const float2 blended = sdf_smin_cubic_blend(panel, disc, record.smoothing);
        const half3 color = half3(metal::saturate(metal::mix(at.straight(0U).rgb, at.straight(1U).rgb, blended.y)));
        const half4 filled = half4(color, 1.0H) * half(sdf_aa_fill(blended.x, at.pixel));
        return blend_normal_premul(at.color, screen_emission(filled, half3(half(0.35F * sdf_aa_stroke(blended.x, record.rim, at.pixel)))));
    }
};

struct Alpha_outline {
    shader_alpha_outline record;

    auto operator()(const Layer_site at) const -> half4 {
        const float4 line = at.site.straight(0U);
        const half4 center = at.center();
        const auto turns = [&](const float2 spoke)
                               __attribute__((always_inline)) { return half4(at.tap(spoke).a, at.tap(float2(-spoke.y, spoke.x)).a, at.tap(-spoke).a, at.tap(float2(spoke.y, -spoke.x)).a); };
        const auto ring = [&](const float radius) __attribute__((always_inline)) {
            constexpr float2 spoke = float2(0.8660254F, 0.5F);
            return metal::max3(turns(float2(radius, 0.0F)), turns(spoke * radius), turns(spoke.yx * radius));
        };
        const auto dilated = [&] {
            const half4 most = metal::max(ring(record.reach), ring(record.reach * 0.5F));
            return float(metal::max3(most.x, most.y, metal::max(most.z, most.w)));
        };
        return blend_normal_premul(veiled(half4(0.0H), line.rgb, line.a * (center.a < 1.0H ? dilated() : 0.0F)), center);
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [VIEWS]

template [[host_name("theme_backdrop")]] [[stitchable]] decltype(color_effect<Theme_backdrop>) color_effect<Theme_backdrop>;
template [[host_name("warp_starfield_nebula")]] [[stitchable]] decltype(color_effect<Starfield>) color_effect<Starfield>;
template [[host_name("volumetric_depth_fog")]] [[stitchable]] decltype(color_effect<Depth_fog>) color_effect<Depth_fog>;
template [[host_name("multi_basis_noise_field")]] [[stitchable]] decltype(color_effect<Noise_field>) color_effect<Noise_field>;
template [[host_name("reaction_diffusion_pattern")]] [[stitchable]] decltype(color_effect<Reaction_pattern>) color_effect<Reaction_pattern>;
template [[host_name("plasma_energy_field")]] [[stitchable]] decltype(color_effect<Plasma_field>) color_effect<Plasma_field>;
template [[host_name("procedural_lightning_bolt")]] [[stitchable]] decltype(color_effect<Lightning>) color_effect<Lightning>;
template [[host_name("fluid_dust_veil")]] [[stitchable]] decltype(color_effect<Dust_veil>) color_effect<Dust_veil>;
template [[host_name("bokeh_particle_field")]] [[stitchable]] decltype(color_effect<Bokeh_field>) color_effect<Bokeh_field>;
template [[host_name("aa_pattern_grid")]] [[stitchable]] decltype(color_effect<Pattern_grid>) color_effect<Pattern_grid>;
template [[host_name("sdf_shape_composer")]] [[stitchable]] decltype(color_effect<Shape_composer>) color_effect<Shape_composer>;
template [[host_name("jump_flood_outline")]] [[stitchable]] decltype(layer_effect<Alpha_outline>) layer_effect<Alpha_outline>;

// --- [TEXTURES]

template [[host_name("image_theme_backdrop")]] [[kernel]] decltype(image_effect<Theme_backdrop>) image_effect<Theme_backdrop>;
template [[host_name("image_warp_starfield_nebula")]] [[kernel]] decltype(image_effect<Starfield>) image_effect<Starfield>;
template [[host_name("image_volumetric_depth_fog")]] [[kernel]] decltype(image_effect<Depth_fog>) image_effect<Depth_fog>;
template [[host_name("image_multi_basis_noise_field")]] [[kernel]] decltype(image_effect<Noise_field>) image_effect<Noise_field>;
template [[host_name("image_reaction_diffusion_pattern")]] [[kernel]] decltype(image_effect<Reaction_pattern>) image_effect<Reaction_pattern>;
template [[host_name("image_plasma_energy_field")]] [[kernel]] decltype(image_effect<Plasma_field>) image_effect<Plasma_field>;
template [[host_name("image_procedural_lightning_bolt")]] [[kernel]] decltype(image_effect<Lightning>) image_effect<Lightning>;
template [[host_name("image_fluid_dust_veil")]] [[kernel]] decltype(image_effect<Dust_veil>) image_effect<Dust_veil>;
template [[host_name("image_bokeh_particle_field")]] [[kernel]] decltype(image_effect<Bokeh_field>) image_effect<Bokeh_field>;
template [[host_name("image_aa_pattern_grid")]] [[kernel]] decltype(image_effect<Pattern_grid>) image_effect<Pattern_grid>;
template [[host_name("image_sdf_shape_composer")]] [[kernel]] decltype(image_effect<Shape_composer>) image_effect<Shape_composer>;
template [[host_name("image_jump_flood_outline")]] [[kernel]] decltype(image_effect<Alpha_outline>) image_effect<Alpha_outline>;
