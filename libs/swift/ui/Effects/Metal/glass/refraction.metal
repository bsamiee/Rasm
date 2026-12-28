#include "callable.h"
#include "graphics/effects/effect.h"
#include "graphics/effects/glass.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Content>
struct Glazing {
    Glass_form form;
    Content content;
    float gain;
};

template <typename Content>
Glazing(Glass_form, Content, float) -> Glazing<Content>;

struct Drop_hit {
    packed_float2 site;
    float size;
    float gain;
    float cover;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONTENT]

template <typename Layer>
[[gnu::always_inline]] static inline auto frosted(const Layer_site<Layer> at, const float radius) {
    return [at, radius](const float2 position) __attribute__((always_inline)) -> float4 { return at.soft(position, metal::float2x2(0.5F * radius)); };
}

// --- [LIQUIDS]

template <typename Layer>
[[gnu::always_inline]] static inline auto glazing(const shader_glass_drops record, const Layer_site<Layer> at) {
    const Site site = at;
    const float side = metal::min(site.extent().x, site.extent().y);
    const float pixel = site.pixel / side;
    const float2 point = site.centered() / side;
    const auto read = scatter_reader(record.drops, site, [&](const float2 position) __attribute__((always_inline)) { return at.clamped(position); });
    const auto reach = [](const float radius, const float, const Scatter_lattice lattice) { return metal::min(radius, 2.0F * lattice.cell); };
    const Drop_hit found = scatter_fold(
        record.drops.elements, point, reach, pixel, read, Drop_hit{}, [&](const Drop_hit held, const Scattered drop, const float2 offset, const Scatter_lattice) __attribute__((always_inline)) {
            const float cover = scatter_disc(drop, offset, record.softness, pixel) * drop.share;
            return cover > held.cover ? Drop_hit{packed_float2(drop.site), drop.size, drop.gain, cover} : held;
        });
    const float2 radial = (point - float2(found.site)) / metal::max(found.size, pixel);
    const float radius = metal::length(radial);
    const float dome = metal::sqrt(metal::saturate(1.0F - radius * radius));
    const Lens_surface surface{safe_normalize(float3(record.glass.thickness * radial, metal::max(dome, FLT_EPSILON))), found.size * side * record.glass.thickness * dome};
    return Glazing{Glass_form{(radius - 1.0F) * found.size * side, safe_normalize(radial), surface, 0.0F, found.cover}, frosted(at, record.glass.frost), found.gain};
}

// --- [EFFECTS]

template <typename Record>
struct Glazed {
    Record record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const Site site = at;
        const shader_glass held = record.glass;
        const auto pane = glazing(record, at);
        const float share = pane.form.coverage * held.opacity;
        const float shadow = held.shadow > 0.0F ? held.opacity * blurred_coverage(pane.form.distance, held.shadow) * (1.0F - pane.form.coverage) : 0.0F;
        const auto glazed = [&]() __attribute__((always_inline)) {
            const Glass glass{held, {held.room, site.items<shader_finish_light>()}, collected<glass_ink_count>([&](const uint name) { return site.linear(site.colors[name]); })};
            const float4 ground = site.linear(at.center());
            const float4 shade = glass.inks[shader_glass_ink_shadow];
            const float3 tint = float3(held.transmittance) / metal::max(metal::max3(held.transmittance.x, held.transmittance.y, held.transmittance.z), FLT_MIN);
            const float4 under(ground.rgb * (1.0F - shadow * (1.0F - (1.0F - shade.a) * tint)) + shadow * shade.rgb, metal::mix(ground.a, 1.0F, shadow * shade.a));
            const auto seen = [&]() __attribute__((always_inline)) -> Lit_matter {
                const Lit_matter through = glass(pane.form, site.position, site.pixel, pane.content);
                return {metal::mix(under, through.matter, share), (share * pane.gain) * through.light};
            };
            const Lit_matter drawn = share > 0.0F ? seen() : Lit_matter{under, float3(0.0F)};
            return lit_matter(site.encoding, drawn.matter, drawn.light);
        };
        return share > 0.0F || shadow > 0.0F ? glazed() : at.center();
    }
};

struct Caustics {
    shader_caustics record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const float2 raw = at.site.centered();
        const float frequency = metal::max(metal::sqrt(metal::length_squared(record.across) + metal::length_squared(record.down)), FLT_MIN);
        const auto warped = [&] {
            const float2 tide(metal::cospi(record.phase.x), metal::sinpi(record.phase.y));
            const float2 place = 0.5F * raw * frequency + 0.25F * tide;
            return raw + float2(gradient_noise(place, branch(record.seed, 0U)), gradient_noise(place, branch(record.seed, 1U))) * (record.turbulence / frequency);
        };
        const auto lit = [&] {
            const float2 point = record.turbulence > 0.0F ? warped() : raw;
            const float4 band = sinc(0.5F * at.site.pixel * record.across) * sinc(0.5F * at.site.pixel * record.down);
            const float4 phase = record.across * point.x + record.down * point.y + record.phase;
            const float4 slopes = record.distance * band * metal::sinpi(phase);
            const metal::float3x4 bends(record.across * record.across, record.down * record.down, record.across * record.down);
            const auto focus = [&](const float shift) {
                const float3 curvature = (M_PI_F * record.focusing) * ((record.distance * band * metal::cospi(phase + shift)) * bends);
                return 1.0F / metal::max((1.0F + curvature.x) * (1.0F + curvature.y) - curvature.z * curvature.z, FLT_EPSILON);
            };
            const float3 focused = record.dispersion != 0.0F ? float3(focus(-record.dispersion), focus(0.0F), focus(record.dispersion)) : float3(focus(0.0F));
            const float4 seen = at.clamped_linear()(at.site.position + float2(metal::dot(record.across, slopes), metal::dot(record.down, slopes)));
            return at.site.shown(float4(seen.rgb * metal::fma(focused - 1.0F, at.site.linear(at.site.colors[0]).rgb, 1.0F), seen.a));
        };
        return metal::any(record.distance > 0.0F) ? lit() : at.center();
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_NAMED_VIEW("glass_drops", Glazed<shader_glass_drops>);
INSTANTIATE_NAMED_EFFECT("image_glass_drops", Glazed<shader_glass_drops>);
INSTANTIATE_NAMED_VIEW("caustics", Caustics);
INSTANTIATE_NAMED_EFFECT("image_caustics", Caustics);
