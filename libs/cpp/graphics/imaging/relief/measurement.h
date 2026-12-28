#pragma once

#include <stddef.h>
#include <stdint.h>

#include "domain.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/parameter.h"
#include "heights.h"
#include "regions.h"
#include "sky_view.h"
#include "transport.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [RELIEF]

typedef enum relief_role : uint32_t {
    relief_role_heights MEANING("Heights in meters, NaN where the picture has none"),
    relief_role_levels MEANING("Those heights in red at every mip level, each texel the mean of the finer ones under it"),
    relief_role_sky MEANING("Mean direction of the open sky, y up, and the share of its light a point receives in alpha. What a request that names no role gets"),
    relief_role_curvature MEANING("Largest and smallest convexity in 1/m in red and green, and the axis of the largest to the right and down"),
    relief_role_flow MEANING("Way downhill to the right and down, its length from 0 on level ground toward 1 on steep ground. A caller can hold any other flow"),
    relief_role_controls MEANING("Turn of each path in radians in red, and a factor on its length in green"),
    relief_role_planes MEANING("First of 8 planes to carry along the flow, the others in the roles after it. The first ranks texels where the highest or lowest value is kept"),
    relief_role_carried MEANING("First of the 8 carried planes, in the order of their sources") = relief_role_planes + relief_planes,
    relief_role_count = relief_role_carried + relief_planes
} relief_role;

typedef struct Relief_part {
    uint32_t x;
    uint32_t y;
    uint32_t width MEANING("Texels across, 0 for all up to the right edge");
    uint32_t height MEANING("Texels down, 0 for all up to the bottom edge");
} Relief_part;

typedef struct Relief_measurement {
    Relief_domain domain;
    Relief_sky_view sky_view;
    Relief_curvature curvature;
    Relief_downslope downslope;
    Relief_transport transport;
    uint32_t channel PARAMETER(parameter_unit_one, 0, 3, "Channel of the picture that holds the heights");
    Relief_part part MEANING("Texels to measure, as where a brush has changed the heights. The heights around them still count");
} Relief_measurement;

// --- [REGIONS]

typedef enum __attribute__((enum_extensibility(closed))) region_role : uint32_t {
    region_role_values MEANING("Picture the rule reads"),
    region_role_elements MEANING("Number of the element each texel lies in, which no region leaves"),
    region_role_labels MEANING("Link from each texel to its piece, which the last pass follows"),
    region_role_counts MEANING("Entries the picture needs, the unused first one among them, then the entry each row starts at"),
    region_role_pieces MEANING("Region_piece for each part of a region the edges of the tile cut apart"),
    region_role_regions MEANING("Region at the entry its texels name. Entry 0 and those of pieces that joined another hold nothing"),
    region_role_numbers MEANING("Entry of the region each texel lies in, and its key plus 1. 0 in both outside every region"),
    region_role_places MEANING("Meters from the center of its region along the longest spread and across it, then both over the half extent"),
    region_role_cuts MEANING("Place in the raw block, in meters, that each region was cut from"),
    region_role_lifts MEANING("Rise in meters each region was laid with in red, and its slope in green and blue")
} region_role;

typedef struct Region_search {
    Relief_domain domain;
    Region_rule rule;
    Region_stock stock;
} Region_search;

static_assert(sizeof(Relief_part) == 16U && alignof(Relief_part) == 4U);
static_assert(sizeof(Relief_measurement) == 92U && alignof(Relief_measurement) == 4U);
static_assert(__builtin_offsetof(Relief_measurement, curvature) == 28U && __builtin_offsetof(Relief_measurement, transport) == 48U && __builtin_offsetof(Relief_measurement, part) == 76U);
static_assert(sizeof(Region_search) == 68U && alignof(Region_search) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that find the open sky, the curvature and the way downhill of a height field, and carry planes along that way. It states the work of the wanted roles alone") size_t
    imaging_relief_plan(const Relief_measurement* measurement, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that find the connected regions of a picture and measure each. Labels, pieces and regions the caller holds take another stock without a new search") size_t
    imaging_regions_plan(const Region_search* search, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
