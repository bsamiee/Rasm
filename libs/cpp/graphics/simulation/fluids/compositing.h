#pragma once

#include "graphics/effects/volumes/froxels.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifndef __METAL_VERSION__
#include "graphics/simulation/library.h"
#include "graphics/simulation/particles/system.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { picture_widest_grain = 32, picture_widest_row = 48, picture_strip_columns = 1024, picture_most_side = 16384 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct picture_grains {
    packed_float3 albedo PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light on a grain it sends back");
    float emissivity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of blackbody light a hot grain gives off");
    float shutter PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time the picture is exposed, which draws a moving grain as a streak") USUAL(0.0F, 0.04F);
} picture_grains;

typedef struct picture_scene {
    shading_camera_view view;
    packed_float3 origin PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "First corner of the domain in the scene");
    metal_distant_light sun MEANING("Light of the sun, in lux");
    metal_dome_light dome MEANING("Light of the sky, in cd/m2");
    picture_grains grains;
    effect_froxels froxels MEANING("How the slices of the smoke around the grains are cut");
} picture_scene;

static_assert(sizeof(picture_grains) == 20U && alignof(picture_grains) == 4U);
static_assert(sizeof(picture_scene) == 248U && alignof(picture_scene) == 4U && __builtin_offsetof(picture_scene, grains) == 220U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef struct simulation_drawing {
    picture_scene scene;
    const simulation_particles* particles MEANING("Grains in the coordinates of the domain");
    METAL_OBJECT(MTLTexture) target MEANING("Image that receives the finished picture in scene light, premultiplied");
    METAL_OBJECT(MTLTexture) _Nullable background MEANING("Image of what lies behind");
    METAL_OBJECT(MTLTexture) _Nullable depth MEANING("Image of depth, coded as the view states, that hides what lies beyond it");
    METAL_OBJECT(MTLTexture) _Nullable light MEANING("Light of the volumes around the grains, effect_volume_role_light");
    METAL_OBJECT(MTLTexture) _Nullable transmission MEANING("What passes them, effect_volume_role_transmission");
    METAL_OBJECT(MTLTexture) _Nullable froxel_light MEANING("Their light up to each slice, effect_volume_role_froxel_light");
    METAL_OBJECT(MTLTexture) _Nullable froxel_transmission MEANING("What passes up to each slice, effect_volume_role_froxel_transmission");
    METAL_OBJECT(MTLTexture) _Nullable froxel_fluence MEANING("Light that arrives inside them, effect_volume_role_froxel_fluence. It takes the place of the sun and the sky");
} simulation_drawing;

#pragma clang assume_nonnull end

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

[[gnu::nothrow]] MEANING("Draws grains over a picture and inside the smoke of an effect_volume_plan") scheduling_status
    simulation_draw(simulation_library* library, const simulation_drawing* drawing, scheduling_pace pace, void* _Nullable* _Nullable error);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
