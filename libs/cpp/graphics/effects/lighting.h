#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/material.h"
#include "graphics/shading/brdf.h"
#include "graphics/shading/fields.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto dielectric_index(const float f0) -> float {
    const float reflectance = metal::clamp(f0, 0.0F, metal::nextafter(1.0F, 0.0F));
    const float numerator = 1.0F + metal::sqrt(reflectance);
    return numerator * numerator / (1.0F - reflectance);
}

static inline auto mean_transmittance(const float depth, const float span) -> float { return metal::exp(-depth) * safe_div(optical_coverage(span), span, 1.0F); }

static inline auto coat_transmittance(const float3 extinction, const float2 thickness) -> float3 {
    const float3 depth = (2.0F * thickness.x) * extinction;
    const float3 span = (2.0F * (thickness.y - thickness.x)) * extinction;
    return float3(mean_transmittance(depth.x, span.x), mean_transmittance(depth.y, span.y), mean_transmittance(depth.z, span.z));
}

static inline auto film_color(const float3 base, const float cosine, const shader_finish_film film) -> float3 {
    const auto reflected = [&] {
        const float3 optical(film.thickness, film.refractive_index, film.substrate_index);
        return metal::mix(base, float3(1.0F), film.strength * shading::thin_film_reflectance(cosine, optical));
    };
    return film.strength > 0.0F && film.thickness > 0.0F ? reflected() : base;
}

#endif
