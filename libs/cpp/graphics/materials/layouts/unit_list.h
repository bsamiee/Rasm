#pragma once

#include "graphics/materials/slots.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifndef __METAL_VERSION__
#include <stddef.h>

#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_set_corner {
    packed_float2 place PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Corner of the finished outline on the wall, y up");
    float bulge PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Bulge of the side that leaves it: tangent of a quarter of its arc, 0 straight, above 0 outward");
} material_set_corner;

MATERIAL_ROWS(material_set_corner);

typedef struct material_set_unit {
    packed_float2 middle PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Middle of the face of the whole unit it came from, y up");
    packed_float2 along PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction of the length of that unit, radial for a voussoir");
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length and height of the face of that unit");
    uint32_t first_corner MEANING("First of its corners in the list all units share, counted from 0");
    uint32_t corner_count MEANING("Corners of its outline, counterclockwise. 0 where the outline comes from a drawing and the row gives the rest");
    uint32_t element MEANING("Identity shared by every piece and every face of one unit");
    uint32_t piece MEANING("Number of the piece where a cut parted the unit, 0 for the first");
    uint32_t kind ENTRY("kinds", "Kind of unit it is, as stretcher, header or voussoir");
    uint32_t lot ENTRY("lots", "Lot it came from");
    uint32_t sawn MEANING("Bit of each side, from its first corner on, 1 where it was cut and 0 where it was molded");
    uint32_t region MEANING("Region it was found in, counted from 0");
    int32_t address MEANING("Place along its course, course from the bed datum up, and leaf into the wall")[3];
    float projection PARAMETER(parameter_unit_meter, -0.5F, 0.5F, "Distance its face stands proud of the wall line");
} material_set_unit;

MATERIAL_ROWS(material_set_unit);

typedef struct material_unit_choice {
    int32_t address MEANING("Place the unit lies in: along its course, course, and leaf into the wall")[3];
    int32_t drawn MEANING("Place whose draw it takes, its own where the unit is kept and another where two change places")[3];
    uint32_t object MEANING("Object that draw was made for");
    uint32_t lot ENTRY("lots", "Lot it takes, none where the draw decides");
} material_unit_choice;

MATERIAL_ROWS(material_unit_choice);

typedef enum __attribute__((enum_extensibility(closed))) material_unit_state : uint32_t {
    material_unit_state_set_out MEANING("As drawn, every side straight and every joint as wide as the row makes it"),
    material_unit_state_laid MEANING("As fired and placed, with shrinkage, tolerance and turn")
} material_unit_state;

typedef enum __attribute__((enum_extensibility(closed))) material_landing : uint32_t {
    material_landing_joint MEANING("The middle of a joint"),
    material_landing_middle MEANING("The middle of a unit"),
    material_landing_wider MEANING("Whichever of the two leaves the wider cut at the ends")
} material_landing;

typedef struct material_unit_window {
    packed_float3 low MEANING("Corner of the region in meters from the origin of the layout");
    packed_float2 cell MEANING("Sides of a square that is searched at once, no wider than the smallest unit");
    uint32_t across MEANING("Axis the squares run along, 0 to 2");
    uint32_t up MEANING("Axis the rows of squares are stacked along");
    uint32_t columns MEANING("Squares in a row of them");
    uint32_t region;
    uint32_t object;
    material_unit_state state;
} material_unit_window;

static_assert(sizeof(material_unit_window) == 44U && alignof(material_unit_window) == 4U);
static_assert(sizeof(material_set_corner) == 12U && alignof(material_set_corner) == 4U && sizeof(material_unit_choice) == 32U);
static_assert(sizeof(material_set_unit) == 72U && alignof(material_set_unit) == 4U && __builtin_offsetof(material_set_unit, address) == 56U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef struct material_unit_region {
    packed_float3 low MEANING("Corner of a box in meters, x to the right along the wall, y up and z into it from its face");
    packed_float3 high;
    packed_float3 facing MEANING(
        "Outward direction of the face seen: z below 0 for the wall itself, x or y for a return, a sill or a head. Outlines on a return run along z and up y, on a sill or a head along x and z");
} material_unit_region;

typedef struct material_unit_request {
    const material_unit_region* regions MEANING(
        "Faces to list, any number. A piece belongs to a face where the middle of its whole unit, or the place of the piece nearest to it, lies in the box, low sides included");
    size_t region_count;
    size_t node MEANING("Index in the graph of the stage that lays the units");
    uint32_t object MEANING("Object the draws take in, 0 for none");
    material_unit_state state;
    float saw MEANING("Meters a saw cut takes where two pieces come out of one unit");
    uint32_t reserved;
} material_unit_request;

typedef struct material_unit_tally {
    uint32_t kind MEANING("Entry of the layout's kinds, counted from 1, 0 for none");
    uint32_t lot MEANING("Entry of the layout's lots, counted from 1, 0 for none");
    uint32_t whole MEANING("Units nothing cut");
    uint32_t cut MEANING("Pieces cuts made");
    uint32_t ordered MEANING("Whole units to buy for both, without breakage. Two pieces of one lot share a unit where their lengths and a saw cut fit in it");
    float area MEANING("Square meters of face on every region, joints left out");
} material_unit_tally;

typedef struct material_unit_list {
    material_set_unit* _Nullable units;
    size_t unit_capacity;
    size_t unit_count MEANING("Units there are, whatever the capacity");
    material_set_corner* _Nullable corners;
    size_t corner_capacity;
    size_t corner_count MEANING("Corners there are, whatever the capacity");
    material_unit_tally* _Nullable tallies MEANING("One for each kind and lot in use. A unit seen on several faces counts once");
    size_t tally_capacity;
    size_t tally_count MEANING("Tallies there are, whatever the capacity");
    size_t unplaced MEANING("Kept or exchanged units whose place no region holds");
} material_unit_list;

typedef struct material_unit_start {
    packed_float2 origin MEANING("Origin of the layout that gives this start");
    material_landing along MEANING("What lands on the plumb line, a joint or the middle of a unit");
    material_landing up MEANING("What lands on the level line");
    packed_float4 ends MEANING("Least length left at the left and right ends, then least height at the foot and head, over every course. A whole unit where nothing is cut");
    packed_float2 narrowest MEANING("Least length and least height in meters among all its cut pieces, those at openings included, 0 where nothing is cut");
    uint32_t cut;
    uint32_t ordered;
} material_unit_start;

static_assert(sizeof(material_unit_region) == 36U && sizeof(material_unit_request) == 40U && sizeof(material_unit_tally) == 24U);
static_assert(sizeof(material_unit_list) == 80U && sizeof(material_unit_start) == 48U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#define MATERIAL_UNIT_OPERATIONS(OPERATION) \
    OPERATION(program_units_read, \
        material_status, \
        (material_program * program, const material_unit_request* request, material_unit_list* list, const material_error* _Nullable* _Nullable error), \
        MEANING("Lists the units a stage lays over regions of a wall. Counts are always written, and rows only up to each capacity, so a call without storage gives the counts")) \
    OPERATION(program_starts_read, \
        material_status, \
        (material_program * program, const material_unit_request* request, material_unit_start* _Nullable starts, size_t capacity, size_t* count, const material_error* _Nullable* _Nullable error), \
        MEANING("Lists the ways the layout can start on the regions, each with its cuts and the units to buy"))

#pragma clang assume_nonnull end

#endif
