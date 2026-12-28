#pragma once

#include "domain.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/surfaces/location.h"
#else
#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { region_link_words = 3, region_piece_words = 5, region_middle_sums = 8, region_spread_sums = 6, region_seam_lines = 6 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [OUTLINES]

typedef struct Relief_boundary {
    float level PARAMETER(parameter_unit_one, 0x1p-126F, 1.0F, "Coverage at the edge. A side of the mask holds at most 16,384 texels where it repeats and 32,767 elsewhere") USUAL(0.5F, 0.5F);
    uint32_t channel PARAMETER(parameter_unit_one, 0, 3, "Channel of the mask");
} Relief_boundary;

typedef enum __attribute__((enum_extensibility(closed))) imaging_outline_role : uint32_t {
    imaging_outline_role_mask MEANING("Picture of drawn shapes, covered inside them"),
    imaging_outline_role_distance MEANING("Meters to the nearest edge in red, below 0 inside a shape, and the direction out of it to the right and down in green and blue"),
    imaging_outline_role_coverage MEANING("Picture above 0 in alpha where a chart lies, the positions where absent. Past it the mask goes on by the closest texel, as a border is no edge"),
    imaging_outline_role_charts MEANING("Number of the chart each texel lies in or past. What another chart holds is no edge of this one, and a chart ends at the edges of the tile"),
    imaging_outline_role_continuations MEANING("Rows of imaging_continuation, one for each texel past a chart. Edges across a seam count as far as the rows reach"),
    imaging_outline_role_positions MEANING("Point of a mesh in meters under each texel, above 0 in alpha where a chart lies. Distances are then in meters of the mesh, however wide a texel is")
} imaging_outline_role;

typedef struct imaging_outline {
    Relief_domain domain;
    Relief_boundary boundary;
    uint32_t continuations MEANING("Rows of continuations, 0 for none");
} imaging_outline;

// --- [REGIONS]

typedef struct Region_rule {
    float low MEANING("Least value inside a region");
    float high MEANING("Greatest value inside a region");
    float step MEANING("Greatest difference between joined neighbors");
    uint32_t channel PARAMETER(parameter_unit_one, 0, 3, "Channel the rule reads");
    uint32_t diagonal MEANING("1 to join texels that touch at a corner");
    uint32_t capacity MEANING("Entries of the buffer of regions, of which the first stays unused. A picture needs one more than the pieces its regions are in, as the edges of a repeating "
                              "tile cut a region that crosses them. Pieces past the capacity in reading order are left out. 0 lets a plan take one for every 16 texels");
} Region_rule;

typedef struct Region {
    packed_float3 centroid
        MEANING("Center in meters. On a picture it lies past the tile where a region crosses its seam, and its third lane is 0. On a mesh it is the point of the surface under the mean of the "
                "region's texels, whatever charts they lie in");
    packed_float3 axis MEANING("Unit vector along the longest spread, y down on a picture");
    packed_float3 across MEANING("Unit vector at right angles to the axis, turned from it as down is from right for someone who faces the surface");
    packed_float2 half_extent MEANING("Half length and half width in meters of the rectangle with the same spread, on a mesh once it is rolled out flat");
    float area PARAMETER(parameter_unit_one, 0.0F, 1.0e6F, "Square meters");
    uint32_t key MEANING("First texel, which names the region from run to run. Its column lies in the low 16 bits and its row above them");
    uint32_t endless MEANING("Axes along which the region meets itself around the tile, 1 across and 2 down. Along these its center is that of its texels on the tile. 0 on a mesh");
#ifdef __METAL_VERSION__

    MEANING("A place of the surface rolled out flat about the center: meters along the axis and across it") auto laid(Surface_location at) const -> Surface_location;
#endif
} Region;

typedef struct Region_stock {
    packed_float3 spread MEANING("Standard deviation in meters of where each region was cut from");
    float turn PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Standard deviation of each region's turn in the stock");
    float tilt PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the slope each region was laid with") USUAL(0.0F, 0.03F);
    float rise PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Standard deviation of how far each region stands proud") USUAL(0.0F, 0.003F);
    uint32_t seed SEED("Draw of the stock");
} Region_stock;

