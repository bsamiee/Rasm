#pragma once

#include <stddef.h>
#include <stdint.h>

#include "atlas.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "scene.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct mesh_rain {
    packed_float3 up MEANING("Against gravity");
    packed_float3 fall MEANING("Way the rain travels, zero for straight down");
    float gusts PARAMETER(parameter_unit_radian, 0.0F, 1.5707964F, "Angle by which drops stray from that way") USUAL(0.0F, 0.3490659F);
    float spacing PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Distance between the drops followed, 0 for one texel") USUAL(0.001F, 0.05F);
    float cling PARAMETER(parameter_unit_radian, 0.0F, 1.5707964F, "Overhang past upright water still runs along before it falls") USUAL(0.0F, 0.7853982F);
    float absorption PARAMETER(parameter_unit_per_meter, 0.0F, 1.0e6F, "Share of running water the surface takes up per meter") USUAL(0.0F, 2.0F);
    float splash PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a landing drop thrown off again") USUAL(0.0F, 0.5F);
    float rebound PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Greatest height that water reaches") USUAL(0.05F, 0.6F);
    uint32_t seed;
} mesh_rain;

static_assert(sizeof(mesh_rain) == 52U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING(
    "Water over every texel of the atlas from the top row, for rain of unit depth on open ground. Runoff is the volume that crosses a meter of width, to the right and down, which is the length of "
    "ground that sheds through it. Arriving is the depth that lands from the sky or from an edge above, and splash the depth thrown there by drops landing nearby") mesh_status
    mesh_drainage_measure(const mesh_scene* scene,
        uint32_t body,
        const mesh_atlas* atlas,
        const mesh_rain* rain,
        const uint32_t* _Nullable cancelled,
        double* _Nullable share,
        packed_float2* _Nullable runoff,
        float* _Nullable arriving,
        float* _Nullable splash);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
