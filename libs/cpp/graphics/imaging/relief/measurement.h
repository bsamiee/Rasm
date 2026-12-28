#pragma once

#include <stddef.h>
#include <stdint.h>

#include "domain.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/parameter.h"
#include "heights.h"
#include "outlines.h"
#include "regions.h"
#include "sky_view.h"
#include "transport.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [RELIEF]

typedef enum __attribute__((enum_extensibility(closed))) imaging_relief_role : uint32_t {
    imaging_relief_role_heights MEANING("Heights in meters, NaN where the picture has none. A caller without them holds normals or levels") = 0U,
    imaging_relief_role_normals MEANING("Unit normals of those heights, y up, and 1 in alpha where there is a height. A caller without heights holds these, and the plan finds the heights from them") =
        1U,
    imaging_relief_role_levels MEANING("Those heights in red at every mip level, each texel the mean of the heights under it. Holes count for nothing and are filled from the level above, so what is "
                                       "measured beside one sees no edge") = 2U,
    imaging_relief_role_normal_levels MEANING("Those normals at every mip level, each the mean slope of the texels under it, and in alpha the share of them that has a height") = 3U,
    imaging_relief_role_spread_levels MEANING("Variance of the slope each texel of those levels hides, y up: across in red, between the axes in green and down in blue. The roughness of a far view, "
                                              "or of a texture coarser than its relief, "
                                              "takes it in") = 4U,
    imaging_relief_role_sky MEANING("Mean direction of the open sky, y up, and the share of its light a point receives in alpha. What a request that names no role gets") = 5U,
    imaging_relief_role_curvature MEANING("Largest and smallest convexity in 1/m in red and green, and the axis of the largest to the right and down") = 6U,
    imaging_relief_role_flow MEANING("Way downhill to the right and down, its length from 0 on level ground toward 1 on steep ground. A caller can hold any other flow") = 7U,
    imaging_relief_role_controls MEANING("Turn of each path in radians in red, and a factor on its length in green") = 8U,
    imaging_relief_role_mesh_positions
    MEANING("Point of a mesh in meters under each texel, and its coverage in alpha. Normals then stand in the frame of that mesh, which needs the three roles after it") = 9U,
    imaging_relief_role_mesh_charts MEANING("Number of the chart each texel lies in. Texels of two charts are no neighbors") = 10U,
    imaging_relief_role_mesh_normals MEANING("Unit normal of the mesh") = 11U,
    imaging_relief_role_mesh_tangents MEANING("Unit tangent of the mesh, and in alpha the sign of its bitangent, 0 where it has none") = 12U,
    imaging_relief_role_planes MEANING("First of 8 planes to carry along the flow, the others in the roles after it. The first is needed for any of them, and ranks texels where the highest or lowest "
                                       "value is kept") = 13U,
    imaging_relief_role_carried MEANING("First of the 8 carried planes, in the order of their sources") = imaging_relief_role_planes + relief_planes,
    imaging_relief_role_count = imaging_relief_role_carried + relief_planes
} imaging_relief_role;

typedef struct imaging_relief_part {
    uint32_t x;
    uint32_t y;
    uint32_t width MEANING("Texels across, 0 for all up to the right edge");
    uint32_t height MEANING("Texels down, 0 for all up to the bottom edge");
} imaging_relief_part;

typedef struct SUBJECT(relief) imaging_relief {
    Relief_domain domain;
    Relief_relaxation relaxation MEANING("Passes that settle heights found from normals");
    Relief_sky_view sky_view;
    Relief_curvature curvature;
    Relief_downslope downslope;
    Relief_transport transport;
    uint32_t channel PARAMETER(parameter_unit_one, 0, 3, "Channel of the picture that holds the heights");
    imaging_relief_part part MEANING("Texels to measure, as where a brush has changed the heights. The heights around them still count, and the texels outside keep what they held. Mip levels are "
                                     "made whole");
} imaging_relief;

