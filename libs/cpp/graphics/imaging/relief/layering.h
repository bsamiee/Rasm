#pragma once

#include "domain.h"
#ifdef __METAL_VERSION__
#include "../../shading/surface_properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Relief_layering {
    Relief_domain domain;
    float offset PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Height added to the second surface") USUAL(-0.02F, 0.02F);
    float transition PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Height difference over which one surface gives way to the other") USUAL(0.0F, 0.005F);
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Reach of the shade where the surfaces meet, 0 for none") USUAL(0.0F, 0.01F);
} Relief_layering;

static_assert(sizeof(Relief_layering) == 28U && alignof(Relief_layering) == 4U);
static_assert(__builtin_offsetof(Relief_layering, offset) == 16U && __builtin_offsetof(Relief_layering, radius) == 24U);

#ifdef __METAL_VERSION__

struct Layer_contact {
    float height;
    float share;
    float exposure;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto layer_contact(const Relief_layering layering, const float below, const float above, const float2 parting) -> Layer_contact {
    const float gap = above - below;
    const float width = layering.transition;
    const float share = width > 0.0F ? metal::saturate(0.5F + gap / width) : float(gap > 0.0F);
    const float rise = layering.radius > 0.0F ? metal::max(0.0F, metal::length(parting) - metal::abs(gap) / layering.radius) : 0.0F;
    return {metal::mix(below, above, share) + 0.5F * width * share * (1.0F - share), share, 0.5F + 0.5F * metal::rsqrt(1.0F + rise * rise)};
}

static inline auto roughness_mixed(const float first, const float second, const float share) -> float {
    const float2 squared = float2(first, second) * float2(first, second);
    return metal::sqrt(metal::sqrt(metal::mix(squared.x * squared.x, squared.y * squared.y, share)));
}

#endif
