#pragma once

#include "graphics/materials/slots.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/materials/bake.h"
#include "graphics/materials/design.h"
#include "graphics/materials/library.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_set_corner {
    packed_float2 place PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Corner of the finished outline on the wall, y up");
    float bulge PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Bulge of the side that leaves it: tangent of a quarter of its arc, 0 straight, above 0 away from the material");
    uint16_t ring MEANING("Closed line of its unit it lies on: 0 for the outline, which runs counterclockwise, 1 and on for holes, which run clockwise. The last corner of a line joins its first");
    uint16_t sawn MEANING("1 where the side that leaves it was cut, 0 where it was molded");
} material_set_corner;

ROWS(material_set_corner);

typedef struct material_set_unit {
    packed_float2 middle PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Middle of the face of the whole unit it came from, y up");
    packed_float2 along PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction of the length of that unit, radial for a voussoir");
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length and height of the face of that unit");
    uint32_t first_corner MEANING("First of its corners in the list all units share, counted from 0");
    uint32_t corner_count MEANING("Corners of its outline and then of each hole in it. 0 where a drawing gives the outline");
    uint32_t element MEANING("Identity shared by every piece and every face of one unit");
    uint32_t piece MEANING("Number of the piece where a cut parted the unit, 0 for the first");
    uint32_t kind ENTRY("kinds", "Kind of unit it is, as stretcher, header or voussoir");
    uint32_t lot WORD("Name of the lot it came from, 0 for none");
    uint32_t region MEANING("Region it was found in, counted from 0");
    int32_t address MEANING("Place along its course, course from the bed datum up, and leaf into the wall")[3];
    float projection PARAMETER(parameter_unit_meter, -0.5F, 0.5F, "Distance its face stands proud of the wall line");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance that unit reaches in from its face, 0 where nothing states it");
    float piece_depth PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance this piece of it reaches in, less where it was split behind its face");
    packed_float3 stock PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Sides of the unit it is sawn from, as the yard sells it, 0 for one bought in its own size");
} material_set_unit;

ROWS(material_set_unit);

typedef struct material_unit_choice {
    int32_t address MEANING("Place the unit lies in: along its course, course, and leaf into the wall")[3];
    int32_t drawn MEANING("Place whose draw it takes, its own where the unit is kept and another where two change places")[3];
    uint32_t object MEANING("Object that draw was made for");
    uint32_t lot WORD("Name of the lot it takes, 0 where the draw decides");
} material_unit_choice;

ROWS(material_unit_choice);

typedef enum __attribute__((enum_extensibility(closed))) material_unit_state : uint32_t {
    material_unit_state_set_out MEANING("As drawn, every side straight and every joint as wide as the row makes it"),
    material_unit_state_laid MEANING("As fired and placed, with shrinkage, tolerance and turn")
} material_unit_state;

typedef enum __attribute__((enum_extensibility(closed))) material_landing : uint32_t {
    material_landing_ends MEANING("Rows begin and end at the edges of the wall, with the quoins and closers of the bond"),
    material_landing_joint MEANING("The middle of a joint stands on the line, and the edges saw what crosses them"),
    material_landing_middle MEANING("The middle of a unit stands on the line, and the edges saw what crosses them")
} material_landing;

typedef struct material_unit_object {
    packed_float3 origin PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Point where the plumb line, the level line and the face of the wall meet, y up and z into the wall");
    packed_float3 low PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Lower left corner of the wall at its face. An axis whose two corners are equal runs on");
    packed_float3 high PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Upper right corner at its back");
    material_landing along MEANING("What stands on the plumb line");
    material_landing up MEANING("What lies on the level line");
    uint32_t object MEANING("Number of the object it belongs to. A single row serves every object");
    material_unit_choice_rows choices MEANING("Units the object keeps or exchanges");
} material_unit_object;

ROWS(material_unit_object);

typedef struct material_unit_search {
    packed_float3 low MEANING("Corner of the region on the wall");
    packed_float2 cell MEANING("Sides of a square that is searched at once, no wider than the smallest unit");
    uint32_t across MEANING("Axis the squares run along, 0 to 2");
    uint32_t up MEANING("Axis the rows of squares are stacked along");
    uint32_t region;
    uint32_t unit_capacity;
    uint32_t corner_capacity;
    material_unit_state state;
} material_unit_search;

typedef struct material_unit_totals {
    uint32_t units MEANING("Units found, those past the capacity included");
    uint32_t corners;
} material_unit_totals;

typedef enum __attribute__((enum_extensibility(closed))) material_unit_listing : uint32_t {
    material_unit_listing_whole MEANING("Every unit can be listed"),
    material_unit_listing_undivided MEANING("The stage lays one undivided piece"),
    material_unit_listing_turned MEANING("The pattern lies at an angle, and the edges of a wall would cut its units aslant"),
    material_unit_listing_arched MEANING("An arch cuts the pattern"),
    material_unit_listing_drawn MEANING("Its units are drawn by halving blocks or in fans"),
    material_unit_listing_crossed MEANING("The edges of the wall cross units with more or other sides than a rectangle")
} material_unit_listing;

typedef struct material_unit_measure {
    material_unit_listing listing;
    packed_float3 smallest MEANING("Least sides of an uncut unit, each with the narrowest joint beside it. Of a cell, the sides of the squares it is searched in");
    packed_float3 low MEANING("Corner of what the layout fills on the wall, minus infinity where it runs on");
    packed_float3 high;
} material_unit_measure;

