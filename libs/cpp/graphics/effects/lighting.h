#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/material.h"
#include "graphics/shading/spectra.h"
#include "graphics/shading/transport.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto coat_transmittance(const float3 extinction, const float2 thickness) -> float3 {
    return metal::exp(-2.0F * thickness.x * extinction) * shading::survival_integral(2.0F * (thickness.y - thickness.x) * extinction);
}

static inline auto film_color(const float3 base, const float cosine, const shader_finish_film film) -> float3 {
    const auto reflected = [&] {
        const metal_film_layer layer{.thickness = film.thickness, .index = metal::max(film.refractive_index, 1.0F)};
        const Phasor substrate(metal::max(film.substrate_index, 1.0F));
        const Tristimulus light = observed(visible_light, illuminant_d65, [&](const Wavelengths at) { return film_light(cosine, at, layer, substrate).reflected; });
        return metal::mix(base, float3(1.0F), film.strength * light.reflectance());
    };
    return film.strength > 0.0F && film.thickness > 0.0F ? reflected() : base;
}

#endif
