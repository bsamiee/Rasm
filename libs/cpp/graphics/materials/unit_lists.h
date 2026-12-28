#pragma once

#include <stddef.h>

#include "bake.h"
#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "design.h"
#include "layouts/unit_list.h"
#include "library.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_unit_region {
    packed_float3 low MEANING("Corner of a box in meters, x to the right along the wall, y up and z into it from its face");
    packed_float3 high;
    packed_float3 facing MEANING("Outward direction of the face seen: z below 0 for the wall itself, x or y for a return, a sill or a head. Outlines on a return run along z and up y, on a sill or a "
                                 "head along x and z");
} material_unit_region;

typedef enum __attribute__((enum_extensibility(closed))) material_wall_edge : uint32_t {
    material_wall_edge_left,
    material_wall_edge_right,
    material_wall_edge_foot,
    material_wall_edge_head
} material_wall_edge;

typedef struct material_unit_crossing {
    float place MEANING("Meters up the wall for its left and right edge and along it for its foot and head, counted as its units are, where a joint of the surface beyond ends");
    material_wall_edge edge;
} material_unit_crossing;

typedef struct material_unit_request {
    const material_unit_region* _Nullable regions MEANING("Faces to list, any number. None for the whole face of the object, or for one repeat of the units where they lie on no wall. The middle of a "
                                                          "unit decides the face it belongs to, or the place of a "
                                                          "cut piece nearest to that middle. Low sides of a box are included");
    size_t region_count;
    size_t node MEANING("Stage of the design that lays the units, counted from 1, 0 for the one whose units the finished surface shows");
    packed_float2 tile MEANING("Width and height of the tile whose bake lays the units, which closes their joints over it, 0 for a side that ends");
    float stretch MEANING("Most that bake may change a spacing by, as its domain states");
    material_unit_state state;
    float saw MEANING("Meters a saw cut takes where two pieces come out of one unit");
    uint32_t reserved;
    const material_unit_crossing* _Nullable beyond
        MEANING("Joints of the surfaces beside the first region, as its joints that end at an edge are listed. A reading of starts says how far those here lie "
                "from them");
    size_t beyond_count;
} material_unit_request;

typedef struct material_unit_tally {
    const char* _Nullable kind_name MEANING("Name of the kind in the design, null where it has none. The design owns every name");
    const char* _Nullable lot_name;
    uint32_t kind MEANING("Number that name stands for, 0 for none");
    uint32_t lot MEANING("Number that name stands for, 0 for none");
    uint32_t whole MEANING("Units no edge or opening cuts, those laid in a smaller size included");
    uint32_t cut MEANING("Pieces edges and openings cut");
    float area MEANING("Square meters of face on every region, joints and holes left out");
    uint32_t reserved;
} material_unit_tally;

typedef struct material_unit_order {
    const char* _Nullable lot_name;
    const char* _Nullable kind_name MEANING("Kind bought as itself, for its size or its molded face, null for the plain unit the others are sawn from");
    packed_float3 size MEANING("Sides of the whole unit, the longest first");
    uint32_t kind;
    uint32_t lot;
    uint32_t count MEANING("Whole units to buy, without breakage. A unit is sawn into strips, the widest first, and each strip into pieces, the longest first, with a saw cut between each two");
} material_unit_order;

typedef struct material_set_joint {
    const char* _Nullable joint_name MEANING("Name of the joint in the design, as bed or perpend, null where it has none");
    packed_float2 from MEANING("Ends of its middle line, y up. Lines meet where joints cross, and a bed ends where the unit above or below it does");
    packed_float2 to;
    float bulge MEANING("Bulge of the line, as of a side");
    float width MEANING("Distance between the two units, 0 where they touch");
    uint32_t joint MEANING("Number that name stands for, 0 for none");
    uint32_t region MEANING("Region it was found in, counted from 0");
    uint32_t units MEANING("Units on its two sides, by their place in the list from 0. Across the border of one repeat the second stands a repeat further on, so one unit can stand on both")[2];
} material_set_joint;

typedef struct material_unit_zone {
    const char* _Nullable name MEANING("Name of the zone in the design, null where it has none or a wall gave its number alone");
    uint32_t named MEANING("Number that name stands for, 0 for none");
    uint32_t zone MEANING("Number its units carry, which a choice states with their address. Zones of one name share it");
    uint32_t place MEANING("Its place, counted from 1 through the zones of the design and then those of the wall");
    uint32_t copy MEANING("Copies of it before this one, along the wall and then up it");
} material_unit_zone;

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
    material_set_joint* _Nullable joints MEANING("Middles of the joints between two units, along an arc where their sides are round, those across the border of a repeat drawn whole and once");
    size_t joint_capacity;
    size_t joint_count MEANING("Joints there are, whatever the capacity");
    material_unit_zone* _Nullable zones MEANING("One for each copy of each zone on the face of the wall, in the order they are laid");
    size_t zone_capacity;
    size_t zone_count MEANING("Zones there are, whatever the capacity");
    size_t unplaced MEANING("Kept or exchanged units whose place no region holds");
    packed_float2 repeat MEANING("Width and height after which the units come round again, those of the tile where one is given, 0 on a side where they do not");
} material_unit_list;

typedef struct material_unit_start {
    material_landing along MEANING("As the object takes it");
    material_landing up;
    packed_float4 ends MEANING("Least length left at the left and right ends, then least height at the foot and head, over every course. A whole unit where nothing is cut");
    packed_float2 narrowest MEANING("Least length and least height in meters among all its cut pieces, those at openings included, 0 where nothing is cut");
    uint32_t cut;
    uint32_t ordered MEANING("Whole units to buy, of every lot and size");
    packed_float4 strayed
        MEANING("Farthest a joint beyond the left, the right, the foot and the head lies from the nearest joint here that ends at that edge, in meters. 0 where all meet or none was given, "
                "and infinite where no joint here ends there");
} material_unit_start;

static_assert(sizeof(material_unit_region) == 36U && sizeof(material_unit_request) == 64U && sizeof(material_unit_tally) == 40U);
static_assert(sizeof(material_unit_order) == 40U && sizeof(material_unit_list) == 160U && sizeof(material_unit_zone) == 24U && sizeof(material_set_joint) == 48U && sizeof(material_unit_start) == 56U
              && sizeof(material_unit_crossing) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#define MATERIAL_UNIT_OPERATIONS(OPERATION) \
    OPERATION(design_units_read, \
        material_status, \
        (const material_design* design, \
            const material_instance* _Nullable instance MEANING("What belongs to the wall, as a bake takes it: its material_unit_object rows, given at the objects of the layout, and its number"), \
            const material_unit_request* request, \
            material_unit_list* list, \
            const material_error* _Nullable* _Nullable error), \
        MEANING("Lists the units a stage lays on the faces of a wall, by region, course and place along it. The design needs no program. Counts are always written and rows up to each capacity, so " \
                "a " \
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
        MEANING("Every way the rows of a wall can start, with the cuts it makes on the first region and the units to buy for all of them. A start is taken by writing its two landings to the " \
                "object"))

MATERIAL_UNIT_OPERATIONS(MATERIAL_DECLARATION)

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
