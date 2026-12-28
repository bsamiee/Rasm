#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/fields/lines.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Engraved_lines {
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction the lines follow one another in");
    float onset PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Darkness the lines begin at");
    float full PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Darkness they reach their full width at");
    float width PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Widest line as a share of the spacing");
} Engraved_lines;

typedef struct Engraving {
    Engraved_lines first;
    Engraved_lines crossing;
    float spacing;
    float bend;
    uint32_t relief;
} Engraving;

static_assert(sizeof(Engraved_lines) == 16U && sizeof(Engraving) == 44U && alignof(Engraving) == 4U);

// --- [LINES]

PRESET Engraved_lines engraved_lines_first = {.angle = 0.6108652F, .full = 0.92F, .width = 0.85F};
PRESET Engraved_lines engraved_lines_crossing = {.angle = 2.0071286F, .onset = 0.4F, .full = 1.0F, .width = 0.75F};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
template <typename Tap>
static inline auto engraving_relief(const float2 point, const Engraving settings, const Tap tap) -> float2 {
    const auto relief = [&] {
        const float4 sample = tap(point);
        const float share = metal::saturate(sample.a);
        const float height = sample.r / translucency(sample.a);
        const auto height_at = [&](const float2 at) {
            const float4 neighbor = tap(at);
            return metal::mix(height, neighbor.r / translucency(neighbor.a), metal::saturate(neighbor.a));
        };
        return settings.relief == 1U ? 0.5F * share * central_difference(height_at, point, 1.0F) : share > 0.0F ? 2.0F * sample.rg - share : float2(0.0F);
    };
    return settings.bend != 0.0F && settings.relief != 0U ? relief() : float2(0.0F);
}

static inline auto engraved(const float4 color, const float2 point, const float2 relief, const float pixel, const float4 ink, const float4 paper, const Engraving record) -> float4 {
    const float shade = 1.0F - metal::saturate(straight_luma(color));
    const auto uninked = [&](const Engraved_lines lines) {
        const float2 normal = bearing(lines.angle) / record.spacing;
        const float width = lines.width * metal::smoothstep(lines.onset, lines.full, shade);
        return 1.0F - shading::strip_coverage(metal::dot(normal, point + relief * record.bend), pixel * metal::dot(metal::abs(normal), float2(1.0F)), width);
    };
    return metal::mix(paper, ink, 1.0F - uninked(record.first) * uninked(record.crossing)) * color.a;
}
#endif