// --- [REGIONS]

typedef enum __attribute__((enum_extensibility(closed))) imaging_region_role : uint32_t {
    imaging_region_role_values MEANING("Picture the rule reads"),
    imaging_region_role_elements MEANING("Number of the element or the chart each texel lies in, which no region leaves"),
    imaging_region_role_labels MEANING("Link from each texel to its piece, which the last pass follows, as 32-bit counts. A caller who makes this image allows texture atomics on it"),
    imaging_region_role_counts MEANING("Regions found in the rows above each row, and all of them after the last row, whether or not they fit"),
    imaging_region_role_pieces MEANING("Region_piece for each part of a region the edges of the tile cut apart"),
    imaging_region_role_regions MEANING("Region at the entry its texels name. Entry 0 and those of pieces that joined another hold nothing"),
    imaging_region_role_numbers MEANING("Entry of the region each texel lies in, the turns of the tile across and down, as signed numbers, that lead from the texel to its middle, and its key plus "
                                        "1. All 0 outside every region"),
    imaging_region_role_places MEANING("Meters from the center of its region along the longest spread and across it, then both over the half extent"),
    imaging_region_role_cuts MEANING("Place in the raw block, in meters, that each region was cut from"),
    imaging_region_role_lifts MEANING("Rise in meters each region was laid with in red, and its slope in green and blue"),
    imaging_region_role_coverage MEANING("Picture above 0 in alpha where a chart lies, as the positions of a mesh. What lies past it is in no region and counts for none, and is named after the "
                                         "closest texel that a chart covers"),
    imaging_region_role_entries MEANING("Entry of the region each texel lies in alone, as one 32-bit count, for a caller who needs no more")
} imaging_region_role;

typedef struct imaging_region_search {
    Relief_domain domain;
    Region_rule rule;
    Region_stock stock;
} imaging_region_search;

// --- [OUTLINES]

typedef enum __attribute__((enum_extensibility(closed))) imaging_outline_role : uint32_t {
    imaging_outline_role_mask MEANING("Picture of drawn shapes, covered inside them"),
    imaging_outline_role_distance MEANING("Meters to the nearest edge in red, below 0 inside a shape, and the direction out of it to the right and down in green and blue"),
    imaging_outline_role_coverage
    MEANING("Picture above 0 in alpha where a chart lies, as the positions of a mesh. Past it the mask goes on by the closest texel, so the border of a chart is no edge"),
    imaging_outline_role_charts MEANING("Number of the chart each texel lies in. What another chart holds is no edge of this one, however close it lies. A chart ends at the edges of the tile")
} imaging_outline_role;

typedef struct imaging_outline {
    Relief_domain domain;
    Relief_boundary boundary;
} imaging_outline;

static_assert(sizeof(imaging_relief_part) == 16U && alignof(imaging_relief_part) == 4U);
static_assert(sizeof(imaging_relief) == 100U && alignof(imaging_relief) == 4U);
static_assert(__builtin_offsetof(imaging_relief, curvature) == 36U && __builtin_offsetof(imaging_relief, transport) == 56U && __builtin_offsetof(imaging_relief, part) == 84U);
static_assert(sizeof(imaging_region_search) == 68U && alignof(imaging_region_search) == 4U);
static_assert(sizeof(imaging_outline) == 24U && alignof(imaging_outline) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that find heights from normals, and from heights their normals and mip levels, the open sky, curvature and the way downhill, and that carry planes along that way. "
                         "It states the work of the wanted roles alone") size_t
imaging_relief_plan(const imaging_relief* relief, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that find the connected regions of a picture and measure each. Numbers and regions the caller holds take another stock without a new search") size_t
imaging_regions_plan(const imaging_region_search* search, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that measure the distance to the edge of drawn shapes, finer than a texel. The regions of that distance are the shapes") size_t imaging_outline_plan(
    const imaging_outline* outline, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
