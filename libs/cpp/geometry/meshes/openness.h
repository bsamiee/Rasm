#pragma once

#include <stddef.h>
#include <stdint.h>

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "scene.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct mesh_openness {
    packed_float3 toward MEANING("Center of the directions searched, as up for the sky or against the fall of rain. Zero for the way each site faces");
    float spread PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Angle searched to every side of that center") USUAL(0.0F, 1.5707964F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Distance past which nothing shelters, 0 for any") USUAL(0.0F, 10.0F);
    uint32_t samples PARAMETER(parameter_unit_one, 1, 65536, "Directions searched from each site") USUAL(16, 256);
    mesh_space space MEANING("Axes of the mean open direction");
} mesh_openness;

typedef struct mesh_thickness {
    float spread PARAMETER(parameter_unit_radian, 0.0F, 1.5707964F, "Angle searched to every side of the way straight in") USUAL(0.0F, 1.0471976F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth taken for a body with no far side, 0 for any") USUAL(0.01F, 1.0F);
    uint32_t samples PARAMETER(parameter_unit_one, 1, 65536, "Directions searched from each site") USUAL(8, 64);
} mesh_thickness;

static_assert(sizeof(mesh_openness) == 28U && sizeof(mesh_thickness) == 12U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING(
    "Mean open direction with the share of the searched directions left open, weighed as they strike the site. Received compares what arrives with a surface facing the center in the open") mesh_status
    mesh_openness_measure(const mesh_scene* scene, const mesh_site* _Nullable sites, size_t count, const mesh_openness* openness, packed_float4* _Nullable open, float* _Nullable received);

[[gnu::nothrow]] MEANING("Meters of the body behind each site, where thin ways out count most, and the site its shortest way out ends at. A plate gives its own thickness at any spread. Null for "
                         "what is not wanted") mesh_status
    mesh_thickness_measure(const mesh_scene* scene, const mesh_site* _Nullable sites, size_t count, const mesh_thickness* thickness, float* _Nullable depths, mesh_site* _Nullable ends);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
