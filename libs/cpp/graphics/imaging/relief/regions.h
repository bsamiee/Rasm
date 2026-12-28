#pragma once

#include "domain.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"
#else
#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { region_sums = 6, region_seam_lines = 6 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [OUTLINES]

typedef struct Relief_boundary {
    float level PARAMETER(parameter_unit_one, 0x1p-126F, 1.0F, "Coverage at the edge. A side of the mask holds at most 16,384 texels where it repeats and 32,767 elsewhere") USUAL(0.5F, 0.5F);
    uint32_t channel PARAMETER(parameter_unit_one, 0, 3, "Channel of the mask");
} Relief_boundary;

typedef enum __attribute__((enum_extensibility(closed))) imaging_outline_role : uint32_t {
    imaging_outline_role_mask MEANING("Picture of drawn shapes, covered inside them"),
    imaging_outline_role_distance MEANING("Meters to the nearest edge in red, below 0 inside a shape, and the direction out of it to the right and down in green and blue"),
    imaging_outline_role_coverage
    MEANING("Picture above 0 in alpha where a chart lies, as the positions of a mesh. Past it the mask goes on by the closest texel, so the border of a chart is no edge"),
    imaging_outline_role_charts MEANING("Number of the chart each texel lies in or past. What another chart holds is no edge of this one, however close it lies. A chart ends at the edges of the tile"),
    imaging_outline_role_continuations
    MEANING("Rows of imaging_continuation, one for each texel past a chart. The mask goes on there as the surface does, so an edge across a seam counts as far as the rows reach")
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
    uint32_t capacity MEANING("Entries of the piece and region buffers, of which the first stays unused. A picture needs one more than the pieces its regions are in, as the edges of a repeating "
                              "tile and the borders of charts cut a region that crosses them. Pieces past the capacity in reading order are left out. 0 lets a plan take one for every 16 texels");
} Region_rule;

typedef struct Region_link {
    uint32_t piece MEANING("Piece the link leads to");
    int32_t across MEANING("Tile widths that move this piece beside the other");
    int32_t down MEANING("Tile heights that move this piece beside the other");
} Region_link;

typedef struct Region_piece {
    uint32_t sums[region_sums][2];
    Region_link region MEANING("Piece that stands for the whole region");
    uint32_t seam MEANING("Piece this one joined without a turn of the tile, under the top bit, or else the number of its link, 0 for none");
    uint32_t endless MEANING("Axes along which the piece was found to meet itself");
} Region_piece;

typedef struct Region {
    packed_float2 centroid MEANING("Center in meters, past the tile where a region crosses its seam. On a mesh it is counted from the point under the first texel, right and down there, by the distance "
                                   "through the air, so it is one place whatever charts the region lies in");
    packed_float2 axis MEANING("Unit vector along the longest spread, y down");
    packed_float2 half_extent MEANING("Half length and half width in meters of the rectangle with the same spread");
    float area PARAMETER(parameter_unit_one, 0.0F, 1.0e6F, "Square meters");
    uint32_t key MEANING("First texel, which names the region from run to run. Its column lies in the low 16 bits and its row above them");
    uint32_t endless MEANING("Axes along which the region meets itself around the tile, 1 across and 2 down. Along these its center is that of its texels on the tile. 0 on a mesh");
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
    imaging_region_role_labels MEANING("Link from each texel to its piece, which the last pass follows, as 32-bit counts. A caller who makes this image allows texture atomics on it"),
    imaging_region_role_counts MEANING("Regions found in the rows above each row, and all of them after the last row, whether or not they fit"),
    imaging_region_role_pieces MEANING("Region_piece for each part of a region the edges of the tile or the borders of charts cut apart"),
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
    imaging_region_role_positions
    MEANING("Point of a mesh in meters under each texel, and above 0 in alpha where a chart lies. Regions are then measured on the mesh, so a stone that several charts cut through has one middle and "
            "one area. Needed with continuations"),
    imaging_region_role_continuations MEANING("Rows of imaging_continuation, one for each texel past a chart. Regions go on there, under one entry and one key")
} imaging_region_role;

typedef struct imaging_region_search {
    Relief_domain domain;
    Region_rule rule;
    Region_stock stock;
    uint32_t continuations MEANING("Rows of continuations, 0 for none");
} imaging_region_search;

static_assert(sizeof(Relief_boundary) == 8U && alignof(Relief_boundary) == 4U);
static_assert(sizeof(imaging_outline) == 28U && alignof(imaging_outline) == 4U);
static_assert(sizeof(Region_rule) == 24U && alignof(Region_rule) == 4U);
static_assert(sizeof(Region_link) == 12U && alignof(Region_link) == 4U);
static_assert(sizeof(Region_piece) == 68U && alignof(Region_piece) == 4U);
static_assert(sizeof(Region) == 36U && alignof(Region) == 4U);
static_assert(sizeof(Region_stock) == 28U && alignof(Region_stock) == 4U);
static_assert(__builtin_offsetof(Region, area) == 24U && __builtin_offsetof(Region, key) == 28U);
static_assert(sizeof(imaging_region_search) == 72U && alignof(imaging_region_search) == 4U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that measure the distance to the edge of drawn shapes, finer than a texel. The regions of that distance are the shapes") size_t imaging_outline_plan(
    const imaging_outline* _Nonnull outline, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that find the connected regions of a picture and measure each. Numbers and regions the caller holds take another stock without a new search") size_t
imaging_regions_plan(const imaging_region_search* _Nonnull search, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#else

// --- [TYPES] ---------------------------------------------------------------------------

struct Region_plane {
    float3 origin MEANING("Point under the first texel of the region");
    float3 right;
    float3 down;

    static auto of(const metal::texture2d<float, metal::access::read> positions, const metal::texture2d<uint, metal::access::read> charts, const uint key) -> Region_plane {
        const Surface_location first = surface_steps(positions, charts, uint2(as_type<ushort2>(key)));
        const metal::float3x3 axes = surface_axes(first);
        return {first.point, axes[0] * -first.outward, axes[1]};
    }

    auto operator()(const float3 point) const -> float2 {
        const float3 way = point - origin;
        return safe_normalize(float2(metal::dot(way, right), metal::dot(way, down))) * metal::length(way);
    }

    auto lifted(const float2 at) const -> float3 { return origin + right * at.x + down * at.y; }

    auto laid(const Surface_location at) const -> Surface_location {
        const float2 here = (*this)(at.point);
        return {float3(here, 0.0F), float3((*this)(at.point + at.dx) - here, 0.0F), float3((*this)(at.point + at.dy) - here, 0.0F)};
    }
};

#endif
