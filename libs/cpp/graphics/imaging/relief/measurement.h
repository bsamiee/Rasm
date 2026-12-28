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

typedef enum imaging_relief_role : uint32_t {
    imaging_relief_role_heights MEANING("Heights in meters, NaN where the picture has none"),
    imaging_relief_role_normals MEANING("Unit normals of those heights, y up, and 1 in alpha where there is a height. A caller without heights holds these, and the plan finds the heights from them"),
    imaging_relief_role_levels MEANING("Those heights in red at every mip level, each texel the mean of the finer ones under it"),
    imaging_relief_role_sky MEANING("Mean direction of the open sky, y up, and the share of its light a point receives in alpha. What a request that names no role gets"),
    imaging_relief_role_curvature MEANING("Largest and smallest convexity in 1/m in red and green, and the axis of the largest to the right and down"),
    imaging_relief_role_flow MEANING("Way downhill to the right and down, its length from 0 on level ground toward 1 on steep ground. A caller can hold any other flow"),
    imaging_relief_role_controls MEANING("Turn of each path in radians in red, and a factor on its length in green"),
    imaging_relief_role_planes MEANING("First of 8 planes to carry along the flow, the others in the roles after it. The first ranks texels where the highest or lowest value is kept"),
    imaging_relief_role_carried MEANING("First of the 8 carried planes, in the order of their sources") = imaging_relief_role_planes + relief_planes,
    imaging_relief_role_count = imaging_relief_role_carried + relief_planes
} imaging_relief_role;

typedef struct imaging_relief_part {
    uint32_t x;
    uint32_t y;
    uint32_t width MEANING("Texels across, 0 for all up to the right edge");
    uint32_t height MEANING("Texels down, 0 for all up to the bottom edge");
} imaging_relief_part;

typedef struct imaging_relief {
    Relief_domain domain;
    Relief_relaxation relaxation MEANING("Passes that settle heights found from normals");
    Relief_sky_view sky_view;
    Relief_curvature curvature;
    Relief_downslope downslope;
    Relief_transport transport;
    uint32_t channel PARAMETER(parameter_unit_one, 0, 3, "Channel of the picture that holds the heights");
    imaging_relief_part part MEANING("Texels to measure, as where a brush has changed the heights. The heights around them still count");
} imaging_relief;

// --- [REGIONS]

typedef enum __attribute__((enum_extensibility(closed))) imaging_region_role : uint32_t {
    imaging_region_role_values MEANING("Picture the rule reads"),
    imaging_region_role_elements MEANING("Number of the element each texel lies in, which no region leaves"),
    imaging_region_role_labels MEANING("Link from each texel to its piece, which the last pass follows, as 32-bit counts. A caller who makes this image allows texture atomics on it"),
    imaging_region_role_counts MEANING("Entries the picture needs, the unused first one among them, then the entry each row starts at"),
    imaging_region_role_pieces MEANING("Region_piece for each part of a region the edges of the tile cut apart"),
    imaging_region_role_regions MEANING("Region at the entry its texels name. Entry 0 and those of pieces that joined another hold nothing"),
    imaging_region_role_numbers MEANING("Entry of the region each texel lies in, and its key plus 1. 0 in both outside every region"),
    imaging_region_role_places MEANING("Meters from the center of its region along the longest spread and across it, then both over the half extent"),
    imaging_region_role_cuts MEANING("Place in the raw block, in meters, that each region was cut from"),
    imaging_region_role_lifts MEANING("Rise in meters each region was laid with in red, and its slope in green and blue")
} imaging_region_role;

typedef struct imaging_region_search {
    Relief_domain domain;
    Region_rule rule;
    Region_stock stock;
} imaging_region_search;

// --- [OUTLINES]

typedef enum __attribute__((enum_extensibility(closed))) imaging_outline_role : uint32_t {
    imaging_outline_role_mask MEANING("Picture of drawn shapes, covered inside them"),
    imaging_outline_role_distance MEANING("Meters to the nearest edge in red, below 0 inside a shape, and the direction out of it to the right and down in green and blue")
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

[[gnu::nothrow]] MEANING(
    "Passes that find heights from normals, normals, the open sky, curvature and the way downhill from heights, and carry planes along that way. It states the work of the wanted roles alone") size_t
    imaging_relief_plan(const imaging_relief* relief, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that find the connected regions of a picture and measure each. Labels, pieces and regions the caller holds take another stock without a new search") size_t
    imaging_regions_plan(const imaging_region_search* search, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that measure the distance to the edge of drawn shapes, finer than a texel. The regions of that distance are the shapes") size_t
    imaging_outline_plan(const imaging_outline* outline, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
