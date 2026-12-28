#pragma once

#include "graphics/imaging/camera/lens.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"
#include "graphics/shading/varying.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { defocus_reach_limit = 64 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Defocus_radius {
    metal_varying_parameters scale MEANING("Radius in pixels at infinity, or a factor on that of the lens where it states a focal length");
    Lens_focus focus;
    float limit MEANING("Widest radius in pixels");
    metal_projection_parameters projection;
    packed_float3 normal MEANING("Normal of the focus plane in camera space, through the focus distance on the optical axis");
} Defocus_radius;

typedef struct Defocus_gather {
    Lens_pupil pupil;
    packed_float4 channel_scale MEANING("Blur of red, green, blue and alpha over the radius, as a lens focuses each color at its own distance");
    float limit MEANING("Widest radius in pixels");
    float highlights PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Stops of weight white light gains over black, which stands in for clipped highlights");
    metal_table_texture depth;
    metal_wrap_mode_code border;
    uint32_t reserved;
} Defocus_gather;

static_assert(sizeof(Defocus_radius) == 144U && alignof(Defocus_radius) == 8U);
static_assert(sizeof(Defocus_gather) == 80U && alignof(Defocus_gather) == 8U);
static_assert(__builtin_offsetof(Defocus_radius, focus) == 16U && __builtin_offsetof(Defocus_radius, projection) == 40U && __builtin_offsetof(Defocus_radius, normal) == 128U);
static_assert(__builtin_offsetof(Defocus_gather, channel_scale) == 40U && __builtin_offsetof(Defocus_gather, depth) == 64U);
