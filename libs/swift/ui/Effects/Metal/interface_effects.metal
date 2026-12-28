#include <metal_stdlib>

#include "callable.h"
#include "graphics/effects/coverage.h"
#include "graphics/effects/glass.h"
#include "graphics/effects/interface.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/random/sequences.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto composited(const Site at, const float4 overlay) -> float4 { return at.shown(source_over(at.linear(at.color), overlay)); }

static inline auto falloff(const float fraction, const float power) -> float { return coverage_falloff(1.0F - metal::smoothstep(0.0F, 1.0F, fraction), power); }

// --- [ATTENTION]

struct Pointer_light {
    shader_pointer_light record;

    auto operator()(const Site at) const -> float4 {
        const float2 point = at.position - at.bounds.xy;
        const float distance = region_contour(point, {.rectangle = float4(0.0F, 0.0F, at.bounds.zw), .radii = record.radii, .smoothness = 1.0F}).distance;
        const float border = outline_coverage(distance, record.border, at.pixel);
        const float fill = shape_coverage(distance, at.pixel);
        const float intensity = record.presence * falloff(metal::fast::length(point - record.position) / record.radius, record.falloff);
        return composited(at, premultiply(record.color, intensity * metal::mix(fill * record.fill, 1.0F, border)));
    }
};

struct Spotlight {
    shader_spotlight record;

    auto shade(const Site at, const float4 original) const -> float4 {
        const device effect_layer_region* const regions = at.items<effect_layer_region>();
        const float2 point = at.position - at.bounds.xy;
        const float4 current = at.linear(original);
        const float distance = fold(Steps<effect_layer_most_regions>(record.regions), metal::max3(record.feather, record.rim, at.pixel), [&](const uint index, const float held) {
            return region_outside(point, regions[index]) < metal::max(held, 1e-4F) ? metal::min(held, region_contour(point, regions[index]).distance) : held;
        });
        const float outside = 1.0F - falloff(distance / metal::max(record.feather, at.pixel), record.falloff);
        const float3 resting = metal::mix(current.rgb, float3(luminance(current.rgb)), record.desaturation * outside);
        const float rim = record.rim > 0.0F && distance > 0.0F ? falloff(distance / record.rim, record.falloff) : 0.0F;
        const float4 dimmed = source_over(float4(resting, current.a), premultiply(record.dim, outside));
        return at.shown(source_over(dimmed, premultiply(record.rim_color, rim)));
    }

    template <typename At>
    [[gnu::always_inline]] auto shaded(const At place) const -> float4 {
        const Site at(place);
        const float4 original = place.center();
        return at.contains(at.position) && (record.dim.a > 0.0F || record.rim_color.a > 0.0F || record.desaturation > 0.0F) ? shade(at, original) : original;
    }
};

struct Color_spotlight {
    Spotlight held;

    auto operator()(const Site at) const -> float4 { return held.shaded(at); }
};

struct Layer_spotlight {
    Spotlight held;

    template <typename Layer>
    [[gnu::always_inline]] auto operator()(const Layer_site<Layer> at) const -> float4 {
        return held.shaded(at);
    }
};

struct Voice_orb {
    shader_voice_orb record;

    auto fluid(const float3 at, const float2 loop) const -> float3 {
        const float radius = metal::length(at);
        const float2 around = rotation(record.swirl * (1.0F + record.agitation) * (1.0F - radius) + loop.y) * at.xz;
        const float3 spun = record.frequency * (1.0F + record.agitation) * float3(around.x, at.y, around.y);
        const float3 drift(0.0F, loop);
        const float2 waves(gradient_noise(spun + drift, record.seed), gradient_noise(spun.yzx - drift, branch(record.seed, 1U)));
        const float2 across = waves * safe_div(record.turbulence, record.sheet);
        const float2 sheets = record.sheet > 0.0F ? metal::exp(-across * across) : float2(0.0F);
        const float3 shells = metal::saturate(1.0F - metal::abs(2.0F * radius - float3(0.0F, 1.0F, 2.0F)));
        const float energy = record.resting + record.level + metal::dot(float3(record.bands), shells);
        const float3 ribbons = record.ribbon.rgb * (record.ribbon.a * record.ribbon_gain * sheets.x * sheets.y);
        return record.haze * record.color.rgb + energy * (0.5F * (sheets.x + sheets.y) * record.color.rgb + ribbons);
    }

