#pragma once

#include <stddef.h>
#include <stdint.h>

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#include "scene.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct mesh_rain {
    packed_float3 up PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Direction against gravity, of any length but 0");
    packed_float3 fall PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Direction the rain travels, of any length, 0 for straight down");
    float gusts PARAMETER(parameter_unit_radian, 0.0F, 1.5707964F, "Angle by which drops stray from that way") USUAL(0.0F, 0.3490659F);
    float spacing PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Width of the streams followed over the bodies, 0 for one that suits their area") USUAL(0.002F, 0.02F);
    float cling PARAMETER(parameter_unit_radian, 0.0F, 1.5707964F, "Overhang past upright water still runs along before it falls") USUAL(0.0F, 0.7853982F);
    float absorption PARAMETER(parameter_unit_per_meter, 0.0F, 1.0e6F, "Share of running water the surface takes up per meter") USUAL(0.0F, 2.0F);
    float splash PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a landing drop thrown off again") USUAL(0.0F, 0.5F);
    float rebound PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Greatest height that water reaches") USUAL(0.05F, 0.6F);
} mesh_rain;

static_assert(sizeof(mesh_rain) == 48U);

typedef struct REFERENCE SENDABLE mesh_drainage mesh_drainage;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Follows rain of unit depth on open ground over every body of a scene, down each face, along valleys and from one body to the next, until it falls off, soaks in or stands. "
                         "With the drainage of a scene before a change it takes over the arrival of rain wherever no changed body stands in its way") mesh_status
mesh_drainage_create(
    const mesh_scene* scene, const mesh_rain* rain, const mesh_drainage* _Nullable before, const uint32_t* _Nullable cancelled, double* _Nullable share, mesh_drainage* _Nullable* _Nonnull drainage);

[[gnu::nothrow]] MEANING("Water at each place of the scene the drainage was made for, whatever scene the places name. Runoff is the volume that crosses a meter of width to the right and down the "
                         "texture, which is the length of ground that sheds through it. Arriving is the depth that lands from the sky or from an edge above, and unsheltered the depth the same face "
                         "takes with nothing around it, 0 where it turns away from the rain, both 1 where no chart lies. Splash is the depth thrown there by drops landing nearby, joined between "
                         "texels where it changes by less than the error, a depth. Null for what is not wanted") mesh_status
mesh_drainage_measure(const mesh_drainage* drainage,
    const mesh_places* places,
    float error,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    packed_float2* _Nullable runoff,
    float* _Nullable arriving,
    float* _Nullable unsheltered,
    float* _Nullable splash);

[[gnu::nothrow]] MEANING("Windows of an atlas in which the water on a body differs between two drainages by more than a thousandth. Count gives how many there are, also past the capacity") mesh_status
mesh_drainage_changes_find(const mesh_atlas* atlas,
    const mesh_drainage* before,
    const mesh_drainage* after,
    uint32_t before_body,
    uint32_t after_body,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    mesh_window* _Nullable windows,
    size_t capacity,
    size_t* count);

[[gnu::nothrow]] void mesh_drainage_destroy(mesh_drainage* _Nullable drainage);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
