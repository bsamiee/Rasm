#include <metal_stdlib>

#include "coverage.h"
#include "effect.h"
#include "graphics/effects/light.h"
#include "graphics/shading/brdf.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "materials/finish_lighting.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto reflected_surface(const Site at, const half4 base, const float3 reflection) -> half4 {
    const float4 original = at.linear(base);
    const float3 light = metal::max(reflection, 0.0F);
    const float3 bounced = light / (1.0F + metal::max3(light.x, light.y, light.z));
    return at.shown(float4(original.rgb + bounced * original.a, original.a));
}

static inline auto foil_relief(const shader_foil record, const float2 point) -> float {
    const float2 field = point * record.scale;
    const auto cracked = [](const Noise_sample first, const Noise_sample second) { return first.site.x * 0.5F + second.value - first.value; };
    const auto spiral = [&] {
        const float radius = metal::fast::length(point);
        const float angle = metal::precise::atan2(point.y, point.x);
        return metal::cos(angle * 3.0F + 2.0F * metal::fast::log2(metal::max(radius, 0.015F)) * record.scale) * metal::fast::exp(-3.0F * radius);
    };
    switch (record.pattern) {
    case shader_foil_pattern_rainbow:
    case shader_foil_pattern_cosmos:
        return 0.0F;
    case shader_foil_pattern_etched:
        return 0.25F * metal::sin(field.x * 24.0F) * metal::cos(field.y * 24.0F);
    case shader_foil_pattern_liquid:
        return 0.35F * gradient_noise(field * 6.0F, record.seed);
    case shader_foil_pattern_cracked_ice:
        return cell_ranked(field * 5.0F, 2.0F, 1.0F, record.seed, cracked);
    case shader_foil_pattern_galaxy:
        return 0.3F * spiral();
    case shader_foil_pattern_sunburst:
        return 0.44F * metal::cos(24.0F * metal::precise::atan2(point.y, point.x)) * metal::smoothstep(0.0F, 0.1F, metal::fast::length(point));
    }
}

template <typename Paint>
[[gnu::always_inline]] static inline auto flake_light(const Layer_site at, const shader_scatter scatter, const float softness, const Paint paint) -> float {
    const float side = metal::min(at.site.extent().x, at.site.extent().y);
    const float pixel = at.site.pixel / side;
    const auto read = scatter_reader(scatter, at.place(), [&](const float2 position) { return at.clamped(position); });
    const auto reach = [](const float size, const float, const Scatter_lattice lattice) { return metal::min(size, 2.0F * lattice.cell); };
    return scatter_fold(scatter.elements, at.site.centered() / side, reach, pixel, read, 0.0F, [&](const float held, const Scattered element, const float2 offset, const Scatter_lattice) {
        const float coverage = scatter_disc(element, offset, softness, pixel) * element.share;
        return held + (coverage > 0.0F ? coverage * element.gain * paint(element) : 0.0F);
    });
}

// --- [MODELS] --------------------------------------------------------------------------

struct Foil {
    shader_foil record;

    auto operator()(const Layer_site at) const -> half4 {
        const half4 original = at.center();
        const auto coated = [&] {
            const float2 extent = at.site.extent();
            const float2 aspect = extent / metal::min(extent.x, extent.y);
            const float2 point = (at.site.uv() - 0.5F) * aspect;
            const float3 normal = safe_normalize(float3(-(at.site.uv() - record.center) * aspect, 1.0F));
            const float3 halfway = safe_normalize(record.light.xyz + float3(0.0F, 0.0F, 1.0F));
            const float width = record.roughness * record.roughness + record.light.w * record.light.w;
            const float match = metal::saturate(metal::dot(normal, halfway));
            const float specular = metal::fast::exp((match - 1.0F) / metal::max(width, 1e-5F));
            const float relief = record.depth == 0.0F ? 0.0F : foil_relief(record, point) * record.depth;
            const float turn = record.phase + record.scale * (1.0F - match) + relief;
            const float phase = record.hue.y == 1.0F ? metal::fract(turn) : 0.5F - 0.5F * metal::cospi(2.0F * turn);
            const float3 fringe = foil_interference(2.0F * (record.hue.x + record.hue.y * phase), 0.0F);
            const float stars = flake_light(at, record.stars, record.softness, [](const Scattered) { return 1.0F; });
            const float3 light = at.site.linear(at.site.colors[0]).rgb;
            const float4 base = at.site.linear(original);
            const float share = record.intensity * (0.28F + 0.72F * specular) * metal::saturate(metal::max3(light.x, light.y, light.z));
            const float3 reflected = light * (fringe * (0.75F + 0.55F * specular) + stars);
            const float3 glint = reflected * (base.a / metal::max(1.0F, metal::max3(reflected.x, reflected.y, reflected.z)));
            return at.site.shown(float4(metal::mix(base.rgb, glint, share) + light * (fringe * 0.16F * specular * record.intensity * base.a), base.a));
        };
        return original.a > 0.0H && record.intensity > 0.0F && record.light.z > 0.0F ? coated() : original;
    }
};

