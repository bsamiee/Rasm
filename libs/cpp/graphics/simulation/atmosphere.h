#pragma once

#include "graphics/effects/environment/clouds.h"
#include "graphics/effects/environment/sky.h"
#include "graphics/effects/environment/volumes.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/shading/light/transport.h"
#include "library.h"
#endif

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

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef struct simulation_atmosphere {
    atmosphere_scene scene;
    METAL_OBJECT(MTLTexture) _Nullable sky MEANING("Picture that receives the sky and the sun, in W/(m2 sr)");
    METAL_OBJECT(MTLTexture) _Nullable clouds MEANING("Picture that receives the clouds with the air before them, premultiplied");
    METAL_OBJECT(MTLTexture) _Nullable radiance MEANING("Picture that receives the light of the air before a scene");
    METAL_OBJECT(MTLTexture) _Nullable transmission MEANING("Picture that receives the share of light that air lets pass");
    METAL_OBJECT(MTLTexture) _Nullable sunlight MEANING("Picture that receives the share of the sun that reaches each surface through air and clouds");
    METAL_OBJECT(MTLTexture) _Nullable panorama MEANING("Picture two to one that receives the sky with the sun, for environment_map");
    METAL_OBJECT(MTLTexture) _Nullable depth MEANING("Picture of depth, coded as the view states");
} simulation_atmosphere;

typedef struct simulation_fog {
    atmosphere_fog fog;
    const metal_local_light* _Nullable lamps;
    size_t lamp_count PARAMETER("1", 0, volume_most_lights, "Lamps given");
    METAL_OBJECT(MTLTexture) _Nullable density MEANING("Volume texture of density across the box, null to fill it by the record alone");
    METAL_OBJECT(MTLTexture) _Nullable depth MEANING("Picture of depth, coded as the view states, that cuts shafts and hides what lies beyond");
    METAL_OBJECT(MTLTexture) _Nullable sunward MEANING("Picture of depth drawn from the sun, coded as its view states, that cuts shafts by the whole scene");
    METAL_OBJECT(MTLTexture) radiance MEANING("Picture that receives the light of the fog");
    METAL_OBJECT(MTLTexture) transmission MEANING("Picture that receives the share of light behind it that passes");
} simulation_fog;

#pragma clang assume_nonnull end

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

[[gnu::nothrow]] MEANING("Draws the sky, its clouds, the air before a scene and a panorama that lights materials, each where a picture is given") scheduling_status
    simulation_atmosphere_draw(simulation_library* library, const simulation_atmosphere* atmosphere, scheduling_pace pace, void* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Draws fog or smoke lit by lamps, the sun and the sky, with shafts cut by a scene") scheduling_status
    simulation_fog_draw(simulation_library* library, const simulation_fog* fog, scheduling_pace pace, void* _Nullable* _Nullable error);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
