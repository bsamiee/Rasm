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
#include "graphics/shading/color/spectra.h"
#include "illumination.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_foil_orders = 2, shader_coat_directions = 16, shader_most_gather_rays = 32, shader_most_gather_steps = 32, shader_outline_taps = 16 };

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

typedef struct shader_coat {
    shader_illumination room;
    packed_float2 center;
    packed_float2 pitch;
    float angle MEANING("Direction across the grooves");
    float roughness;
    float metalness;
    float brush;
    float intensity;
    float dome MEANING("Slope of the sheet at its edge, which spreads the reflection of the room");
    float relief MEANING("Slope of the deepest groove");
    uint32_t seed;
} shader_coat;

typedef struct shader_sweep {
    simd_float2 axis;
    float progress;
    float width;
    float intensity;
} shader_sweep;

typedef struct shader_glare {
    simd_float2 center;
    float radius;
    float intensity;
    float arms;
    float sharpness MEANING("Power that narrows an arm");
    float core MEANING("Radius of the bright middle as a share of the whole");
    float star MEANING("Light of the arms beside that of the halo");
} shader_glare;

static_assert(sizeof(shader_foil_relief) == 68U && sizeof(shader_foil) == 640U && alignof(shader_foil) == 16U);
static_assert(sizeof(shader_glitter) == 544U && alignof(shader_glitter) == 16U);
static_assert(sizeof(shader_coat) == 132U && alignof(shader_coat) == 4U);
static_assert(sizeof(shader_sweep) == 24U && alignof(shader_sweep) == 8U);
static_assert(sizeof(shader_glare) == 32U && alignof(shader_glare) == 8U);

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
    Ray_march march MEANING("Shafts, with the position of the light and the reach in points from the corner of the view");
} shader_god_rays;

typedef struct shader_rim_light {
    simd_float2 facing;
    float width;
    float intensity;
} shader_rim_light;

typedef struct shader_backlit_tile {
    simd_float2 facing;
    float radius;
    float falloff;
    float strength;
    float fill;
    float rounding;
} shader_backlit_tile;

typedef struct shader_gathered_light {
    float reach MEANING("Points a ray travels");
    float intensity;
    float falloff MEANING("Share of light lost per point, as an exponent");
    float threshold MEANING("Linear light from which a neighbor emits");
    float relative PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light at the pixel added to that threshold, 1 for brighter neighbors alone");
    float knee MEANING("Linear light over which the threshold is crossed");
    float occlusion PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light kept from a pixel by more opaque neighbors");
    float spill PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light that shows where the layer is clear");
    uint32_t rays PARAMETER(parameter_unit_one, 1.0F, shader_most_gather_rays, "Directions around a pixel");
    uint32_t steps PARAMETER(parameter_unit_one, 1.0F, shader_most_gather_steps, "Reads along a ray, which ends at the first light");
} shader_gathered_light;

static_assert(sizeof(shader_light_source) == 64U && alignof(shader_light_source) == 16U);
static_assert(sizeof(shader_light_spread) == 112U && alignof(shader_light_spread) == 16U);
static_assert(__builtin_offsetof(shader_light_spread, join) == 64U && __builtin_offsetof(shader_light_spread, shares) == 84U);
static_assert(sizeof(shader_god_rays) == 288U && alignof(shader_god_rays) == 16U && __builtin_offsetof(shader_god_rays, march) == 64U);
static_assert(sizeof(shader_rim_light) == 16U && alignof(shader_rim_light) == 8U);
static_assert(sizeof(shader_backlit_tile) == 32U && alignof(shader_backlit_tile) == 8U);
static_assert(sizeof(shader_gathered_light) == 40U && alignof(shader_gathered_light) == 4U);

// --- [LAYER_STYLES]

typedef enum __attribute__((flag_enum)) shader_layer_effect_flags : uint32_t {
    shader_layer_effect_flags_none = 0U,
    shader_layer_effect_flags_drop_shadow = 1U << 0U,
    shader_layer_effect_flags_inner_shadow = 1U << 1U,
    shader_layer_effect_flags_outer_glow = 1U << 2U,
    shader_layer_effect_flags_inner_glow = 1U << 3U,
    shader_layer_effect_flags_stroke = 1U << 4U,
    shader_layer_effect_flags_bevel = 1U << 5U,
    shader_layer_effect_flags_satin = 1U << 6U
} shader_layer_effect_flags;

typedef enum shader_stroke_position : uint32_t { shader_stroke_position_inside = 0U, shader_stroke_position_center = 1U, shader_stroke_position_outside = 2U } shader_stroke_position;

typedef struct shader_layer_styles {
    simd_float2 drop_shadow_offset;
    simd_float2 inner_shadow_offset;
    simd_float2 facing;
    float drop_shadow_radius;
    float inner_shadow_radius;
    float outer_glow_radius;
    float inner_glow_radius;
    float stroke_width;
    float bevel_depth;
    shader_stroke_position stroke_position;
    shader_layer_effect_flags flags;
    float drop_shadow_falloff;
    float inner_shadow_falloff;
    float outer_glow_falloff;
    float inner_glow_falloff;
    float bevel_falloff;
    float taps;
} shader_layer_styles;

typedef struct shader_edt {
    uint32_t width;
    uint32_t height;
    float alpha_threshold;
    uint32_t invert_mask;
} shader_edt;

static_assert(sizeof(shader_layer_styles) == 80U && alignof(shader_layer_styles) == 8U);
static_assert(sizeof(shader_edt) == 16U && alignof(shader_edt) == 4U);
