#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <simd/vector_types.h>
#include <stdint.h>
#endif

#include "graphics/effects/layers/regions.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "illumination.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { shader_orb_steps = 12 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct shader_merge_region {
    effect_layer_region region;
    simd_float4 fill;
} shader_merge_region;

typedef struct shader_control_merge {
    simd_float4 rim_color;
    shader_illumination room;
    float radius MEANING("Points over which neighboring shapes flow together");
    float rim;
    float reach MEANING("Points content may move into a joint");
    float relief MEANING("Points the middle of a control rises above its edge");
    float index PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Refractive index of the glossy skin") USUAL(1.3F, 1.8F);
    uint32_t regions PARAMETER(parameter_unit_one, 0.0F, effect_layer_most_regions, "Shapes read after the record");
} shader_control_merge;

typedef struct shader_pointer_light {
    simd_float4 color;
    simd_float4 radii;
    simd_float2 position;
    float radius;
    float presence;
    float border;
    float fill;
    float falloff;
} shader_pointer_light;

typedef struct shader_spotlight {
    simd_float4 dim;
    simd_float4 rim_color;
    float feather;
    float rim;
    float desaturation;
    float falloff;
    uint32_t regions;
} shader_spotlight;

typedef struct shader_selection_ants {
    simd_float4 first;
    simd_float4 second;
    float phase;
    float dash;
    float width;
    float range;
} shader_selection_ants;

typedef struct shader_voice_orb {
    simd_float4 color;
    simd_float4 ribbon;
    shader_illumination room;
    packed_float3 bands MEANING("Loudness of low, middle and high tones, which light the core, the middle and the shell");
    float level;
    packed_float2 opacity MEANING("Opacity of clear and of dense fluid");
    float index PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Refractive index of the skin") USUAL(1.3F, 1.8F);
    float agitation;
    float phase PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a loop of the motion");
    float rim;
    float frequency;
    float turbulence;
    float emission;
    float ribbon_gain;
    float halo_gain;
    float resting MEANING("Light without sound");
    float haze MEANING("Light between the sheets");
    float sheet MEANING("Thickness of a luminous sheet in the units of the noise");
    float swirl MEANING("Radians the core turns ahead of the skin");
    float depth MEANING("Optical depth of one radius of fluid");
    uint32_t seed;
} shader_voice_orb;

typedef struct shader_hold_fill {
    effect_layer_region region;
    simd_float4 fill;
    simd_float4 rim;
    simd_float2 press;
    float progress;
    float radius;
    float edge;
    packed_float2 wake MEANING("Points the light behind the edge reaches, and its share of the rim");
} shader_hold_fill;

typedef struct shader_scan_reveal {
    simd_float4 color;
    simd_float4 tint;
    simd_float2 axis;
    float progress;
    float width;
    float grid;
    float decay;
    float feather;
    float guides;
    float base MEANING("Light of the band where the picture has no edge");
    float fade MEANING("Share of the progress over which the scan leaves");
} shader_scan_reveal;

static_assert(sizeof(shader_merge_region) == 80U && alignof(shader_merge_region) == 16U);
static_assert(sizeof(shader_control_merge) == 128U && alignof(shader_control_merge) == 16U);
static_assert(sizeof(shader_pointer_light) == 64U && alignof(shader_pointer_light) == 16U);
static_assert(sizeof(shader_spotlight) == 64U && alignof(shader_spotlight) == 16U);
static_assert(sizeof(shader_selection_ants) == 48U && alignof(shader_selection_ants) == 16U);
static_assert(sizeof(shader_voice_orb) == 208U && alignof(shader_voice_orb) == 16U);
static_assert(sizeof(shader_hold_fill) == 128U && alignof(shader_hold_fill) == 16U);
static_assert(sizeof(shader_scan_reveal) == 80U && alignof(shader_scan_reveal) == 16U);
