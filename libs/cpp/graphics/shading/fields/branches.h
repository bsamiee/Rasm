#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "paths.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct field_branch_station {
    packed_float3 position MEANING("Place in the scene in meters, or on a sheet with z 0");
    float radius MEANING("Half the width there. 0 ends a branch in a point");
    float distance MEANING("Way from the start to here along the branches");
    float arrival MEANING("Seconds after the start at which growth came here. 0 throughout for a tree drawn at once");
    uint32_t parent MEANING(
        "Row it grew from, counted from 1 and earlier than its own. 0 where a tree starts. A row that names the one before it goes on with the same path, any other opens a new one");
    uint32_t order MEANING("0 on the way that reached its target, one more at each fork off it. Rows of order 0 come first");
} field_branch_station;

typedef struct field_branch_bends {
    float displacement PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Sway of a piece at its middle over its length") USUAL(0.0F, 0.6F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that sway each further halving keeps. 0 leaves one bend, 0.5 a smooth wander, 1 a ragged line") USUAL(0.3F, 0.8F);
    uint32_t depth PARAMETER(parameter_unit_one, 0, 12, "Times each piece is halved") USUAL(2, 7);
    float drift MEANING("Place in a slow change of the bends, which pass from one draw to the next between whole numbers. 0 holds them still");
    packed_float3 facing MEANING("Direction the bends keep out of, as 0, 0, 1 on a sheet. 0 bends to every side");
    metal_seed_parameters seed;
} field_branch_bends;

static_assert(sizeof(field_branch_station) == 32U && alignof(field_branch_station) == 4U && __builtin_offsetof(field_branch_station, parent) == 24U);
static_assert(sizeof(field_branch_bends) == 40U && alignof(field_branch_bends) == 4U && __builtin_offsetof(field_branch_bends, seed) == 28U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

static inline field_waypoint field_branch_waypoint(const field_branch_station station) {
    const field_waypoint waypoint = {station.position, station.radius, {0.0F, 0.0F, 0.0F}, 1.0F, station.parent > 0U ? station.parent - 1U : field_none, 0.0F};
    return waypoint;
}

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Puts the bends of every piece between its two ends, which stay where they are. Gives the rows that takes, and writes them where capacity holds that many") size_t
    field_branches_bend(const field_branch_station* _Nullable stations, size_t count, const field_branch_bends* _Nonnull bends, field_branch_station* _Nullable bent, size_t capacity);

#ifdef __cplusplus
}
#endif
#endif
