#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { reference_scene_lights = 64 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Lighting_levels {
    packed_float3 weights;
    float floor;
} Lighting_levels;

typedef struct Lighting_gradients {
    uint32_t steepest MEANING("1 for the steeper of the two slopes, 0 for the gradient weighted by its own length");
} Lighting_gradients;

typedef struct Lighting_band {
    float floor;
    int32_t low MEANING("Place in the table of ranks of the darkest level kept");
    int32_t high MEANING("Place in the table of ranks of the brightest level kept");
    uint32_t centroid MEANING("1 to sum where the samples sit, 0 to sum their color");
    uint32_t excess MEANING("1 to weight a sample by its level above the darkest kept, 0 to count each alike");
} Lighting_band;

typedef struct Reference_scene {
    packed_float3 tint;
    float level;
    packed_float2 gradient;
    float rim;
    float vignette;
    float blinds;
} Reference_scene;

static_assert(sizeof(Lighting_levels) == 16U && alignof(Lighting_levels) == 4U);
static_assert(sizeof(Lighting_gradients) == 4U && alignof(Lighting_gradients) == 4U);
static_assert(sizeof(Lighting_band) == 20U && alignof(Lighting_band) == 4U);
static_assert(sizeof(Reference_scene) == 36U && alignof(Reference_scene) == 4U);
