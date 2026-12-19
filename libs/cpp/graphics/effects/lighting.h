#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/material.h"
#include "graphics/shading/brdf.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto film_color(const float3 base, const float angle, const shader_finish_film film) -> float3 {
    const float3 optical(film.thickness, film.refractive_index, film.substrate_index);
    return base + film.strength * shading::thin_film_reflectance(angle, optical) * (1.0F - base);
}

#endif
