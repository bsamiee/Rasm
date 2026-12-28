#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "coverage.h"
#include "graphics/imaging/camera/bloom.h"
#include "graphics/imaging/camera/flares.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

// --- [LIGHTING]

typedef struct shader_light_source {
    shader_coverage coverage MEANING("Where the picture sheds light");
    Bright_pass_parameters bright;
} shader_light_source;

typedef struct shader_light_spread {
    shader_light_source source;
    Glare_join join;
    packed_float3 shares MEANING("Share of the radius and of the light red, green and blue take");
    float radius MEANING("Reach of the light in points");
    float taps;
    float falloff MEANING("Rate at which light fades toward the reach, 0 for none");
    float sigma MEANING("Deviation of a Gaussian profile over the reach, 1/3 for a soft halo and 16 for a flat one");
} shader_light_spread;

typedef struct shader_god_rays {
    shader_light_source source;
    imaging_shafts shafts MEANING("Shafts, with the place of the lamp in points from the corner of the view");
} shader_god_rays;

typedef struct shader_lens_flare {
    imaging_flare flare;
    imaging_lamp lamp MEANING("Lamp, its place in points from the corner of the view");
    uint32_t colors MEANING("Colors that come before the elements in the payload");
} shader_lens_flare;

static_assert(sizeof(shader_light_source) == 64U && alignof(shader_light_source) == 16U);
static_assert(sizeof(shader_light_spread) == 112U && alignof(shader_light_spread) == 16U);
static_assert(__builtin_offsetof(shader_light_spread, join) == 64U && __builtin_offsetof(shader_light_spread, shares) == 84U);
static_assert(sizeof(shader_god_rays) == 288U && alignof(shader_god_rays) == 16U && __builtin_offsetof(shader_god_rays, shafts) == 64U);
static_assert(sizeof(shader_lens_flare) == 504U && alignof(shader_lens_flare) == 4U && __builtin_offsetof(shader_lens_flare, lamp) == 316U);

// --- [OUTLINES]

typedef enum __attribute__((enum_extensibility(closed))) shader_stroke_position : uint32_t {
    shader_stroke_position_inside = 0U,
    shader_stroke_position_center = 1U,
    shader_stroke_position_outside = 2U
} shader_stroke_position;
