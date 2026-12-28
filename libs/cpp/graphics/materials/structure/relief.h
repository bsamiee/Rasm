#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_fracture_walls {
    float amplitude PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance a wall strays from its plane over the reach");
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Longest wavelength of the wall");
    float hurst PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Self-affine exponent, 0.8 for broken stone and 0.45 for sandstone");
    float ductility PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Facets with sharp kinks at 0 and flowing bends at 1");
} material_fracture_walls;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

template <uint Most = wander_octaves>
static inline auto broken_face(const material_fracture_walls walls, const Surface_location at, const uint seed, const float3 origin = 0.0F) -> Dual<3> {
    return wander<Most>(at.point, walls.reach, walls.hurst, walls.ductility, at.footprint(), seed, origin).relief(0) * walls.amplitude;
}

#endif
