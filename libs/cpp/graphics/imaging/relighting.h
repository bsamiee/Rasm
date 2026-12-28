#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { relighting_most_lamps = 256, relighting_most_taps = 256 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Relighting_lamp {
    packed_float3 place MEANING("Meters in the world, or the direction toward a lamp without a range");
    float range PARAMETER(parameter_unit_meter, 0.0F, 1.0e+6F, "Distance to which the lamp shines, 0 for light from one direction");
    packed_float3 radiance;
    float angular_radius PARAMETER(parameter_unit_radian, 0.0F, 1.5707964F, "Half the angle the lamp fills");
    float shadow_distance PARAMETER(parameter_unit_meter, 0.0F, 1.0e+6F, "Distance over which a shadow is searched, 0 for none");
    float rim PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light kept for edges that turn away");
} Relighting_lamp;

typedef struct Relighting {
    metal_depth_view view;
    packed_float3 level MEANING("Full light on the scene as it was taken, by which albedo is found where none is bound");
    float retained PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the old light that stays with its shadows. 1 adds the lamps to the scene, 0 evens the old light out first");
    float ambient PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the full light left everywhere once it is evened out");
    float discontinuity PARAMETER(parameter_unit_meter, 0.0F, 1.0e+6F, "Distance between surfaces that hide one another");
    float shadow_bias PARAMETER(parameter_unit_meter, 0.0F, 1.0e+6F, "Distance behind a surface where its shadow starts");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the surfaces under the new lamps");
    uint32_t lamps PARAMETER(parameter_unit_one, 0, relighting_most_lamps, "Lamps bound");
} Relighting;

typedef struct Present_light {
    metal_depth_coding depth;
    float discontinuity PARAMETER(parameter_unit_meter, 0.0F, 1.0e+6F, "Distance between surfaces that hide one another");
    float reach PARAMETER(parameter_unit_short_side, 0.0F, 2.0F, "Distance over which places of one hue are compared. The brightest of them count as fully lit") USUAL(0.1F, 0.6F);
    float likeness PARAMETER(parameter_unit_one, 0.001F, 1.0F, "Difference of hue and chroma over lightness at which two places stop counting as one substance") USUAL(0.03F, 0.12F);
    uint32_t taps PARAMETER(parameter_unit_one, 0, relighting_most_taps, "Places compared for each pixel, 0 to leave the light unestimated") USUAL(32, 128);
    uint32_t spacing MEANING("Texels between the neighbors a smoothing pass joins, 0 for the pass that compares");
} Present_light;

static_assert(sizeof(Relighting_lamp) == 40U && alignof(Relighting_lamp) == 4U);
static_assert(sizeof(Relighting) == 212U && alignof(Relighting) == 4U && __builtin_offsetof(Relighting, level) == 176U);
static_assert(sizeof(Present_light) == 36U && alignof(Present_light) == 4U);

#ifndef __METAL_VERSION__

typedef enum __attribute__((enum_extensibility(closed))) relighting_role : uint32_t {
    relighting_role_scene MEANING("Linear light with coverage in alpha"),
    relighting_role_depth MEANING("Distance of each pixel, in the coding the record states"),
    relighting_role_normals MEANING("Unit vectors in the world. Left out, the slope of the depth gives them"),
    relighting_role_albedo MEANING("Share of light each surface returns. Left out, the scene over its present light gives it"),
    relighting_role_light MEANING(
        "Light already on the scene, as a share of the full light in each channel, 1 where nothing shades it. An old lamp drawn over a white scene gives it, or the estimate"),
    relighting_role_picture
} relighting_role;

typedef struct Relit_scene {
    Relighting relighting;
    Present_light present MEANING("How the light already there is estimated where the caller supplies none. Two paints of one hue read as light and shade");
    const Relighting_lamp* _Nullable lamps;
} Relit_scene;

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Passes that light a scene again from its depth. It starts from the scene and its depth, with normals, albedo and present light where the caller holds them") size_t
    imaging_relight_plan(const Relit_scene* _Nonnull scene, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