static_assert(sizeof(material_unit_search) == 44U && sizeof(material_unit_totals) == 8U && sizeof(material_unit_measure) == 40U);
static_assert(sizeof(material_set_corner) == 16U && alignof(material_set_corner) == 4U && sizeof(material_unit_choice) == 32U);
static_assert(sizeof(material_set_unit) == 88U && alignof(material_set_unit) == 4U && __builtin_offsetof(material_set_unit, address) == 52U);
static_assert(sizeof(material_unit_object) == 64U && alignof(material_unit_object) == 8U);

#ifndef __METAL_VERSION__

#pragma clang assume_nonnull begin

typedef struct material_unit_region {
    packed_float3 low MEANING("Corner of a box in meters, x to the right along the wall, y up and z into it from its face");
    packed_float3 high;
    packed_float3 facing MEANING(
        "Outward direction of the face seen: z below 0 for the wall itself, x or y for a return, a sill or a head. Outlines on a return run along z and up y, on a sill or a head along x and z");
} material_unit_region;

typedef struct material_unit_request {
    const material_unit_region* _Nullable regions MEANING("Faces to list, any number, none for the whole face of the object. The middle of a unit decides the face it belongs to, or the place of a "
                                                          "cut piece nearest to that middle. Low sides of a box are included");
    size_t region_count;
    size_t node MEANING("Stage of the design that lays the units, counted from 1, 0 for the one whose units the finished surface shows");
    material_unit_state state;
    float saw MEANING("Meters a saw cut takes where two pieces come out of one unit");
} material_unit_request;

typedef struct material_unit_tally {
    const char* _Nullable kind_name MEANING("Name of the kind in the design, null where it has none. The design owns every name");
    const char* _Nullable lot_name;
    uint32_t kind MEANING("Entry of the layout's kinds, counted from 1, 0 for none");
    uint32_t lot MEANING("Number that name stands for, 0 for none");
    uint32_t whole MEANING("Units no edge or opening cuts, those laid in a smaller size included");
    uint32_t cut MEANING("Pieces edges and openings cut");
    float area MEANING("Square meters of face on every region, joints and holes left out");
    uint32_t reserved;
} material_unit_tally;

typedef struct material_unit_order {
    const char* _Nullable lot_name;
    const char* _Nullable kind_name MEANING("Kind bought in a size of its own, null for the unit the others are sawn from");
    packed_float3 size MEANING("Sides of the whole unit, the longest first");
    uint32_t kind;
    uint32_t lot;
    uint32_t count MEANING("Whole units to buy, without breakage. A unit is sawn into strips, the widest first, and each strip into pieces, the longest first, with a saw cut between each two");
} material_unit_order;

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
    material_unit_order* _Nullable orders MEANING("What to buy, one for each lot and size, counted from the units as set out");
    size_t order_capacity;
    size_t order_count MEANING("Orders there are, whatever the capacity");
    size_t unplaced MEANING("Kept or exchanged units whose place no region holds");
} material_unit_list;

typedef struct material_unit_start {
    material_landing along MEANING("As the object takes it");
    material_landing up;
    packed_float4 ends MEANING("Least length left at the left and right ends, then least height at the foot and head, over every course. A whole unit where nothing is cut");
    packed_float2 narrowest MEANING("Least length and least height in meters among all its cut pieces, those at openings included, 0 where nothing is cut");
    uint32_t cut;
    uint32_t ordered MEANING("Whole units to buy, of every lot and size");
} material_unit_start;

static_assert(sizeof(material_unit_region) == 36U && sizeof(material_unit_request) == 32U && sizeof(material_unit_tally) == 40U);
static_assert(sizeof(material_unit_order) == 40U && sizeof(material_unit_list) == 104U && sizeof(material_unit_start) == 40U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#define MATERIAL_UNIT_OPERATIONS(OPERATION) \
    OPERATION(design_units_read, \
        material_status, \
        (const material_design* design, \
            const material_instance* _Nullable instance MEANING("What belongs to the wall, as a bake takes it: its material_unit_object rows, given at the objects of the layout, and its number"), \
            const material_unit_request* request, \
            material_unit_list* list, \
            const material_error* _Nullable* _Nullable error), \
        MEANING( \
            "Lists the units a stage lays on the faces of a wall, by region, course and place along it. The design needs no program. Counts are always written and rows up to each capacity, so a " \
            "caller keeps room from the last answer and asks again only where a count passed it")) \
    OPERATION(design_starts_read, \
        material_status, \
        (const material_design* design, \
            const material_instance* _Nullable instance, \
            const material_unit_request* request, \
            material_unit_start* _Nullable starts, \
            size_t capacity, \
            size_t* count, \
            const material_error* _Nullable* _Nullable error), \
        MEANING( \
            "Every way the rows of a wall can start, with the cuts it makes on the first region and the units to buy for all of them. A start is taken by writing its two landings to the object"))

#ifdef __cplusplus
extern "C" {
#endif

MATERIAL_UNIT_OPERATIONS(MATERIAL_DECLARATION)

#ifdef __cplusplus
}
#endif

#pragma clang assume_nonnull end

#endif
