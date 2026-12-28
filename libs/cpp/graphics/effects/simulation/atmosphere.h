#pragma once

#include "graphics/effects/environment/clouds.h"
#include "graphics/effects/environment/sky.h"
#include "graphics/effects/environment/volumes.h"
#include "graphics/shading/medium.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { atmosphere_most_side = 16384, atmosphere_most_cells = 256 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct atmosphere_scene {
    metal_depth_view view MEANING("Camera with y up and meters from sea level under the eye. Its lens states the pixels of every picture");
    shader_sky_air air;
    metal_cloud_layer clouds;
    float solar_limb PARAMETER("1", 0.0F, 1.0F, "Darkening of the sun toward its rim. 0.6 for ours");
    uint32_t cells PARAMETER("1", 8, atmosphere_most_cells, "Cells across the volume that holds the shadow of the clouds") USUAL(64, 128);
    uint32_t cloudy MEANING("1 where the sky has clouds");
} atmosphere_scene;

typedef struct atmosphere_fog {
    Volume_layer layer MEANING("Lamps are counted by the call, and a texture given beside takes the place of the grid of density");
    metal_medium_parameters medium;
    uint32_t cells PARAMETER("1", 0, atmosphere_most_cells, "Cells along the longest side of the box that hold its shadow. 0 searches each shadow anew, which is exact and slow") USUAL(32, 128);
    uint32_t reserved;
} atmosphere_fog;

static_assert(sizeof(atmosphere_fog) == 744U && alignof(atmosphere_fog) == 8U);
static_assert(sizeof(atmosphere_scene) == 512U && alignof(atmosphere_scene) == 16U);
