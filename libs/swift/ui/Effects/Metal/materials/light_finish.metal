#include <metal_stdlib>

#include "coverage.h"
#include "effect.h"
#include "graphics/effects/finishes.h"
#include "graphics/effects/light.h"
#include "graphics/shading/cells.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto specular_lobe(const float4 light, const float roughness) {
    const float3 halfway = safe_normalize(light.xyz + float3(0.0F, 0.0F, 1.0F));
    const float width = metal::max(roughness * roughness + light.w * light.w, 1e-5F);
    return [=](const float3 normal) {
        const float match = metal::saturate(metal::dot(normal, halfway));
        return float2(match, metal::fast::exp((match - 1.0F) / width));
    };
}

static inline auto foil_relief(const shader_foil record, const float2 point) -> float {
    const float4 motif = float4(record.motif);
    const float2 field = point * (record.scale * motif.x);
    const float radius = metal::length(point);
    const auto angle = [&] { return metal::precise::atan2(point.y, point.x); };
    const auto cracked = [&] {
        const auto found = Cells<>{{}, 1.0F, 0.0F}(placed(field).branched(record.seed));
        return 0.5F * (field.x + found.first.from.x) + M_SQRT1_2_F * (metal::length(found.other.from) - metal::length(found.first.from));
    };
    switch (record.pattern) {
    case shader_foil_pattern_rainbow:
    case shader_foil_pattern_cosmos:
        return 0.0F;
    case shader_foil_pattern_etched:
        return motif.w * metal::sin(field.x) * metal::cos(field.y);
    case shader_foil_pattern_liquid:
        return motif.w * gradient_noise(field, record.seed);
    case shader_foil_pattern_cracked_ice:
        return motif.w * cracked();
    case shader_foil_pattern_galaxy:
        return motif.w * metal::cos(motif.y * angle() + motif.x * record.scale * metal::log2(metal::max(radius, motif.z))) * metal::exp(-motif.y * radius);
    case shader_foil_pattern_sunburst:
        return motif.w * metal::cos(motif.y * angle()) * metal::smoothstep(0.0F, motif.z, radius);
    }
}

template <typename Paint>
[[gnu::always_inline]] static inline auto flake_light(const Layer_site at, const shader_scatter scatter, const float softness, const float finest, const float spread, const Paint paint) -> float {
    const float side = metal::min(at.site.extent().x, at.site.extent().y);
    const float pixel = at.site.pixel / side;
    const auto read = scatter_reader(scatter, at.place(), [&](const float2 position) { return at.clamped(position); });
    const auto reach = [=](const float size, const float, const Scatter_lattice lattice) { return metal::min(metal::max(size, metal::max(size, 1.5F * pixel) * spread), 2.0F * lattice.cell); };
    return scatter_fold(scatter.elements, at.site.centered() / side, reach, finest * pixel, read, 0.0F, [&](const float held, const Scattered flake, const float2 offset, const Scatter_lattice) {
        return held + flake.share * flake.gain * paint(flake, offset / flake.size, scatter_disc(flake, offset, softness, pixel));
    });
}

struct Foil {
    shader_foil record;

    auto operator()(const Layer_site at) const -> half4 {
        const half4 original = at.center();
        const auto coated = [&] {
            const float2 extent = at.site.extent();
            const float2 aspect = extent / metal::min(extent.x, extent.y);
            const float2 point = (at.site.uv() - 0.5F) * aspect;
            const float2 tilt = record.rocking * bearing(math_tau * record.phase) - (at.site.uv() - record.center) * aspect;
            const metal::float3x3 frame = shading::basis(safe_normalize(float3(tilt, 1.0F)));
            const float turn = record.depth == 0.0F ? 0.0F : math_tau * record.depth * foil_relief(record, point);
            const float spread = metal::length(float2(record.roughness * record.roughness, record.light.w));
            const float3 fringes = diffracted(record.grating, float2(record.hue.x, record.hue.x + record.hue.y), shader_foil_orders, frame, record.light.xyz + float3(0.0F, 0.0F, 1.0F), turn, spread);
            const float stars = flake_light(at, record.stars, record.softness, 1.0F, 0.0F, [](const Scattered, const float2, const float disc) { return disc; });
            return lit_surface(at.site.encoding, original, record.intensity * (fringes + stars) * at.site.linear(at.site.colors[0]).rgb);
        };
        return original.a > 0.0H && record.intensity > 0.0F && record.light.z > 0.0F ? coated() : original;
    }
};

