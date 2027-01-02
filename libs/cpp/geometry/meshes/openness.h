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

typedef struct mesh_openness {
    packed_float3 toward PARAMETER(
        parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Center of the directions searched, of any length, as up for the sky or against the fall of rain. 0 for the way each site faces");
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

[[gnu::nothrow]] MEANING("Mean open direction with the share of the searched directions left open, weighed as they strike the place, and 1 where no chart lies. Received compares what arrives with a "
                         "surface facing the center in the open. Texels are never joined across a crease or seam. Null for what is not wanted") mesh_status
mesh_openness_measure(const mesh_places* places, const mesh_openness* openness, const uint32_t* _Nullable cancelled, double* _Nullable share, packed_float4* _Nullable open, float* _Nullable received);

[[gnu::nothrow]] MEANING("Windows of an atlas in which bodies added, taken away, moved or reshaped between two scenes can change the openness by more than its error. Measured again in the second "
                         "scene and written over the first result, they give the whole of the second. Count gives how many there are, also past the capacity") mesh_status
mesh_openness_changes_find(const mesh_atlas* atlas,
    const mesh_scene* before,
    const mesh_scene* after,
    uint32_t before_body,
    uint32_t after_body,
    const mesh_openness* openness,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    mesh_window* _Nullable windows,
    size_t capacity,
    size_t* count);

// --- [THICKNESS]

[[gnu::nothrow]]
MEANING("Meters of its own body behind each place, where thin ways out count most, 0 for one without a far side, and the site its shortest way out ends at. A plate gives its own thickness at any "
        "spread. It holds for every placement of the shape, whatever stands around it. Texels are joined as those of openness are, unless ends are wanted. Null for what is not wanted") mesh_status
mesh_thickness_measure(const mesh_places* places, const mesh_thickness* thickness, const uint32_t* _Nullable cancelled, double* _Nullable share, float* _Nullable depths, mesh_site* _Nullable ends);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