    auto operator()(const Site at) const -> float4 {
        const float radius = metal::max(at.pixel, 0.5F * metal::min(at.bounds.z, at.bounds.w) - record.rim);
        const float2 position = at.centered() / radius;
        const float distance = (metal::length(position) - 1.0F) * radius;
        const float coverage = shape_coverage(distance, at.pixel);
        const float halo = record.color.a * record.halo_gain * (record.resting + record.level)
                           * blurred_coverage(metal::max(distance, 0.0F), metal::max(record.rim / float(shader_shadow_deviations), at.pixel)) * (1.0F - coverage);
        const auto body = [&]() -> Lit_matter {
            const float facing = metal::sqrt(metal::max(1.0F - metal::length_squared(position), 0.0F));
            const float step = 2.0F * facing / float(shader_orb_steps);
            const float kept = metal::exp(-record.depth * step);
            const float2 loop = bearing(math_tau * record.phase);
            const float offset = sample_sequence(as_type<uint2>(int2(at.position / at.pixel)), 0U, record.seed)(0U).scalar();
            const float4 marched = fold(Steps<shader_orb_steps>(), float4(0.0F, 0.0F, 0.0F, 1.0F), [&](const uint index, const float4 held) {
                const float3 place(position, facing - step * (float(index) + offset));
                return float4(held.rgb + held.a * (1.0F - kept) * fluid(place, loop), held.a * kept);
            });
            const float opacity = metal::mix(record.opacity.y, record.opacity.x, marched.a) * record.color.a;
            const Illumination light{record.room, at.items<shader_finish_light>()};
            const float variance = metal::min(at.pixel / (radius * metal::max(facing, at.pixel / radius)), 1.0F);
            const float3 gloss = light.reflected(safe_normalize(float3(position, metal::max(facing, FLT_EPSILON))), record.index, variance * variance / 12.0F);
            return {coverage * float4(record.emission * record.color.a * marched.rgb, opacity), coverage * record.color.a * gloss};
        };
        const auto drawn = [&] {
            const Lit_matter orb = coverage > 0.0F ? body() : Lit_matter{float4(0.0F), float3(0.0F)};
            return lit_matter(at.encoding, source_over(at.linear(at.color), orb.matter), orb.light + halo * record.color.rgb);
        };
        return coverage > 0.0F || halo > float(HALF_EPSILON) ? drawn() : at.color;
    }
};

// --- [CONTROLS]

struct Hold_fill {
    shader_hold_fill record;

    auto operator()(const Site at) const -> float4 {
        const float2 local = at.position - at.bounds.xy;
        const float distance = region_contour(local, record.region).distance;
        const float radial = metal::fast::length(local - record.press) - record.radius;
        const float mask = shape_coverage(distance, at.pixel);
        const float fill = record.progress <= 0.0F ? 0.0F : record.progress >= 1.0F ? mask : shape_coverage(metal::max(distance, radial), at.pixel);
        const float active = float(record.progress > 0.0F && record.progress < 1.0F);
        const float rim = active * outline_coverage(radial, record.edge, at.pixel) * mask;
        const float wake = record.wake.x > 0.0F ? active * metal::exp(-metal::max(-radial, 0.0F) / record.wake.x) * fill : 0.0F;
        const float4 body = float4(record.fill.rgb + record.rim.rgb * (record.wake.y * wake), record.fill.a);
        return composited(at, source_over(premultiply(body, fill), premultiply(record.rim, rim)));
    }
};

struct Scan_reveal {
    shader_scan_reveal record;

    auto operator()(const Site at) const -> float4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        constexpr metal::sampler nearest(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::nearest);
        const auto revealed = [&] {
            const float2 uv = at.uv();
            const float span = metal::dot(metal::abs(record.axis), at.bounds.zw);
            const float wave = metal::mix(-record.width, span + record.width, record.progress);
            const float distance = wave - (metal::dot(at.centered(), record.axis) + 0.5F * span);
            const float inner = metal::min(record.width * record.feather, record.width - at.pixel);
            const float band = 1.0F - metal::smoothstep(inner, record.width, metal::abs(distance));
            const float edge = band > 0.0F ? float(at.image.sample(linear, uv).r) : 0.0F;
            const float decay = distance > 0.0F ? metal::fast::exp(-distance / record.decay) * metal::smoothstep(0.0F, record.width, distance) : 0.0F;
            const auto wake = [&] {
                const float region = float(at.image.sample(nearest, uv).g);
                const uint key = as_type<uint>(region);
                const float tint = key != 0U ? unit_draws(key).x : 0.0F;
                const float2 coordinate = (at.position - at.bounds.xy) / record.grid;
                const float2 fraction = metal::fract(coordinate);
                const float2 grid = metal::min(fraction, 1.0F - fraction) * record.grid;
                const float guide = 1.0F - metal::smoothstep(0.0F, at.pixel, metal::min(grid.x, grid.y));
                return source_over(premultiply(record.tint, tint), premultiply(record.color, guide * record.guides)) * decay;
            };
            const float active = metal::smoothstep(0.0F, record.fade, 1.0F - record.progress);
            const float4 crest = premultiply(record.color, metal::saturate(band * (record.base + edge)));
            return composited(at, source_over(decay > 0.0F ? wake() : float4(0.0F), crest) * active);
        };
        return record.progress > 0.0F && record.progress < 1.0F ? revealed() : at.color;
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

INSTANTIATE_NAMED_VIEW("pointer_light", Pointer_light);
INSTANTIATE_NAMED_EFFECT("image_pointer_light", Pointer_light);
INSTANTIATE_NAMED_VIEW("spotlight", Layer_spotlight);
INSTANTIATE_NAMED_EFFECT("image_spotlight", Layer_spotlight);
INSTANTIATE_NAMED_VIEW("spotlight_color", Color_spotlight);
INSTANTIATE_NAMED_EFFECT("image_spotlight_color", Color_spotlight);
INSTANTIATE_NAMED_VIEW("voice_orb", Voice_orb);
INSTANTIATE_NAMED_EFFECT("image_voice_orb", Voice_orb);
INSTANTIATE_NAMED_VIEW("hold_fill", Hold_fill);
INSTANTIATE_NAMED_EFFECT("image_hold_fill", Hold_fill);
INSTANTIATE_NAMED_VIEW("scan_reveal", Scan_reveal);
INSTANTIATE_NAMED_EFFECT("image_scan_reveal", Scan_reveal);
