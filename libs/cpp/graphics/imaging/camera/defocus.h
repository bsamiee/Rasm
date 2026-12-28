#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "graphics/shading/varying.h"
#include "lens.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { defocus_reach_limit = 64 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Defocus_radius {
    metal_varying_parameters scale MEANING("Factor on the blur of the lens");
    Lens lens;
    packed_float2 zone PARAMETER(parameter_unit_meter, 0.0F, 1.0e+9F, "Distances before and behind the focus that stay sharp, past which the blur grows as it does from the focus");
    packed_float2 strength PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Factors on the blur in front of the focus and behind it") USUAL(0.0F, 2.0F);
    float limit MEANING("Widest radius in pixels");
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto operator()(float inverse, float2 uv, float height, float factor) const -> float;
#endif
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

static_assert(sizeof(Defocus_radius) == 216U && alignof(Defocus_radius) == 8U);
static_assert(sizeof(Defocus_gather) == 88U && alignof(Defocus_gather) == 8U);
static_assert(__builtin_offsetof(Defocus_radius, lens) == 16U && __builtin_offsetof(Defocus_radius, zone) == 192U && __builtin_offsetof(Defocus_radius, limit) == 208U);
static_assert(__builtin_offsetof(Defocus_gather, channel_scale) == 48U && __builtin_offsetof(Defocus_gather, depth) == 72U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
inline auto Defocus_radius::operator()(const float inverse, const float2 uv, const float height, const float factor) const -> float {
    const float sharp = lens.sharp(uv * extent_of(lens.projection));
    const float2 kept = float2(zone) * sharp;
    const float nearer = kept.x < 1.0F ? sharp / (1.0F - kept.x) : INFINITY;
    const float farther = sharp / (1.0F + kept.y);
    const float apart = inverse < farther ? farther - inverse : inverse > nearer ? nearer - inverse : 0.0F;
    const float radius = factor * height * lens_spread(lens.focus) * (apart < 0.0F ? strength[0] : strength[1]) * apart;
    return present(radius) ? metal::clamp(radius, -limit, limit) : 0.0F;
}
#endif
