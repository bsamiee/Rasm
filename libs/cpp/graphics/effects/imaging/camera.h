#pragma once

#include "graphics/imaging/camera/defocus.h"
#include "graphics/imaging/camera/flares.h"
#include "graphics/imaging/camera/glare.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/imaging/camera/diffraction.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_flare_lamp_reads = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct effect_defocus {
    imaging_defocus defocus MEANING("Blur as the plan of a picture takes it, its lengths in shares of the height of the layer");
    float depth PARAMETER(parameter_unit_meter,
        -1.0F,
        INFINITY,
        "Meters along the view to what each place shows, read at each place light comes from. 0 is unknown and stays sharp. Below 0 the radius holds for the whole layer") USUAL(0.1F, 100.0F);
} effect_defocus;

typedef struct effect_glare {
    imaging_glare glare;
    float from PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its light a place may spread, read at each place light comes from");
    float meters PARAMETER(
        parameter_unit_meter, -1.0F, INFINITY, "Meters from the lens to what each place shows, read at each place light comes from. Below 0 where the air states one distance for all of it")
        USUAL(1.0F, 1000.0F);
} effect_glare;

typedef struct effect_shafts {
    imaging_shafts shafts MEANING("Shafts, with the place of the lamp in points from the corner of the layer");
    float threshold PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Light at which a value starts to shine") USUAL(0.0F, 4.0F);
    float knee PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Light around the threshold over which it eases in") USUAL(0.0F, 1.0F);
    float from PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its light a place may send, read at each place light comes from");
} effect_shafts;

typedef struct effect_flare_lamp {
    imaging_flare flare MEANING("Lens the lamp is seen through, with the number of its elements");
    imaging_lamp lamp MEANING("Lamp, its place in points from the corner of the layer");
    uint32_t first MEANING("First of its elements among those of all lamps");
} effect_flare_lamp;

typedef struct effect_flare {
    uint32_t colors MEANING("Linear colors after the record");
    uint32_t lamps PARAMETER(parameter_unit_one, 0U, imaging_lamp_limit, "Rows of effect_flare_lamp after the colors. The rows of imaging_flare_element of all lamps follow them");
} effect_flare;

static_assert(sizeof(effect_defocus) == 292U && alignof(effect_defocus) == 4U && __builtin_offsetof(effect_defocus, depth) == 288U);
static_assert(sizeof(effect_glare) == 196U && alignof(effect_glare) == 4U && __builtin_offsetof(effect_glare, from) == 188U);
static_assert(sizeof(effect_shafts) == 232U && alignof(effect_shafts) == 4U && __builtin_offsetof(effect_shafts, from) == 228U);
static_assert(sizeof(effect_flare_lamp) == 552U && alignof(effect_flare_lamp) == 4U && __builtin_offsetof(effect_flare_lamp, lamp) == 364U && sizeof(effect_flare) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [FOCUS]

template <typename Layer, typename Read, typename Element>
[[gnu::always_inline]] static inline auto drawn(const thread effect_defocus& record, const Layer_site<Layer> at, const Effect_mask<Read> mask, const Effect_elements<Element> elements) -> float4 {
    const Site site = at;
    const bool measured = record.depth >= 0.0F;
    const imaging_defocus lens = record.defocus;
    const auto radius_at = [&](const float2 place) __attribute__((always_inline)) {
        const float2 inside = site.within(place);
        const float blur = measured ? lens_blur(lens, elements(inside).depth, (inside - site.bounds.xy) / site.extent()) : lens.radius;
        return metal::isfinite(blur) ? mask(inside) * metal::clamp(blur, -lens.limit, lens.limit) * site.extent().y : 0.0F;
    };
    return site.shown(defocused(lens, site.position, site.bounds, site.pixel, site.reads, site.draw(), !measured && !mask.varies, at.clamped_linear(), radius_at));
}

// --- [SPREADING]

template <typename Layer>
[[gnu::always_inline]] static inline auto light_at(const Layer_site<Layer> at, const float2 place) -> float4 {
    return at.site.linear(at.site.contains(at.site.position) ? at.clamped(place) : at.sample(place));
}

template <typename Layer, typename Read>
[[gnu::always_inline]] static inline auto drawn(const thread effect_glare& record, const Layer_site<Layer> at, const Effect_elements<Read> elements) -> float4 {
    const Site site = at;
    const auto sent = [&](const float2 offset) __attribute__((always_inline)) {
        const float2 place = site.position + site.pixel * offset;
        const effect_glare here = elements(site.within(place));
        return record.glare.sent(light_at(at, place), here.from, here.meters);
    };
    const float4 arriving = imaging_glare_gathered(record.glare, float(site.reads), math_tau * site.draw(), sent);
    const float3 moved = imaging_glare_moved(record.glare, 0.0F, true) * sent(float2(0.0F)).rgb;
    return site.shown(record.glare.joined(site.linear(site.color), arriving, moved, elements(site.within(site.position)).meters, 1.0F));
}

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread imaging_diffraction_view& record, const Layer_site<Layer> at) -> float4 {
    const Site site = at;
    const auto tap = [&](const float2 place) { return site.linear(at.sample(place)); };
    return site.shown(diffracted(record, site.position, site.items<float4>(), tap));
}

