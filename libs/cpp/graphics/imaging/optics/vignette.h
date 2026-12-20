#pragma once

#include "../../shading/fields.h"
#include "../../shading/primitives.h"
#include "../../shading/projections.h"

#ifdef __METAL_VERSION__
#include "../../shading/optics.h"
#endif

// --- [MODELS] --------------------------------------------------------------------------

typedef struct Pull_illumination_parameters {
    metal_table_texture color;
    metal_projection_parameters lens;
    float alpha;
    float reach;
    float highlights;
    uint32_t reserved;
} Pull_illumination_parameters;

typedef struct Pull_coverage_parameters {
    metal_table_texture color;
    metal_field_program_parameters program;
    float alpha;
    float band;
    float highlights;
    uint32_t reserved;
} Pull_coverage_parameters;

static_assert(sizeof(Pull_illumination_parameters) == 112U && alignof(Pull_illumination_parameters) == 8U);
static_assert(sizeof(Pull_coverage_parameters) == 32U && alignof(Pull_coverage_parameters) == 8U);
static_assert(__builtin_offsetof(Pull_illumination_parameters, lens) == 8U && __builtin_offsetof(Pull_illumination_parameters, alpha) == 96U);
static_assert(__builtin_offsetof(Pull_coverage_parameters, program) == 8U && __builtin_offsetof(Pull_coverage_parameters, alpha) == 16U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto vignette_natural(const float3 direction, const float reach) -> float {
    const float axial = metal::max(direction.z, 0.0F);
    const float lit = relative_illumination(axial * axial, reach * metal::length_squared(direction.xy));
    return reach > 0.0F && metal::isfinite(lit) ? metal::saturate(1.0F - lit) : 0.0F;
}

static inline auto vignette_pull(const float4 color, const float4 tint, const float highlights) -> float4 {
    const float peak = metal::max3(color.r, color.g, color.b);
    const float protection = highlights > 0.0F && color.a > 0.0F ? highlights * metal::smoothstep(0.0F, color.a, peak) : 0.0F;
    const float amount = metal::saturate(tint.a * (1.0F - protection));
    const auto attenuated = [&] {
        const float3 toward = color.a > 0.0F ? tint.rgb * color.a : float3(0.0F);
        return float4(amount == 1.0F ? toward : metal::mix(color.rgb, toward, amount), color.a);
    };
    return amount > 0.0F ? attenuated() : color;
}
#endif
