#pragma once

#include "distance_transform.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/parameter.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_distance_role : uint32_t {
    imaging_distance_role_mask MEANING("Picture whose channels mark the sites"),
    imaging_distance_role_sites MEANING("Nearest site of the first set in red and green and of the second in blue and alpha, as (column + 1, row + 1) / 65,535, 0 for none"),
    imaging_distance_role_field MEANING(
        "Distance to the edge between the sets in red, below 0 on the first, and the direction away from that edge in green and blue. 65,504 either way where a set is empty")
} imaging_distance_role;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that find the nearest site of each set, or the distance to the edge between two") size_t
    imaging_distance_plan(const imaging_distance_transform* transform, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
