#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "../imaging/lens/bloom.h"
#include "../imaging/lens/flares.h"
#include "../shading/aperture.h"
#include "../shading/color.h"
#include "coverage.h"
#include "illumination.h"
#include "../shading/parameter.h"
#include "../shading/primitives.h"
#include "../shading/spectra.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_foil_orders = 2, shader_coat_directions = 16, shader_most_gather_rays = 32, shader_most_gather_steps = 32, shader_outline_taps = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [FINISHES]

typedef enum shader_foil_pattern : uint32_t {
    shader_foil_pattern_rainbow,
    shader_foil_pattern_etched,
    shader_foil_pattern_liquid,
    shader_foil_pattern_cracked_ice,
    shader_foil_pattern_cosmos,
    shader_foil_pattern_galaxy,
    shader_foil_pattern_sunburst
} shader_foil_pattern;

typedef struct shader_foil {
    shader_scatter stars;
    simd_float4 light;
    simd_float2 center;
    simd_float2 hue;
    float scale;
    float intensity;
    float phase;
    float depth;
    float roughness;
    uint32_t seed;
    shader_foil_pattern pattern;
    float softness;
    metal_grating grating;
    packed_float4 motif MEANING("Lines per side, arms, radius of the core and share of a turn the pattern gives the grooves");
    float rocking MEANING("Slope the sheet rocks by over a cycle of the phase");
} shader_foil;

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

static_assert(sizeof(shader_foil) == 592U && alignof(shader_foil) == 16U);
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

typedef struct shader_ambient_wash {
    simd_float2 first;
    simd_float2 second;
    float falloff;
    float opacity;
} shader_ambient_wash;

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
static_assert(sizeof(shader_ambient_wash) == 24U && alignof(shader_ambient_wash) == 8U);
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
