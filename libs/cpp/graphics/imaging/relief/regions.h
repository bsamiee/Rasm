#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { region_sums = 6, region_seam_lines = 6 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Region_rule {
    float low MEANING("Least value inside a region");
    float high MEANING("Greatest value inside a region");
    float step MEANING("Greatest difference between joined neighbors");
    uint32_t channel MEANING("Channel the rule reads");
    uint32_t diagonal MEANING("1 to join texels that touch at a corner");
    uint32_t capacity MEANING("Entries of the piece and region buffers, of which the first stays unused. The count buffer holds a number for each row and one before them, the entries the "
                              "picture needs with that first one. Regions past the capacity in reading order are left out. 0 lets a plan take one region for every 16 texels");
} Region_rule;

typedef struct Region_link {
    uint32_t piece MEANING("Piece the link leads to");
    int32_t across MEANING("Tile widths that move this piece beside the other");
    int32_t down MEANING("Tile heights that move this piece beside the other");
} Region_link;

typedef struct Region_piece {
    uint32_t sums[region_sums][2];
    Region_link region MEANING("Piece that stands for the whole region");
    uint32_t seam MEANING("Number of the link to another piece over a seam, 0 for none");
    uint32_t endless MEANING("Axes along which the piece was found to meet itself");
} Region_piece;

typedef struct Region {
    packed_float2 centroid MEANING("Center in meters, past the tile where a region crosses its seam");
    packed_float2 axis MEANING("Unit vector along the longest spread, y down");
    packed_float2 half_extent MEANING("Half length and half width in meters of the rectangle with the same spread");
    float area PARAMETER(parameter_unit_one, 0.0F, 1.0e6F, "Square meters");
    uint32_t key MEANING("First texel, which names the region from run to run");
    uint32_t endless MEANING("Axes along which the region meets itself around the tile, 1 across and 2 down. Along these its center is that of its texels on the tile");
} Region;

typedef struct Region_stock {
    packed_float3 spread MEANING("Standard deviation in meters of where each region was cut from");
    float turn PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Standard deviation of each region's turn in the stock");
    float tilt PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the slope each region was laid with") USUAL(0.0F, 0.03F);
    float rise PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Standard deviation of how far each region stands proud") USUAL(0.0F, 0.003F);
    uint32_t seed MEANING("Draw of the stock");
} Region_stock;

static_assert(sizeof(Region_rule) == 24U && alignof(Region_rule) == 4U);
static_assert(sizeof(Region_link) == 12U && alignof(Region_link) == 4U);
static_assert(sizeof(Region_piece) == 68U && alignof(Region_piece) == 4U);
static_assert(sizeof(Region) == 36U && alignof(Region) == 4U);
static_assert(sizeof(Region_stock) == 28U && alignof(Region_stock) == 4U);
static_assert(__builtin_offsetof(Region, area) == 24U && __builtin_offsetof(Region, key) == 28U);
