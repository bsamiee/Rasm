#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"

#include "zones.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_corner_trimming = 0x8000 };

CONSTANT float material_flat_bulge = 0.002F;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_set_corner {
    packed_float2 place PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Corner of the finished outline on the wall, y up");
    float bulge PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Bulge of the side that leaves it: tangent of a quarter of its arc, 0 straight, above 0 away from the material");
    uint16_t ring MEANING("Closed line of its unit it lies on: 0 for the outline, which runs counterclockwise, 1 and on for holes, which run clockwise. The last corner of a line joins its first");
    uint8_t sawn MEANING("1 where the side that leaves it was cut, 0 where it was molded");
    uint8_t joint MEANING("Entry of the joints that side faces, counted from 1, 0 where it faces none or none is named");
} material_set_corner;

ROWS(material_set_corner);

typedef struct SUBJECT(pattern) material_set_unit {
    packed_float2 middle PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Middle of the face of the whole unit it came from, y up");
    packed_float2 along PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction of the length of that unit, the longer side of a voussoir");
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length and height of the face of that unit");
    uint32_t first_corner MEANING("First of its corners in the list all units share, counted from 0");
    uint32_t corner_count MEANING("Corners of its outline and then of each hole in it, what the section of its kind takes off a return or a top left on. 0 where a drawing gives the outline");
    uint32_t element MEANING("Identity shared by every piece and every face of one unit");
    uint32_t piece MEANING("Number of the piece where a cut parted the unit, 0 for the first");
    uint32_t kind WORD("Name of its kind, as stretcher, header or voussoir, 0 for none");
    uint32_t lot WORD("Name of the lot it came from, 0 for none");
    uint32_t region MEANING("Region it was found in, counted from 0");
    int32_t address MEANING("Place along its course, course from the bed datum up, and leaf into the wall")[3];
    float projection PARAMETER(parameter_unit_meter, -0.5F, 0.5F, "Distance its face stands proud of the wall line");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance that unit reaches in from its face, 0 where nothing states it");
    float piece_depth PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance this piece of it reaches in, less where it was split behind its face");
    float standing PARAMETER(parameter_unit_one, -0.5F, 0.5F, "Place within its batch, as from the bottom of a kiln to its top, 0 in the middle");
    packed_float4 splay PARAMETER(parameter_unit_meter,
        -100.0F,
        100.0F,
        "Meters the left, right, foot and head of the unit lie farther out at the back than at the face, below 0 where a side draws in. Left to right follows along, foot to head a quarter turn "
        "counterclockwise from it");
    packed_float3 stock PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Sides of the unit it is sawn from, as the yard sells it, 0 for one bought in its own size");
    uint32_t zone MEANING("Number of the zone it was laid in, from its name and the copy it is. A zone without a name takes its place, counted from 1 through those of the design and then those of "
                          "the wall, and 131,072 more for each copy before it. 0 for the wall around them");
    float inset PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Place the piece starts on the axis into the wall");
    packed_float2 covered PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length and height under the courses above, in addition to the face in view");
    uint32_t unfired PARAMETER(parameter_unit_one, 0, 1, "1 for a drawn piece before tolerance and firing, 0 for the finished shape");
} material_set_unit;

ROWS(material_set_unit);

typedef struct material_unit_choice {
    int32_t address MEANING("Place the unit lies in: along its course, course, leaf into the wall, and the zone it was laid in, as the list of units states them")[4];
    int32_t drawn MEANING("Place whose draw it takes, stated alike: its own where the unit is kept and another where two change places")[4];
    uint32_t object MEANING("Object that draw was made for, by the instance the wall is. The object of the wall itself leaves a unit in its place its own draw");
    uint32_t lot WORD("Name of the lot it takes, 0 where the draw decides");
} material_unit_choice;

ROWS(material_unit_choice);

typedef enum __attribute__((enum_extensibility(closed))) material_unit_state : uint32_t {
    material_unit_state_set_out MEANING("As drawn, every side straight and every joint as wide as the row makes it"),
    material_unit_state_laid MEANING("As fired and placed, with shrinkage, tolerance and turn")
} material_unit_state;

