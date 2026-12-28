#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifndef __METAL_VERSION__
#include "fire.h"
#include "flow.h"
#include "graphics/simulation/library.h"
#include "graphics/simulation/particles/system.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { picture_widest_grain = 32, picture_widest_row = 48, picture_strip_columns = 1024, picture_most_side = 16384, simulation_most_light_cells = 48 };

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

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef struct simulation_drawing {
    fire_layer layer MEANING("Camera, light and matter. A fluid brings its own domain");
    picture_grains grains;
    uint32_t light_cells PARAMETER("1", 1, simulation_most_light_cells, "Cells along the longest side of the grid that carries light from the flame to the smoke");
    const simulation_fluid* _Nullable fluid;
    const simulation_particles* _Nullable particles MEANING("Grains in the coordinates of the domain");
    METAL_OBJECT(MTLTexture) _Nullable target MEANING("Image that receives the finished picture in scene light, premultiplied");
    METAL_OBJECT(MTLTexture) _Nullable background MEANING("Image of what lies behind, which hot air bends");
    METAL_OBJECT(MTLTexture) _Nullable depth MEANING("Image of depth, coded as the view states, that hides what lies beyond it");
    METAL_OBJECT(MTLTexture) _Nullable radiance MEANING("Image that receives the light of fire and smoke alone, in cd/m2");
    METAL_OBJECT(MTLTexture) _Nullable transmission MEANING("Image that receives the share of light behind that fire and smoke let pass");
    METAL_OBJECT(MTLTexture) _Nullable deflection MEANING("Image that receives how far hot air bends each ray, in radians across and up");
} simulation_drawing;

#pragma clang assume_nonnull end

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

[[gnu::nothrow]] MEANING("Draws a fluid, its fire and grains in one picture, any of them left out") scheduling_status
    simulation_draw(simulation_library* library, const simulation_drawing* drawing, scheduling_pace pace, void* _Nullable* _Nullable error);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