struct Glitter {
    shader_glitter record;

    auto operator()(const Layer_site at) const -> half4 {
        const half4 original = at.center();
        const auto glinted = [&] {
            const auto lobe = specular_lobe(record.light, record.roughness);
            const auto spike_frame = rotation(record.spike_angle);
            const float spread = record.spike_gain > 0.0F ? record.spike_reach : 0.0F;
            const float glint = flake_light(at, record.flakes, record.softness, 1.35F, spread, [&](const Scattered flake, const float2 offset, const float disc) {
                const float theta = record.tilt * metal::fast::sqrt(flake.draw.x);
                const float spark = lobe(float3(bearing(math_tau * flake.draw.y) * metal::fast::sin(theta), metal::fast::cos(theta))).y;
                const auto spikes = [&] {
                    const float2 local = metal::abs(spike_frame * offset);
                    const float2 arms = metal::exp(-2.0F * (local + local.yx / record.spike_reach));
                    return (arms.x + arms.y) * spark * spark * record.spike_gain;
                };
                return disc * spark + (spread > 0.0F ? spikes() : 0.0F);
            });
            return lit_surface(at.site.encoding, original, record.opacity * glint * at.site.linear(at.site.colors[0]).rgb);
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
            const float2 local = (at.uv() - float2(record.center)) * extent / side;
            const float2 grain = bearing(record.angle);
            const float2 across = float2(-grain.y, grain.x);
            const float2 pitch = float2(record.pitch);
            const float footprint = metal::max(pitch.x, pitch.y) * at.pixel / side;
            const float grooves = record.brush > 0.0F ? record.brush * fbm(pitch * float2(metal::dot(local, grain), metal::dot(local, across)), {1.0F, 0.5F, 2.0F}, record.seed, footprint) : 0.0F;
            const float3 normal = safe_normalize(float3(record.relief * grooves * across - record.dome * local, 1.0F));
            const float4 tint = unpremultiply(at.linear(at.colors[0]));
            const auto polished = [&] {
                auto surface = dielectric_surface(tint.rgb, record.roughness);
                surface.conductor = float4(tint.rgb, record.metalness);
                surface.anisotropy = slope_moment(record.brush, 0.0F);
                return surface;
            };
            const Illumination light{record.room, at.items<shader_finish_light>()};
            const float3 lit = lit_finish(light, shading::Base{polished(), shading::basis(normal, float3(grain, 0.0F))});
            const float4 original = at.linear(at.color);
            return at.shown(float4(metal::mix(original.rgb, lit * original.a, metal::saturate(record.intensity)), original.a));
        };
        return at.color.a > 0.0H && record.intensity > 0.0F ? coated() : at.color;
    }
};

struct Sweep {
    shader_sweep record;

    auto operator()(const Site at) const -> half4 {
        const float share = specular_sweep_band(at.uv(), record.axis, record.progress, record.width);
        return lit_surface(at.encoding, at.color, share * record.intensity * at.linear(at.colors[0]).rgb);
    }
};

struct Glare {
    shader_glare record;

    auto operator()(const Site at) const -> half4 {
        const float2 offset = safe_div((at.uv() - record.center) * at.extent(), float2(record.radius));
        const float radius = metal::length(offset);
        const float reach = radius / record.core;
        const float window = metal::saturate(1.0F - radius);
        const float arm = metal::powr(metal::abs(metal::cos(0.5F * record.arms * metal::precise::atan2(offset.y, offset.x))), record.sharpness);
        const float spread = metal::exp(-0.5F * reach * reach) + window * window * (1.0F / (1.0F + reach * reach) + record.star * arm / (1.0F + reach));
        return record.radius > 0.0F ? lit_surface(at.encoding, at.color, record.intensity * spread * at.linear(at.colors[0]).rgb) : at.color;
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_IMAGE_EFFECT("foil", SwiftUI::Layer, Foil);
INSTANTIATE_IMAGE_EFFECT("glitter", SwiftUI::Layer, Glitter);
INSTANTIATE_IMAGE_EFFECT("metallic_coat", half4, Coat);
INSTANTIATE_IMAGE_EFFECT("specular_sweep", half4, Sweep);
INSTANTIATE_IMAGE_EFFECT("point_glare", half4, Glare);
