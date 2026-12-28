#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "callable.h"
#include "graphics/effects/blur.h"
#include "graphics/effects/coverage.h"
#include "graphics/effects/layers/indirect_light.h"
#include "graphics/effects/light.h"
#include "graphics/imaging/camera/aperture.h"
#include "graphics/imaging/camera/flares.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Layer>
[[gnu::always_inline]] static inline auto spread_source(const Layer_site<Layer> at, const shader_light_source source, const float2 position) -> float3 {
    const float4 tap = at.clamped(position);
    return covered(source.coverage, with<&Site::position>(at.site, position), [&] { return tap; }) * source.bright(at.site.linear(tap));
}

struct Light_spread {
    shader_light_spread record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const float3 shares(record.shares);
        const auto layer = [&](const float share) {
            const float radius = record.radius * share;
            const auto tap = [&](const float2 point, const float weight) {
                const float held = weight * metal::exp(-record.falloff * safe_div(metal::length(point - at.site.position), radius));
                return metal::float2x4(held * float4(spread_source(at, record.source, point), 1.0F), float4(held));
            };
            return blur_disc(tap, Blur_footprint{at.site.position, radius, record.taps, record.sigma}, at.site.pixel).rgb;
        };
        const auto lit = [&] {
            const float3 spread = metal::all(shares == shares.x) ? layer(shares.x) : float3(layer(shares.x).r, layer(shares.y).g, layer(shares.z).b);
            const float3 emitted = record.join.core > 0.0F ? spread_source(at, record.source, at.site.position) : float3(0.0F);
            return at.site.shown(record.join(at.site.linear(at.center()), float4(shares * spread, 0.0F), emitted, at.site.ink(0U)));
        };
        return record.join.intensity > 0.0F && record.radius > 0.0F ? lit() : at.center();
    }
};

struct Lens_flare {
    shader_lens_flare record;

    auto operator()(const Site at) const -> float4 {
        const device float4* const colors = at.items<float4>();
        const device imaging_flare_element* const elements = reinterpret_cast<const device imaging_flare_element*>(colors + record.colors);
        const float2 source = anchor_point(record.lamp.anchor).xy / at.pixel;
        const Flare_view view = Flare_view::of(record.flare, record.lamp.radius, source, 1.0F, at.texel(), at.extent() / at.pixel);
        const auto element = [&](const uint index) { return imaging_flare_element(elements[index]); };
        const auto color = [&](const imaging_flare_ramp ramp, const float share) { return ramp.count > 0U ? ramp_sample(colors, ramp.first, ramp.count, ramp.offset, share) : float4(1.0F); };
        const float3 light = float3(record.lamp.light) * flare_elements(view, record.flare.elements, element, color);
        return metal::any(light > 0.0F) ? at.shown(at.linear(at.color) + float4(light, 0.0F)) : at.color;
    }
};

struct God_rays {
    shader_god_rays record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const auto lit = [&] {
            const auto tap = [&](const float2 position, const float radius, const float2 across) {
                const float2 point = at.site.bounds.xy + position + radius * across;
                const auto read = [&] {
                    const float3 light = spread_source(at, record.source, point);
                    return float4(light, metal::saturate(metal::max3(light.r, light.g, light.b)));
                };
                return at.site.contains(point) ? read() : float4(0.0F, 0.0F, 0.0F, 1.0F);
            };
            const float4 rays = shaft_light(record.shafts, at.site.position - at.site.bounds.xy, at.site.side(), tap);
            const float4 base = at.site.linear(at.center());
            return at.site.shown(float4((1.0F - rays.a) * base.rgb + at.site.linear(at.site.colors[0U]).rgb * rays.rgb, base.a));
        };
        return record.shafts.shade > 0.0F || metal::any(float3(record.shafts.lamp.light) > 0.0F) ? lit() : at.center();
    }
};

struct Indirect_light {
    effect_indirect_light record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const float4 base = at.site.linear(at.center());
        const auto matter = [&](const float2 offset) { return record.matter(at.site.linear(at.tap(offset)), 1.0F, 0.0F, base.a); };
        return at.site.shown(record.joined(base, indirect_light_around(record, at.site.draw(), matter), 0.0F));
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_NAMED_VIEW("light_spread", Light_spread);
INSTANTIATE_NAMED_VIEW("lens_flare", Lens_flare);
INSTANTIATE_NAMED_EFFECT("image_lens_flare", Lens_flare);
INSTANTIATE_NAMED_VIEW("god_rays", God_rays);
INSTANTIATE_NAMED_EFFECT("image_god_rays", God_rays);
INSTANTIATE_NAMED_VIEW("indirect_light", Indirect_light);
INSTANTIATE_NAMED_EFFECT("image_indirect_light", Indirect_light);