typedef enum __attribute__((enum_extensibility(closed))) material_axis : uint32_t {
    material_axis_along MEANING("Units of a course"),
    material_axis_up MEANING("Courses, one above another"),
    material_axis_through MEANING("Leaves of the wall, from its face inward")
} material_axis;

typedef enum __attribute__((enum_extensibility(closed))) material_row_cut : uint32_t {
    material_row_cut_last MEANING("At its last end, the row set out from its first"),
    material_row_cut_middle MEANING("In its middle, the row set out from both ends alike. The last end mirrors the first"),
    material_row_cut_first MEANING("At its first end, the row set out from its last"),
    material_row_cut_ends MEANING("Alike at both ends and never under half a unit, the row set out from its middle")
} material_row_cut;

typedef enum __attribute__((enum_extensibility(closed))) material_landing : uint32_t {
    material_landing_ends MEANING("Rows begin and end at the edges of the wall, with the quoins and closers of the bond"),
    material_landing_joint MEANING("The middle of a joint stands on the line, and the edges saw what crosses them"),
    material_landing_middle MEANING("The middle of a unit stands on the line, and the edges saw what crosses them")
} material_landing;

typedef struct SUBJECT(pattern) material_wall_end {
    uint32_t corner MEANING("Number of the corner where another wall meets this one, the same on both, so that a quoin is one brick on both faces. 0 where the wall stops");
    float angle PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Angle between the two walls, 0 for a square corner");
    uint32_t ending WORD("Name of the ending its rows take there, as squint, 0 for the units they lay first and last");
    uint32_t returns PARAMETER(
        parameter_unit_one, 0, 1, "1 to begin each course there as the next one of its height and kind: at both ends of the second of two walls that meet, at one end alone for reversed bond");
} material_wall_end;

typedef struct SUBJECT(pattern) material_wall_line {
    material_axis axis MEANING("Along the wall for a plumb line, up for a level one");
    float place PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Distance along the axis from the zero of the wall");
    material_landing landing MEANING("What stands here in the first course");
    material_row_cut cut MEANING("Where the stretch to the next line shares its loss");
    uint32_t shared PARAMETER(parameter_unit_one, 0, 64, "Fewest pieces to share the loss in alternate courses, 0 for as few as the narrowest piece allows");
    uint32_t returns PARAMETER(parameter_unit_one, 0, 1, "1 to return the bond at this end of a course");
    float least PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Shortest unit split by this line. Smaller tiles stay whole over a fold");
    uint32_t joint ENTRY("bond.joints", "Movement joint ending every course here, 0 to carry the bond across where the wall continues");
} material_wall_line;

ROWS(material_wall_line);

typedef struct SUBJECT(pattern) material_unit_object {
    material_wall_line_rows lines MEANING("Lines the wall is set out from, its first on each axis placing the pattern");
    float face PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Depth at the face of the wall, z into the wall");
    packed_float3 low PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Lower left corner of the wall at its face. An axis whose two corners are equal runs on");
    packed_float3 high PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Upper right corner at its back");
    uint32_t object MEANING("Number of the object it belongs to. A single row serves every object");
    material_unit_choice_rows choices MEANING("Units the object keeps or exchanges");
    material_set_corner_rows edges MEANING("Outline of its face and then each opening in it, as the corners of a unit and its holes. None for the whole box. Openings lie apart from each other. A "
                                           "wall can have several outlines, and where they overlap they are one face");
    material_zone_rows zones MEANING("Openings of this wall with an arch over them, and rings laid into it");
    material_wall_end left MEANING("What its rows meet at the left edge, where they end there");
    material_wall_end right;
    uint32_t shared PARAMETER(parameter_unit_one, 0, 64, "Fewest pieces a cut is shared over, as three alike in the middle of a pier, 0 for as few as its narrowest piece allows");
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto datum(const material_axis axis) const -> material_wall_line { return row_at(lines, row_named<&material_wall_line::axis>(lines, uint(axis)) + 1U); }
#endif
} material_unit_object;

ROWS(material_unit_object);