typedef enum __attribute__((enum_extensibility(closed))) imaging_region_role : uint32_t {
    imaging_region_role_values MEANING("Picture the rule reads"),
    imaging_region_role_elements MEANING("Number of the element each texel lies in, which no region leaves"),
    imaging_region_role_counts MEANING("Regions found in the rows above each row, and all of them after the last row, whether or not they fit"),
    imaging_region_role_regions MEANING("Region at the entry its texels name. Entry 0 and those of pieces that joined another hold nothing"),
    imaging_region_role_numbers MEANING("Entry of the region each texel lies in, the turns of the tile across and down, as signed numbers, that lead from the texel to its middle, and its key plus "
                                        "1. All 0 outside every region, and no turns on a mesh"),
    imaging_region_role_places MEANING("Meters from the center of its region along the longest spread and across it, then both over the half extent. On a mesh 0 where no point is given"),
    imaging_region_role_cuts MEANING("Place in the raw block, in meters, that each region was cut from"),
    imaging_region_role_lifts MEANING("Rise in meters each region was laid with in red, and its slope to the right and down in green and blue"),
    imaging_region_role_coverage MEANING("Picture above 0 in alpha where a chart lies, the positions where absent. What lies past it is in no region and counts for none, and is named after the "
                                         "texel where the surface goes on, or else the closest one that a chart covers"),
    imaging_region_role_entries MEANING("Entry of the region each texel lies in alone, as one 32-bit count, for a caller who needs no more"),
    imaging_region_role_charts MEANING("Number of the chart each texel lies in or past, which a region leaves by the rows of continuations alone"),
    imaging_region_role_positions MEANING("Point of a mesh in meters under each texel, above 0 in alpha where a chart lies. Regions are then measured on the mesh, so a stone has one middle and one "
                                          "area over several charts, and round a column the size it would have laid flat. Needed with continuations"),
    imaging_region_role_continuations MEANING("Rows of imaging_continuation, one for each texel past a chart. Regions go on there, under one entry and one key"),
    imaging_region_role_indices MEANING("Entry of the region each texel lies in as a number of a picture, for a mask, a field or a table that reads pictures. 0 outside every region, exact up to 2^24")
} imaging_region_role;

typedef struct imaging_region_search {
    Relief_domain domain;
    Region_rule rule;
    Region_stock stock;
    uint32_t continuations MEANING("Rows of continuations, 0 for none");
} imaging_region_search;

static_assert(sizeof(Region_rule) == 24U && sizeof(Region) == 56U && sizeof(Region_stock) == 28U);
static_assert(sizeof(Relief_boundary) == 8U && sizeof(imaging_outline) == 28U && sizeof(imaging_region_search) == 72U && alignof(imaging_region_search) == 4U);
static_assert(__builtin_offsetof(Region, half_extent) == 36U && __builtin_offsetof(Region, area) == 44U && __builtin_offsetof(Region, key) == 48U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that measure the distance to the edge of drawn shapes, finer than a texel. The regions of that distance are the shapes") size_t imaging_outline_plan(
    const imaging_outline* _Nonnull outline, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]]
MEANING("Passes that find the connected regions of a picture and measure each. Numbers and regions the caller holds take another stock without a new search") RECORD(imaging_region_role) size_t
    imaging_regions_plan(const imaging_region_search* _Nonnull search, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#else

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto Region::laid(const Surface_location at) const -> Surface_location {
    const float3 along(axis);
    const float3 down(across);
    const float3 out = metal::cross(down, along);
    const float3 between = safe_normalize(at.normal() + out);
    const float4 turn(metal::cross(between, out), metal::dot(between, out));
    const auto flat_out = [&](const float3 way) { return float3(metal::dot(way, along), metal::dot(way, down), 0.0F); };
    const float3 met = rotated(metal::normalize(turn + float4(0.0F, 0.0F, 0.0F, 1.0F)), at.point - float3(centroid));
    const float3 bend = metal::cross(turn.xyz, out);
    const float squared = metal::length_squared(bend);
    const float sine = metal::sqrt(squared);
    const float arc = squared > 1.0e-6F ? (metal::asin(metal::min(sine, 1.0F)) / sine - 1.0F) / squared : 1.0F / 6.0F;
    return {flat_out(met + bend * (metal::dot(met, bend) * arc)), flat_out(rotated(turn, at.dx)), flat_out(rotated(turn, at.dy)), -at.outward};
}

#endif
