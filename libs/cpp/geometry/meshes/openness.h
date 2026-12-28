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

typedef struct mesh_openness {
    packed_float3 toward MEANING("Center of the directions searched, as up for the sky or against the fall of rain. Zero for the way each site faces");
    float spread PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Angle searched to every side of that center") USUAL(0.0F, 1.5707964F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Distance past which nothing shelters, 0 for any") USUAL(0.0F, 10.0F);
    float error PARAMETER(parameter_unit_one, 0.00025F, 1.0F, "Greatest error of a share, which decides how many directions are searched and where") USUAL(0.005F, 0.05F);
    mesh_space space MEANING("Axes of the mean open direction");
} mesh_openness;

typedef struct mesh_thickness {
    float spread PARAMETER(parameter_unit_radian, 0.0F, 1.5707964F, "Angle searched to every side of the way straight in") USUAL(0.0F, 1.0471976F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth taken for a body with no far side, 0 for any") USUAL(0.01F, 1.0F);
    float error PARAMETER(parameter_unit_one, 0.00025F, 1.0F, "Greatest error as a share of the thickness") USUAL(0.01F, 0.1F);
} mesh_thickness;

static_assert(sizeof(mesh_openness) == 28U && sizeof(mesh_thickness) == 12U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OPENNESS]

[[gnu::nothrow]] MEANING(
    "Mean open direction with the share of the searched directions left open, weighed as they strike the site. Received compares what arrives with a surface facing the center in the open") mesh_status
    mesh_openness_measure(const mesh_scene* scene, const mesh_site* _Nullable sites, size_t count, const mesh_openness* openness, packed_float4* _Nullable open, float* _Nullable received);

[[gnu::nothrow]] MEANING(
    "The same under every texel of a window, 1 where no chart lies. It is searched from places no farther apart than detail, the width of the smallest thing whose shelter counts, closer "
    "where it changes by more than the error, and never across a crease or seam. A detail of 0 goes by the values alone") mesh_status mesh_atlas_openness_measure(const mesh_atlas* atlas,
    const mesh_scene* scene,
    uint32_t body,
    const mesh_window* window,
    const mesh_openness* openness,
    float detail,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    packed_float4* _Nullable open,
    float* _Nullable received);

[[gnu::nothrow]] MEANING(
    "Windows of an atlas in which bodies added, taken away, moved or reshaped between two scenes can change the openness by more than its error. Measured again in the second scene and "
    "written over the first result, they give the whole of the second. Count gives how many there are, also past the capacity") mesh_status
    mesh_openness_changes_find(
        const mesh_atlas* atlas, const mesh_scene* before, const mesh_scene* after, uint32_t body, const mesh_openness* openness, mesh_window* _Nullable windows, size_t capacity, size_t* count);

// --- [THICKNESS]

[[gnu::nothrow]] MEANING("Meters of its own body behind each site, where thin ways out count most, 0 for one without a far side, and the site its shortest way out ends at. A plate gives its own "
                         "thickness at any spread. Null for what is not wanted") mesh_status
    mesh_thickness_measure(const mesh_scene* scene, const mesh_site* _Nullable sites, size_t count, const mesh_thickness* thickness, float* _Nullable depths, mesh_site* _Nullable ends);

[[gnu::nothrow]] MEANING("The same thickness under every texel of a window, searched as openness is. It holds for every placement of the shape, whatever stands around it") mesh_status
    mesh_atlas_thickness_measure(
        const mesh_atlas* atlas, const mesh_window* window, const mesh_thickness* thickness, float detail, const uint32_t* _Nullable cancelled, double* _Nullable share, float* _Nullable depths);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