template <typename Layer, typename Read>
[[gnu::always_inline]] static inline auto drawn(const thread effect_shafts& record, const Layer_site<Layer> at, const Effect_elements<Read> elements) -> float4 {
    const Site site = at;
    const auto tap = [&](const float2 position, const float radius, const float2 across) __attribute__((always_inline)) {
        const float2 place = site.bounds.xy + position + radius * across;
        const auto read = [&]() __attribute__((always_inline)) {
            const float4 color = light_at(at, place);
            const float coverage = association(color.a);
            const float3 light = elements(site.within(place)).from * bright_light(color.rgb, record.threshold * coverage, record.knee * coverage);
            return float4(light, metal::saturate(metal::max3(light.r, light.g, light.b)));
        };
        return site.contains(place) ? read() : float4(0.0F, 0.0F, 0.0F, 1.0F);
    };
    const float4 rays = shaft_light(record.shafts, site.position - site.bounds.xy, site.side(), tap);
    const float4 base = site.linear(site.color);
    return site.shown(float4((1.0F - rays.a) * base.rgb + rays.rgb, base.a));
}

// --- [FLARES]

template <typename Layer>
[[gnu::always_inline]] static inline auto lamp_measured(const thread imaging_lamp& lamp, const Layer_site<Layer> at) -> float3 {
    const Site site = at;
    const float2 source = site.bounds.xy + anchor_point(lamp.anchor).xy;
    const Steps<uint(effect_flare_lamp_reads)> reads(lamp.radius * site.side() > site.pixel ? float(effect_flare_lamp_reads) : 1.0F);
    const auto read = [&] {
        const float4 seen = fold(reads, float4(0.0F), [&](const uint index, const float4 held) {
            const float2 place = source + lamp.radius * site.side() * fibonacci_point(index, reads.count).disc();
            return held + (site.contains(place) ? float4(site.linear(at.sample(place)).rgb, 1.0F) : float4(0.0F));
        });
        return metal::mix(float3(1.0F), seen.rgb / metal::max(seen.a, 1.0F), seen.a > 0.0F ? lamp.measured : 0.0F);
    };
    return float3(lamp.light) * (lamp.measured > 0.0F ? read() : float3(1.0F));
}

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread effect_flare& record, const Layer_site<Layer> at) -> float4 {
    const Site site = at;
    const device float4* const colors = site.items<float4>();
    const device auto* const lamps = reinterpret_cast<const device effect_flare_lamp*>(colors + record.colors);
    const device auto* const elements = reinterpret_cast<const device imaging_flare_element*>(lamps + record.lamps);
    const auto color = [&](const imaging_flare_ramp ramp, const float share) { return ramp.count > 0U ? ramp_sample(colors, ramp.first, ramp.count, ramp.offset, share) : float4(1.0F); };
    const float3 light = fold(Steps<uint(imaging_lamp_limit)>(record.lamps), float3(0.0F), [&](const uint index, const float3 held) {
        const effect_flare_lamp seen = lamps[index];
        const Flare_view view = Flare_view::of(seen.flare, seen.lamp.radius, anchor_point(seen.lamp.anchor).xy / site.pixel, 1.0F, site.texel(), site.extent() / site.pixel);
        const float3 arriving = flare_elements(view, seen.flare.elements, Clear_glass{}, [&](const uint row) { return imaging_flare_element(elements[seen.first + row]); }, color);
        return held + (metal::any(arriving > 0.0F) ? arriving * lamp_measured(seen.lamp, at) : float3(0.0F));
    });
    return metal::any(light > 0.0F) ? site.shown(site.linear(site.color) + float4(light, 0.0F)) : site.color;
}
#endif
