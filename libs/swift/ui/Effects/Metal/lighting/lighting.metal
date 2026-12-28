#include <SwiftUI/SwiftUI_Metal.h>

#include <metal_stdlib>

#include "graphics/effects/blur.h"
#include "graphics/effects/coverage.h"
#include "graphics/effects/light.h"
#include "graphics/imaging/camera/aperture.h"
#include "graphics/imaging/camera/flares.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "view.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Flare_colors {
    const device float4* colors;

    auto read(const uint2 index) const -> float4 { return colors[index.x]; }
};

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
            const float4 tint(at.site.light(0U), float(at.site.colors[0U].a));
            return at.site.shown(record.join(at.site.linear(at.center()), float4(shares * spread, 0.0F), emitted, tint));
        };
        return record.join.intensity > 0.0F && record.radius > 0.0F ? lit() : at.center();
    }
};

struct Lens_flare {
    Flare_layer record;

    auto operator()(const Site at) const -> float4 {
        const float side = metal::rsqrt(metal::length_squared(float2(record.frame.rows[0])));
        const float4 primary = at.ink(0U);
        const float4 ghost_tint = at.ink(1U);
        const Flare_colors colors{at.items<float4>()};
        const auto spectrum = [&](const Flare_ramp ramp, const float place) {
            const float4 tint = ramp.first == record.spectra.ghosts.first ? ghost_tint : primary;
            return float4(ramp_sample(colors, ramp.first, ramp.count, ramp.offset, place).rgb * tint.rgb, tint.a);
        };
        const float3 light = flare_light(record, float3((at.position - at.bounds.xy) * (side / at.side()), side), spectrum).rgb;
        return metal::any(light > 0.0F) ? at.shown(at.linear(at.color) + float4(light, 0.0F)) : at.color;
    }
};

struct God_rays {
    shader_god_rays record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const auto lit = [&] {
            const auto tap = [&](const float2 position) {
                const float2 point = at.site.bounds.xy + position;
                return at.site.contains(point) ? spread_source(at, record.source, point) : float3(0.0F);
            };
            const float3 rays = ray_light(record.march, at.site.position - at.site.bounds.xy, tap).rgb;
            return at.site.shown(at.site.linear(at.center()) + float4(at.site.linear(at.site.colors[0U]).rgb * rays, 0.0F));
        };
        return record.march.gain > 0.0F ? lit() : at.center();
    }
};

struct Rim_light {
    shader_rim_light record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const float4 center = at.center();
        const auto rimmed = [&] {
            const float2 fall = -central_difference([&](const float2 offset) { return float(at.tap(offset).a); }, float2(0.0F), record.width);
            const float rim = metal::saturate(metal::dot(fall, record.facing));
            return lit_surface(at.site.encoding, center, at.site.linear(at.site.colors[0U]).rgb * (rim * record.intensity));
        };
        return center.a < 1e-4F ? center : rimmed();
    }
};

struct Backlit_tile {
    shader_backlit_tile record;

    auto operator()(const Site at) const -> float4 {
        const float2 half_size = at.half_size();
        const float radius = metal::max(record.radius, metal::min(half_size.x, half_size.y) * record.rounding);
        const Shape_contour edge = Shape_contour::of(Rounded_rectangle{half_size * record.fill, float4(radius), 1.0F}, at.centered());
        const float d = edge.distance;
        const float glow = gaussian_weight(metal::max(d, 0.0F) * metal::max(d, 0.0F), record.falloff) * record.strength;
        const float bevel = metal::saturate(0.5F + 0.5F * metal::dot(edge.slope, record.facing));
        const float4 tile = float4(at.colors[1]) * shape_coverage(d, at.pixel);
        const float4 lit = lit_space(at.encoding, tile, at.light(0U) * (float(at.colors[0].a) * (glow + outline_coverage(d, at.pixel, at.pixel) * bevel)));
        return blend_normal_premul(lit, at.color);
    }
};

struct Gathered_light {
    shader_gathered_light record;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        const float4 base = at.site.linear(at.center());
        const float threshold = record.relative * metal::max3(base.r, base.g, base.b);
        const float2 start = pixel_bearing(at.site.position, at.site.pixel);
        const Steps<shader_most_gather_rays> rays(record.rays);
        const Steps<shader_most_gather_steps> steps(record.steps);
        const auto traced = [&](const float2 heading, const float) {
            const auto stepped = [&](const uint step, const float4 held) {
                const float distance = record.reach * float(step + 1U) / float(steps.count);
                const float4 tap = at.site.linear(at.tap(heading * distance));
                const float kept = metal::exp(-record.falloff * distance);
                const float3 light = kept * bright_light(tap.rgb, metal::fma(record.threshold, tap.a, threshold), record.knee * tap.a);
                return float4(light, metal::max(held.a, kept * metal::saturate(tap.a - base.a)));
            };
            return fold(steps, float4(0.0F), stepped, [](const float4 held) { return metal::all(held.rgb == 0.0F); });
        };
        const float count = float(metal::max(rays.count, 1U));
        const float4 gathered = radial_sum(rays, float4(0.0F), start, math_tau / count, traced) / count;
        const float4 shaded(base.rgb * (1.0F - record.occlusion * gathered.a), base.a);
        return lit_matter(at.site.encoding, shaded, gathered.rgb * (record.intensity * metal::mix(base.a, 1.0F, record.spill)));
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_NAMED_VIEW("light_spread", Light_spread);
INSTANTIATE_NAMED_VIEW("lens_flare", Lens_flare);
INSTANTIATE_NAMED_VIEW("god_rays", God_rays);
INSTANTIATE_NAMED_VIEW("rim_light", Rim_light);
INSTANTIATE_NAMED_EFFECT("image_rim_light", Rim_light);
INSTANTIATE_NAMED_VIEW("backlit_tile", Backlit_tile);
INSTANTIATE_NAMED_EFFECT("image_backlit_tile", Backlit_tile);
INSTANTIATE_NAMED_VIEW("gathered_light", Gathered_light);
INSTANTIATE_NAMED_EFFECT("image_gathered_light", Gathered_light);