struct Glitter {
    shader_glitter record;

    auto operator()(const Layer_site at) const -> half4 {
        const half4 original = at.center();
        const auto glinted = [&] {
            const float side = metal::min(at.site.extent().x, at.site.extent().y);
            const float pixel = at.site.pixel / side;
            const float3 halfway = safe_normalize(record.light.xyz + float3(0.0F, 0.0F, 1.0F));
            const float width = record.roughness * record.roughness + record.light.w * record.light.w;
            const auto read = scatter_reader(record.flakes, at.place(), [&](const float2 position) { return at.clamped(position); });
            const float spike_reach = record.spike_gain > 0.0F ? record.spike_reach : 0.0F;
            const auto reach = [pixel, spike_reach](const float size, const float, const Scatter_lattice lattice) {
                return metal::min(metal::max(size, metal::max(size, 1.5F * pixel) * spike_reach), 2.0F * lattice.cell);
            };
            const auto spike_frame = rotation(record.spike_angle);
            const float glint = scatter_fold(
                record.flakes.elements, at.site.centered() / side, reach, 1.35F * pixel, read, 0.0F, [&](const float held, const Scattered flake, const float2 offset, const Scatter_lattice) {
                    const float theta = record.tilt * metal::fast::sqrt(flake.draw.x);
                    const float2 axis = bearing(math_tau * flake.draw.y);
                    const float3 normal = float3(axis * metal::fast::sin(theta), metal::fast::cos(theta));
                    const float align = metal::saturate(metal::dot(normal, halfway));
                    const float spark = metal::fast::exp((align - 1.0F) / metal::max(width, 1e-5F));
                    const float disc = scatter_disc(flake, offset, record.softness, pixel);
                    const auto spikes = [&] {
                        const float2 local = metal::abs(spike_frame * offset) / metal::max(flake.size, pixel);
                        const float2 arms = metal::fast::exp(-(local * 3.2F + local.yx * 0.85F));
                        return (arms.x + arms.y) * spark * spark * record.spike_gain;
                    };
                    const float star = spike_reach > 0.0F ? spikes() : 0.0F;
                    return held + flake.share * flake.gain * (disc * spark + star);
                });
            return reflected_surface(at.site, original, at.site.linear(at.site.colors[0]).rgb * (record.opacity * glint * 1.4F));
        };
        return original.a > 0.0H && record.opacity > 0.0F && record.light.z > 0.0F ? glinted() : original;
    }
};

struct Coat {
    shader_coat record;

