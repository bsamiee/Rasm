#include <metal_stdlib>

#include "coverage.h"
#include "effect.h"
#include "graphics/effects/light.h"
#include "graphics/shading/cells.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/spectra.h"
#include "graphics/shading/surface_layers.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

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
    const auto read = scatter_reader(scatter, at, [&](const float2 position) { return at.clamped(position); });
    const auto reach = [=](const float size, const float, const Scatter_lattice lattice) { return metal::min(metal::max(size, metal::max(size, M_SQRT2_F * pixel) * spread), 2.0F * lattice.cell); };
    return scatter_fold(scatter.elements, at.site.centered() / side, reach, finest * pixel, read, 0.0F, [&](const float held, const Scattered flake, const float2 offset, const Scatter_lattice) {
        return held + flake.share * flake.gain * paint(flake, offset / flake.size, scatter_disc(flake, offset, softness, pixel));
    });
}

struct Foil {
    shader_foil record;

    auto fringes(const float3 normal, const float turn) const -> float3 {
        const float2 hues = metal::saturate(float2(record.hue.x, record.hue.x + record.hue.y));
        const float2 seen = metal::mix(float2(visible_light.shortest), float2(visible_light.longest), hues);
        const metal_spectral_quadrature range{seen.x, metal::max(seen.y, metal::nextafter(seen.x, INFINITY)), visible_light.count, visible_light.offset, visible_light.averaging};
        const float3 path = (record.light.xyz + float3(0.0F, 0.0F, 1.0F)) * shading::basis(normal);
        const float sine = metal::length(path.xy);
        const float2 across = sine * bearing(turn);
        const float slopes = path.z * record.roughness * record.roughness;
        const float spread = metal::sqrt(0.5F * slopes * slopes + 0.25F * record.light.w * record.light.w);
        const float share = gaussian_weight(across.y * across.y, spread) / (math_tau * metal::max(sine, spread));
        const float3 spectrum = transform(rec709_gamut.from_xyz) * observed(Diffraction{record.grating, range, across.x, spread, path.z, shader_foil_orders}, illuminant_d65).received;
        return metal::max(spectrum, 0.0F) * (share / observed(visible_light, illuminant_d65).received.y);
    }

    auto operator()(const Layer_site at) const -> half4 {
        const half4 original = at.center();
        const auto coated = [&] {
            const float2 extent = at.site.extent();
            const float2 aspect = extent / metal::min(extent.x, extent.y);
            const float2 tilt = record.rocking * bearing(math_tau * record.phase) - (at.site.uv() - record.center) * aspect;
            const float turn = record.depth == 0.0F ? 0.0F : math_tau * record.depth * foil_relief(record, (at.site.uv() - 0.5F) * aspect);
            const float stars = flake_light(at, record.stars, record.softness, 1.0F, 0.0F, [](const Scattered, const float2, const float disc) { return disc; });
            return lit_surface(at.site.encoding, original, record.intensity * (fringes(safe_normalize(float3(tilt, 1.0F)), turn) + stars) * at.site.linear(at.site.colors[0]).rgb);
        };
        return original.a > 0.0H && record.intensity > 0.0F && record.light.z > 0.0F ? coated() : original;
    }
};

struct Glitter {
    shader_glitter record;

    auto operator()(const Layer_site at) const -> half4 {
        const half4 original = at.center();
        const auto glinted = [&] {
            const auto facets = shading::Microfacets::rough(record.roughness).widened(0.25F * record.light.w * record.light.w);
            const float3 halfway = safe_normalize(record.light.xyz + float3(0.0F, 0.0F, 1.0F));
            const auto spike_frame = rotation(record.spike_angle);
            const float spread = record.spike_gain > 0.0F ? record.spike_reach : 0.0F;
            const float glint = flake_light(at, record.flakes, record.softness, M_SQRT2_F, spread, [&](const Scattered flake, const float2 offset, const float disc) {
                const float2 lean = bearing(record.tilt * metal::sqrt(flake.draw.x));
                const float match = metal::dot(float3(lean.y * bearing(math_tau * flake.draw.y), lean.x), halfway);
                const float spark = 0.25F * facets.distribution(float3(metal::sqrt(metal::max(1.0F - match * match, 0.0F)), 0.0F, match));
                const float2 local = metal::abs(spike_frame * offset);
                const float2 arms = spread > 0.0F ? metal::exp(-2.0F * (local + local.yx / spread)) : float2(0.0F);
                return spark * (disc + record.spike_gain * (arms.x + arms.y));
            });
            return lit_surface(at.site.encoding, original, record.opacity * glint * at.site.linear(at.site.colors[0]).rgb);
        };
        return original.a > 0.0H && record.opacity > 0.0F && record.light.z > 0.0F ? glinted() : original;
    }
};

struct Coat {
    shader_coat record;

    template <typename Layers>
    static auto lit(const Illumination illumination, const Layers layers) -> float3 {
        const auto response = shading::viewed(layers, {float3(0.0F, 0.0F, 1.0F)});
        const auto room = [&](const float3 toward, const float solid_angle) { return illumination.room(toward, metal::sqrt(M_1_PI_F * solid_angle)); };
        const float3 surrounded = response.template gathered<shader_coat_directions>(room, sample_sequence(uint2(0U), 0U, 0U, shader_coat_directions));
        return fold(Steps<shader_most_lamps>(illumination.held.lamps), surrounded, [&](const uint slot, const float3 light) {
            return light + illumination.lamps[slot].color.rgb * response.evaluate(illumination.lamps[slot].direction.xyz, illumination.lamps[slot].direction.w).value;
        });
    }

    auto operator()(const Site at) const -> half4 {
        const auto coated = [&] {
            const float2 extent = at.extent();
            const float side = metal::min(extent.x, extent.y);
            const float2 local = (at.uv() - float2(record.center)) * extent / side;
            const metal::float2x2 brushed = rotation(record.angle);
            const float2 pitch = float2(record.pitch);
            const float footprint = metal::max(pitch.x, pitch.y) * at.pixel / side;
            const float grooves = record.brush > 0.0F ? record.brush * fbm(pitch * (local * brushed), {1.0F, 0.5F, 2.0F}, record.seed, footprint) : 0.0F;
            const float3 normal = safe_normalize(float3(record.relief * grooves * brushed[0] - record.dome * local, 1.0F));
            const float3 tint = at.light(0U);
            const auto polished = with<&metal_surface_properties::conductor, &metal_surface_properties::anisotropy>(
                dielectric_surface(tint, record.roughness), float4(tint, record.metalness), slope_moment(record.brush, 0.0F));
            const Illumination illumination{record.room, at.items<shader_finish_light>()};
            const float4 original = at.linear(at.color);
            const float3 light = lit(illumination, shading::Base{polished, shading::basis(normal, float3(brushed[0], 0.0F))});
            return at.shown(float4(metal::mix(original.rgb, light * original.a, metal::saturate(record.intensity)), original.a));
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
