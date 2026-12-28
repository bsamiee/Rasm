#pragma once

#include "graphics/imaging/camera/flares.h"
#include "graphics/imaging/camera/glare.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/imaging/camera/defocus.h"
#include "graphics/imaging/camera/point_spread.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct effect_glare {
    imaging_glare glare;
    float from PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its light a place may spread, read at each place light comes from");
} effect_glare;

typedef struct effect_shafts {
    imaging_shafts shafts MEANING("Shafts, with the place of the lamp in points from the corner of the layer");
    float threshold PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Light at which a value starts to shine") USUAL(0.0F, 4.0F);
    float knee PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Light around the threshold over which it eases in") USUAL(0.0F, 1.0F);
    float from PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its light a place may send, read at each place light comes from");
} effect_shafts;

typedef struct effect_flare {
    imaging_flare flare;
    imaging_lamp lamp MEANING("Lamp, its place in points from the corner of the layer");
    uint32_t colors MEANING("Linear colors after the record, before the rows of imaging_flare_element");
} effect_flare;

static_assert(sizeof(effect_glare) == 192U && alignof(effect_glare) == 4U && __builtin_offsetof(effect_glare, from) == 188U);
static_assert(sizeof(effect_shafts) == 232U && alignof(effect_shafts) == 4U && __builtin_offsetof(effect_shafts, from) == 228U);
static_assert(sizeof(effect_flare) == 516U && alignof(effect_flare) == 4U && __builtin_offsetof(effect_flare, lamp) == 328U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [FOCUS]

template <typename Layer, typename Read>
[[gnu::always_inline]] static inline auto drawn(const thread imaging_defocus_view& record, const Layer_site<Layer> at, const Effect_mask<Read> mask) -> float4 {
    const Site site = at;
    const auto radius_at = [&](const float2 place) { return record.radius * mask(site.within(place)); };
    return site.shown(defocused(record, site.position, site.bounds, site.pixel, site.reads, at.clamped_linear(), radius_at));
}

// --- [SPREADING]

template <typename Layer, typename Read>
[[gnu::always_inline]] static inline auto light_sent(const Layer_site<Layer> at, const Effect_elements<Read> elements, const float2 place, const float threshold, const float knee) -> float3 {
    const float4 color = at.site.linear(at.site.contains(at.site.position) ? at.clamped(place) : at.sample(place));
    const float coverage = association(color.a);
    return elements(at.site.within(place)).from * bright_light(color.rgb, threshold * coverage, knee * coverage);
}

template <typename Layer, typename Read>
[[gnu::always_inline]] static inline auto drawn(const thread effect_glare& record, const Layer_site<Layer> at, const Effect_elements<Read> elements) -> float4 {
    const Site site = at;
    const auto sent = [&](const float2 offset) __attribute__((always_inline)) { return light_sent(at, elements, site.position + site.pixel * offset, record.glare.threshold, record.glare.knee); };
    const float3 arriving = imaging_glare_gathered(record.glare, float(site.reads), math_tau * site.draw(), sent);
    return site.shown(imaging_glare_joined(record.glare, site.linear(site.color), arriving, imaging_glare_moved(record.glare, 0.0F, true) * sent(float2(0.0F)), 0.0F));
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
            const float3 light = light_sent(at, elements, place, record.threshold, record.knee);
            return float4(light, metal::saturate(metal::max3(light.r, light.g, light.b)));
        };
        return site.contains(place) ? read() : float4(0.0F, 0.0F, 0.0F, 1.0F);
    };
    const float4 rays = shaft_light(record.shafts, site.position - site.bounds.xy, site.side(), tap);
    const float4 base = site.linear(site.color);
    return site.shown(float4((1.0F - rays.a) * base.rgb + rays.rgb, base.a));
}

// --- [FLARES]

[[gnu::always_inline]] static inline auto drawn(const thread effect_flare& record, const Site at) -> float4 {
    const device float4* const colors = at.items<float4>();
    const device auto* const elements = reinterpret_cast<const device imaging_flare_element*>(colors + record.colors);
    const float2 source = anchor_point(record.lamp.anchor).xy / at.pixel;
    const Flare_view view = Flare_view::of(record.flare, record.lamp.radius, source, 1.0F, at.texel(), at.extent() / at.pixel);
    const auto element = [&](const uint index) { return imaging_flare_element(elements[index]); };
    const auto color = [&](const imaging_flare_ramp ramp, const float share) { return ramp.count > 0U ? ramp_sample(colors, ramp.first, ramp.count, ramp.offset, share) : float4(1.0F); };
    const float3 light = float3(record.lamp.light) * flare_elements(view, record.flare.elements, element, color);
    return metal::any(light > 0.0F) ? at.shown(at.linear(at.color) + float4(light, 0.0F)) : at.color;
}
#endif