    auto operator()(const Site at) const -> half4 {
        const auto coated = [&] {
            const float2 extent = at.extent();
            const float side = metal::min(extent.x, extent.y);
            const float2 local = (at.uv() - record.center) * extent / side;
            const float2 grain = bearing(record.angle);
            const float2 across = float2(-grain.y, grain.x);
            const float2 point = float2(metal::dot(local, grain), metal::dot(local, across));
            const float2 max_pitch = float2(0.24F * side / at.pixel);
            const float2 pitch = metal::min(record.pitch, max_pitch);
            const float grooves = record.brush > 0.0F ? gradient_noise(pitch * point, record.seed) * record.brush : 0.0F;
            const float fine = record.brush > 0.0F ? gradient_noise(metal::min(pitch * 2.1F, max_pitch) * point + 7.3F, branch(record.seed, 1U)) * (0.45F * record.brush) : 0.0F;
            const float3 normal = safe_normalize(float3(-local * 0.55F + across * (0.28F * (grooves + fine)), 1.0F));
            const float3 tangent = safe_normalize(float3(grain, 0.0F) - normal * metal::dot(normal.xy, grain));
            const float3 tint = unpremultiply(at.linear(at.colors[0])).rgb;
            const float3 specular_tint = unpremultiply(at.linear(at.colors[1])).rgb;
            const float3 view = float3(0.0F, 0.0F, 1.0F);
            const float brushed_roughness = metal::saturate(record.roughness + 0.08F * metal::abs(grooves));
            const auto lobes = shading::make_brdf_lobes(normal,
                tangent,
                view,
                {.base_color = packed_float3(tint), .roughness = brushed_roughness, .metalness = record.metalness, .anisotropy = record.brush, .coat_roughness = brushed_roughness});
            const float3 direct = shading::evaluate_brdf_lobe(lobes, record.light) * specular_tint;
            const float3 reflected = metal::reflect(-view, normal);
            const float3 env = studio_environment(reflected, float2(brushed_roughness, 1.15F));
            const float facing = metal::saturate(normal.z);
            const float3 fresnel_tint = metal::mix(float3(fresnel_schlick(facing, 0.04F)), tint, record.metalness);
            const float3 metallic = (env * fresnel_tint + tint * ((1.0F - record.metalness) * 0.25F) + direct * 1.15F) * (1.0F + 0.14F * grooves);
            const float4 original = at.linear(at.color);
            const float blend = metal::saturate(record.intensity * (0.42F + 0.48F * record.metalness));
            const float3 tone = metallic / (1.0F + 0.35F * metal::max3(metallic.x, metallic.y, metallic.z));
            const float3 shaded = metal::mix(original.rgb, tone * original.a, blend) + direct * (0.25F * record.intensity * original.a);
            return at.shown(float4(shaded, original.a));
        };
        return at.color.a > 0.0H && record.intensity > 0.0F && record.light.z > 0.0F ? coated() : at.color;
    }
};

struct Sweep {
    shader_sweep record;

    auto operator()(const Site at) const -> half4 {
        const float share = specular_sweep_band(at.uv(), record.axis, record.progress, record.width);
        return reflected_surface(at, at.color, at.linear(at.colors[0]).rgb * (share * record.intensity));
    }
};

struct Glare {
    shader_glare record;

    auto operator()(const Site at) const -> half4 {
        const float2 offset = (at.uv() - record.center) * at.extent() / metal::max(record.radius, FLT_MIN);
        const float r = metal::fast::length(offset);
        const float edge = metal::saturate(1.0F - r);
        const float core = metal::fast::exp(-r * r * 18.0F);
        const float halo = metal::fast::exp(-r * 3.4F) * edge * edge;
        const float ux = r > 0.0F ? offset.x / r : 1.0F;
        const float cos3 = ux * (4.0F * ux * ux - 3.0F);
        const float star = metal::fast::powr(metal::abs(cos3), 18.0F) * metal::fast::exp(-r * 2.6F) * edge;
        const float gain = record.radius > 0.0F ? record.intensity * (1.35F * core + 0.65F * halo + 0.45F * star) : 0.0F;
        return reflected_surface(at, at.color, at.linear(at.colors[0]).rgb * gain);
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

INSTANTIATE_EFFECT("foil", layer_effect, Foil);
INSTANTIATE_KERNEL("image_foil", image_effect, Foil);
INSTANTIATE_EFFECT("glitter", layer_effect, Glitter);
INSTANTIATE_KERNEL("image_glitter", image_effect, Glitter);
INSTANTIATE_EFFECT("metallic_coat", color_effect, Coat);
INSTANTIATE_KERNEL("image_metallic_coat", image_effect, Coat);
INSTANTIATE_EFFECT("specular_sweep", color_effect, Sweep);
INSTANTIATE_KERNEL("image_specular_sweep", image_effect, Sweep);
INSTANTIATE_EFFECT("point_glare", color_effect, Glare);
INSTANTIATE_KERNEL("image_point_glare", image_effect, Glare);
