#pragma once

#include "../../shading/primitives.h"

#ifdef __METAL_VERSION__
#include "../../shading/color.h"
#include "../../shading/lines.h"
#include "../../shading/fields.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Engraving {
    packed_float2 angles;
    float spacing;
    float bend;
    uint32_t relief;
} Engraving;

static_assert(sizeof(Engraving) == 20U && alignof(Engraving) == 4U);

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
    constexpr float3 hatched(0.0F, 0.92F, 0.85F);
    constexpr float3 crosshatched(0.4F, 1.0F, 0.75F);
    const float shade = 1.0F - metal::saturate(straight_luma(color));
    const auto uninked = [&](const float angle, const float3 tones) {
        const float2 normal = bearing(angle) / record.spacing;
        const float width = metal::smoothstep(tones.x, tones.y, shade) * tones.z;
        return 1.0F - shading::strip_coverage(metal::dot(normal, point + relief * record.bend), pixel * metal::dot(metal::abs(normal), float2(1.0F)), width);
    };
    return metal::mix(paper, ink, 1.0F - uninked(record.angles.x, hatched) * uninked(record.angles.y, crosshatched)) * color.a;
}
#endif
