#pragma once

#include "../../shading/parameter.h"
#include "../../shading/projections.h"
#include "../../shading/transport.h"
#include "particles.h"
#include "../../shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { picture_widest_grain = 32, picture_widest_row = 48, picture_longest_streak = 1024, picture_most_side = 16384 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct picture_grains {
    packed_float3 albedo PARAMETER("1", 0.0F, 1.0F, "Share of the light on a grain it sends back");
    float emissivity PARAMETER("1", 0.0F, 1.0F, "Share of blackbody light a hot grain gives off");
    float shutter PARAMETER("s", 0.0F, 10.0F, "Time the picture is exposed, which draws a moving grain as a streak") USUAL(0.0F, 0.04F);
    uint32_t samples PARAMETER("1", 0, metal_march_most_samples, "Steps through the smoke between the camera and a grain") USUAL(4, 32);
} picture_grains;

typedef struct picture_layers {
    metal_depth_view view;
    uint32_t grains MEANING("1 where the buffer holds the marks of grains");
} picture_layers;

static_assert(sizeof(picture_grains) == 24U && alignof(picture_grains) == 4U);
static_assert(sizeof(picture_layers) == 180U && alignof(picture_layers) == 4U);
