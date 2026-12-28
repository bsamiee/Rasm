#pragma once

#include "domain.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Relief_curvature {
    float radius PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Radius of the disc the surface is averaged over before it is measured") USUAL(0.0005F, 0.02F);
} Relief_curvature;

static_assert(sizeof(Relief_curvature) == 4U && alignof(Relief_curvature) == 4U);

#ifdef __METAL_VERSION__

#include "graphics/shading/numerics/dual.h"

struct Principal_curvature {
    float2 convexity;
    float2 axis;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto principal_curvature(const Dual<2> surface, const float2 texel_size) -> Principal_curvature {
    const float2 p = safe_div(surface.slope, texel_size);
    const float3 metric(1.0F + p.x * p.x, p.x * p.y, 1.0F + p.y * p.y);
    const float determinant = 1.0F + metal::length_squared(p);
    const float3 bend = safe_div(float3(surface.curvature[0], surface.curvature[1].y), float3(texel_size.x * texel_size, texel_size.y * texel_size.y));
    const float3 form = -bend * metal::rsqrt(determinant);
    const float mean = 0.5F * metal::dot(form, float3(metric.z, -2.0F * metric.y, metric.x)) / determinant;
    const float gauss = (form.x * form.z - form.y * form.y) / determinant;
    const float spread = metal::sqrt(metal::max(0.0F, mean * mean - gauss));
    const float3 residual = form - (mean + spread) * metric;
    const float2 first(-residual.y, residual.x);
    const float2 second(-residual.z, residual.y);
    const float2 axis = safe_normalize(metal::length_squared(first) > metal::length_squared(second) ? first : second);
    return present(mean) ? Principal_curvature{mean + float2(spread, -spread), axis} : Principal_curvature{};
}

#endif
