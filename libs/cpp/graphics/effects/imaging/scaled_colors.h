#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/charts/cells.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/value_scale.h"

#ifdef __METAL_VERSION__
#include "graphics/effects/effect.h"
#include "graphics/imaging/analysis/differences.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) effect_measure : uint32_t {
    effect_measure_light MEANING("Lane of the linear light of the layer"),
    effect_measure_stored MEANING("Lane of its colors as they are stored, for a picture whose levels are data"),
    effect_measure_distance MEANING("Distance in Oklab from the layer to the picture beside it"),
    effect_measure_lightness MEANING("Step in lightness from the layer to that picture, above 0 where the picture is lighter")
} effect_measure;

typedef struct effect_scaled {
    field_response colors MEANING("Straight linear color at each share of the scale. Its knots follow the record");
    shading_value_scale scale;
    chart_isolines lines;
    packed_float3x2 alignment MEANING("Place in the layer to place in the picture, both from 0 to 1");
    effect_measure measure;
    field_lane lane;
    uint32_t reach MEANING("Pixels around each place searched for its match in the other picture, up to imaging_difference_most_reach");
    uint32_t reserved;
} effect_scaled;

static_assert(sizeof(effect_scaled) == 152U && alignof(effect_scaled) == 8U && __builtin_offsetof(effect_scaled, alignment) == 112U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Layer>
[[gnu::always_inline]] static inline auto drawn(const thread effect_scaled& record, const Layer_site<Layer> at) -> float4 {
    const Site site = at.site;
    const auto light = at.clamped_linear();
    const auto lane = [&](const float4 color) {
        const float4 straight = unpremultiply(color);
        return float2(record.lane == field_lane_luminance ? luminance(straight.rgb) : straight[uint(record.lane) & 3U], color.a);
    };
    const auto compared = [&](const float2 position) {
        const auto first = [&](const int2 shift) { return graphics::imaging::seen(light(position + site.pixel * float2(shift))); };
        const auto second = [&](const int2 shift) {
            const float2 place = transform(record.alignment) * float3((position + site.pixel * float2(shift) - site.bounds.xy) / site.extent(), 1.0F);
            return metal::all(place >= 0.0F && place <= 1.0F) ? graphics::imaging::seen(site.linear(site.image.sample(place))) : float4(0.0F);
        };
        const graphics::imaging::Step found = graphics::imaging::between(first, second, record.reach);
        return float2(record.measure == effect_measure_distance ? metal::length(found.change) : found.change.x, found.coverage);
    };
    const auto measured = [&](const float2 position) -> float2 {
        switch (record.measure) {
        case effect_measure_light:
            return lane(light(position));
        case effect_measure_stored:
            return lane(at.clamped(position));
        case effect_measure_distance:
        case effect_measure_lightness:
            return compared(position);
        }
    };
    const float2 center = measured(site.position);
    const auto steep = [&](const float2 axis) {
        const float2 low = site.within(site.position - site.pixel * axis);
        const float2 high = site.within(site.position + site.pixel * axis);
        const float span = metal::dot(high - low, axis);
        return span > 0.0F ? shading_value_scale_rise(record.scale, measured(low).x, measured(high).x) * (site.pixel / span) : 0.0F;
    };
    const bool stepped = record.lines.interval > 0.0F || (record.scale.interval > 0.0F && record.scale.banding > 0.0F);
    const float2 slope = stepped ? float2(steep(float2(1.0F, 0.0F)), steep(float2(0.0F, 1.0F))) : float2(0.0F);
    const float4 color = Value_colors::of(record.scale, shading_texture_table{}, record.colors, site.items<field_knot>()).across(center.x, slope);
    const float ink = graphics::charts::isoline_ink(record.lines, record.scale, center.x, slope);
    return site.shown(center.y * source_over(premultiply(color), premultiply(float4(record.lines.ink), ink)));
}

#endif