typedef struct material_unit_site {
    uint32_t object MEANING("Number of the object the units lie on");
    float stretch MEANING("Most the spacings may change by to close the tile");
    packed_float2 tile MEANING("Width and height the surface repeats after, 0 for a side that ends");
    uint32_t instance MEANING("Copy of the object, as in a bake");
    uint32_t fired MEANING("The layout has a kiln");
} material_unit_site;

typedef struct material_unit_seat {
    packed_float2 joint;
    packed_float2 origin;
    packed_float2 along;
    packed_float2 up;
    packed_float2 period;
    packed_float2 size;
    packed_float2 axis;
    uint32_t own MEANING("Number of sides before the line that trims it");
    uint32_t first MEANING("First point of the placed outline");
    float step MEANING("Longest chord of a wandering side");
} material_unit_seat;

typedef struct material_unit_search {
    packed_float3 low MEANING("Corner of the region on the wall");
    packed_float2 cell MEANING("Sides of a square that is searched at once");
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
    uint32_t placed MEANING("Corners once placed, of the units within the capacity");
    uint32_t failure MEANING("Bit 0 marks counts, cuts or copies beyond the list limits. Bit 1 marks a reservation that exhausted its attempts");
} material_unit_totals;

typedef enum __attribute__((enum_extensibility(closed))) material_unit_listing : uint32_t {
    material_unit_listing_whole MEANING("Every unit can be listed"),
    material_unit_listing_undivided MEANING("The stage lays one undivided piece"),
    material_unit_listing_loose MEANING("Every unit can be listed, the edges of the wall, the lines of its zones and those its setts end at still to be cut into them")
} material_unit_listing;

typedef struct material_unit_measure {
    material_unit_listing listing;
    packed_float3 square MEANING("Sides of the squares the list is searched in");
    packed_float3 largest MEANING("Longest sides of a unit");
    packed_float3 low MEANING("Corner of what the layout fills on the wall, minus infinity where it runs on");
    packed_float3 high;
    packed_float2 repeat MEANING("Width and height after which the units come round again, 0 on a side where they do not");
    float widest MEANING("Widest joint the units may stand apart by");
} material_unit_measure;

static_assert(
    sizeof(material_unit_search) == 44U && sizeof(material_unit_totals) == 16U && sizeof(material_unit_measure) == 64U && sizeof(material_unit_site) == 24U && sizeof(material_unit_seat) == 68U);
static_assert(sizeof(material_set_corner) == 16U && alignof(material_set_corner) == 4U && sizeof(material_unit_choice) == 40U);
static_assert(sizeof(material_set_unit) == 128U && alignof(material_set_unit) == 4U && __builtin_offsetof(material_set_unit, address) == 52U);
static_assert(sizeof(material_wall_line) == 32U && sizeof(material_wall_end) == 16U && sizeof(material_unit_object) == 136U && alignof(material_unit_object) == 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __cplusplus
static inline auto material_segment_area(const float chord_squared, const float bulge) -> float {
    const auto curved = [&] {
        const float turn = 4.0F * SCALAR(atan)(bulge);
        const float radius = (1.0F + bulge * bulge) / (4.0F * bulge);
        return 0.5F * chord_squared * radius * radius * (turn - PRECISE(sin)(turn));
    };
    return SCALAR(fabs)(bulge) > material_flat_bulge ? curved() : chord_squared * bulge / 3.0F;
}
#endif

#ifndef __METAL_VERSION__
#pragma clang assume_nonnull begin

#pragma clang unsafe_buffer_usage begin

MEANING("Number a name in UTF-8 stands for, as that of a kind, a lot, a joint, a zone or an ending, never 0") static inline uint32_t material_word_number(const char* const name, const size_t size) {
    const uint8_t* const bytes = STATIC_CAST(const uint8_t*, STATIC_CAST(const void*, name));
    uint32_t held = 0U;
    for (size_t at = 0U; at < size; at++) {
        held = STATIC_CAST(uint32_t, STATIC_CAST(uint64_t, held) * 31U + bytes[at] & 0xFFFFFFFFU);
    }
    return held != 0U ? held : 1U;
}

#pragma clang unsafe_buffer_usage end

#pragma clang assume_nonnull end
#endif
