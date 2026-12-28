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
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_foil_orders = 2 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [FINISHES]

typedef struct shader_foil_relief {
    packed_float2 lines MEANING("Radians of a wave across the short side, along each axis");
    float cross_lines MEANING("Radians of a second wave across the short side, along the other axis alone");
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of the lines and the lozenges") USUAL(-1.5707963F, 1.5707963F);
    float arms MEANING("Waves around the middle");
    float winding MEANING("Radians those arms turn for each doubling of the distance from the middle");
    float circles MEANING("Waves of those arms from the middle over a short side outward, whole circles without arms");
    float core PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Distance from the middle over which the waves set in");
    float fading PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Rate at which the waves die away outward") USUAL(0.0F, 8.0F);
    float waves MEANING("Turns the crossed waves and arms give the grooves");
    float crossed MEANING("Turns the second wave gives them");
    float clouds MEANING("Turns smooth noise gives them");
    float facets MEANING("Turns each facet of cracked ice gives them");
    float grain PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Features of that noise and facets across the short side") USUAL(1.0F, 32.0F);
    packed_float2 tiles PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Lozenges across the short side, along each axis") USUAL(0.0F, 64.0F);
    float tiled MEANING("Turns by which one lozenge differs from the next at most");
} shader_foil_relief;

typedef struct shader_foil {
    shader_scatter stars;
    simd_float4 light;
    simd_float2 center;
    simd_float2 hue;
    shader_foil_relief relief;
    metal_grating grating;
    float intensity;
    float phase;
    float roughness;
    float softness;
    float rocking MEANING("Slope the sheet rocks by over a cycle of the phase");
    float crossing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light of a second set of grooves across the first, whose rainbow rolls against it as the sheet rocks");
    uint32_t seed;
} shader_foil;

PRESET shader_foil_relief shader_foil_relief_flat = {.grain = 1.0F};
PRESET shader_foil_relief shader_foil_relief_etched = {.lines = {36.0F, 36.0F}, .waves = 0.25F, .grain = 1.0F};
PRESET shader_foil_relief shader_foil_relief_liquid = {.clouds = 0.35F, .grain = 9.0F};
PRESET shader_foil_relief shader_foil_relief_cracked_ice = {.facets = 1.0F, .grain = 7.5F};
PRESET shader_foil_relief shader_foil_relief_spiral = {.arms = 3.0F, .winding = 3.0F, .core = 0.015F, .fading = 3.0F, .waves = 0.3F, .grain = 1.0F};
PRESET shader_foil_relief shader_foil_relief_rings = {.arms = -2.0F, .circles = 20.0F, .waves = 0.3F, .grain = 1.0F};
PRESET shader_foil_relief shader_foil_relief_lattice = {.grain = 1.0F, .tiles = {24.0F, 40.0F}, .tiled = 0.6F};
PRESET shader_foil_relief shader_foil_relief_sunburst = {.arms = 24.0F, .core = 0.1F, .waves = 0.44F, .grain = 1.0F};

typedef struct shader_glitter {
    shader_scatter flakes;
    simd_float4 light;
    float tilt;
    float roughness;
    float opacity;
    float softness;
    float spike_gain;
    float spike_reach;
    float spike_angle;
} shader_glitter;

typedef struct shader_sweep {
    simd_float2 axis;
    float progress;
    float width;
    float intensity;
} shader_sweep;

static_assert(sizeof(shader_foil_relief) == 68U && sizeof(shader_foil) == 640U && alignof(shader_foil) == 16U);
static_assert(sizeof(shader_glitter) == 544U && alignof(shader_glitter) == 16U);
static_assert(sizeof(shader_sweep) == 24U && alignof(shader_sweep) == 8U);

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
static_assert(sizeof(shader_god_rays) == 304U && alignof(shader_god_rays) == 16U && __builtin_offsetof(shader_god_rays, shafts) == 64U);
static_assert(sizeof(shader_lens_flare) == 536U && alignof(shader_lens_flare) == 4U && __builtin_offsetof(shader_lens_flare, lamp) == 332U);

// --- [OUTLINES]

typedef enum __attribute__((enum_extensibility(closed))) shader_stroke_position : uint32_t {
    shader_stroke_position_inside = 0U,
    shader_stroke_position_center = 1U,
    shader_stroke_position_outside = 2U
} shader_stroke_position;
