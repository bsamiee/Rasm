#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/material.h"
#include "graphics/shading/brdf.h"
#include "graphics/shading/fields.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto dielectric_index(const float f0) -> float {
    const float root = metal::sqrt(metal::saturate(f0));
    return safe_div(1.0F + root, 1.0F - root, FLT_MAX);
}

static inline auto mean_transmittance(const float first_depth, const float last_depth) -> float {
    const float span = last_depth - first_depth;
    return metal::exp(-first_depth) * safe_div(optical_coverage(span), span, 1.0F);
}

static inline auto coat_transmittance(const float3 extinction, const float2 thickness) -> float3 {
    const metal::float2x3 depths(2.0F * thickness.x * extinction, 2.0F * thickness.y * extinction);
    return float3(mean_transmittance(depths[0].x, depths[1].x), mean_transmittance(depths[0].y, depths[1].y), mean_transmittance(depths[0].z, depths[1].z));
}

static inline auto film_color(const float3 base, const float cosine, const shader_finish_film film) -> float3 {
    const auto reflected = [&] {
        const float3 optical(film.thickness, film.refractive_index, film.substrate_index);
        return metal::mix(base, float3(1.0F), film.strength * shading::thin_film_reflectance(cosine, optical));
    };
    return film.strength > 0.0F && film.thickness > 0.0F ? reflected() : base;
}

#endif
