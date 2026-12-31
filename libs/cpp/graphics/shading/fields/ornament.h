#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

#include "field.h"
#include "symmetry.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"

#include "noise.h"
#include "repeats.h"
#include "shapes.h"
#else
#include <stddef.h>
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t {
    shading_ornament_most_cords = 8U,
    shading_ornament_no_piece MEANING("Number no piece has. A design makes fewer bands and pieces than this") = 65535U,
    shading_ornament_farthest_stray MEANING("Standard deviations past which no piece strays") = 2U
};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [DESIGN]

typedef enum __attribute__((enum_extensibility(closed))) shading_ornament_form : uint32_t {
    shading_ornament_form_sides MEANING("Bands run along the sides of the tiles, as in grids, bricks and lattice windows"),
    shading_ornament_form_contact MEANING("Straps leave the middle of each side at the contact angle, as in girih"),
    shading_ornament_form_joins MEANING("Bands join the sides of a tile, as in plaits, knots and Truchet tiles"),
    shading_ornament_form_drawn MEANING("Bands are listed one by one, straight or bent. Without a list a dot as wide as the strap stands in the middle of each tile"),
    shading_ornament_form_midpoints MEANING("Join the midpoints of each triangle and repeat in its three corners. Each choice gives the kind of the middle triangle at one depth, largest first. The "
                                            "last corners keep the original kind")
} shading_ornament_form;

typedef enum __attribute__((enum_extensibility(closed))) shading_ornament_choosing : uint32_t {
    shading_ornament_choosing_listed MEANING("A drawing of the panel states the choice of each tile, row by row from the lowest"),
    shading_ornament_choosing_tile MEANING("Each tile draws its own"),
    shading_ornament_choosing_courses
    MEANING("Each row and each column draws one bit, so strands run straight through and keep their direction. Choices count the bit of the row, then twice that of the column")
} shading_ornament_choosing;

typedef enum __attribute__((enum_extensibility(closed))) shading_ornament_panel : uint32_t {
    shading_ornament_panel_repeated MEANING("Comes round along both steps"),
    shading_ornament_panel_single MEANING("Stands once, as a frame or a letter"),
    shading_ornament_panel_round
    MEANING("Closes a circle about the origin, as in a dome or a rose window. Its columns go round, and each row up lies nearer the middle, all its shapes and angles kept and all its lengths smaller")
} shading_ornament_panel;

typedef struct SUBJECT(pattern) shading_ornament_corner {
    packed_float2 place PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Corner of a tile, in lengths of its side, counterclockwise with y up");
} shading_ornament_corner;

typedef struct SUBJECT(pattern) shading_ornament_tile {
    uint32_t corners MEANING("Corners it takes in turn from the list. 0 for the tile that closes the middle of a round panel, with a side for each side its last row leaves open");
    uint32_t count MEANING("Tiles alike that follow each other in the list, 0 for one");
    uint32_t kind MEANING("Entry of the colors, and of a layout's kinds");
    uint32_t skip PARAMETER(parameter_unit_one, 0, 64, "Sides a strap passes before it turns back. 0 and 1 meet the strap of the next side, 2 and up cross others first");
} shading_ornament_tile;

typedef struct SUBJECT(pattern) shading_ornament_join {
    uint32_t from MEANING("Side it enters, counted over the list of corners. A side is named for the corner it leaves");
    uint32_t to MEANING("Side it leaves");
    uint32_t choice MEANING("Choice of the tile it belongs to");
    float bulge PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Bend of the band: tangent of a quarter of its arc, above 0 to the right of its way");
    float level PARAMETER(parameter_unit_one, -1.0F, 1.0F, "1 to pass over every other of its tile, -1 to pass under, 0 for over and under in turn");
} shading_ornament_join;

typedef struct SUBJECT(pattern) shading_ornament_arc {
    packed_float2 from PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Where the band begins, in lengths of a side");
    packed_float2 to PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Where it ends");
    float bulge PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Bend of the band: tangent of a quarter of its arc, above 0 to the right of its way");
    packed_float2 widths PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Width at both ends, over that of the strap. 0 at both for the strap's own");
} shading_ornament_arc;

typedef struct shading_ornament_choice {
    uint32_t choice MEANING("Choice of joins for this tile, counted from 1. A zero leaves the tile out");
} shading_ornament_choice;

ROWS(shading_ornament_corner);
ROWS(shading_ornament_tile);
ROWS(shading_ornament_join);
ROWS(shading_ornament_arc);
ROWS(shading_ornament_choice);

typedef struct SUBJECT(pattern) shading_ornament_courses {
    float length PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Length of a tile over the height of its row, 0 for listed tiles") USUAL(1.0F, 4.0F);
    float offset PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share of its length a shifted row starts earlier by");
    uint32_t offset_every PARAMETER(parameter_unit_one, 0, 16, "Rows from one shifted row to the next, 0 for none");
    float squash PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Length of a tile in a squashed row over that in the others, met within a half percent") USUAL(0.5F, 2.0F);
    uint32_t squash_every PARAMETER(parameter_unit_one, 0, 16, "Rows from one squashed row to the next, 0 for none");
    uint32_t alternating PARAMETER(parameter_unit_one, 0, 1, "1 to give neighbors two kinds, as in a checker");
} shading_ornament_courses;

typedef struct SUBJECT(pattern) shading_ornament_design {
    shading_ornament_corner_rows corners;
    shading_ornament_tile_rows tiles;
    shading_ornament_join_rows joins;
    shading_ornament_arc_rows arcs;
    shading_ornament_choice_rows choices MEANING("Drawing of the panel, for listed choices: 0 leaves a tile out, and a strap turns back at its side. 1 and up take the choice of joins one lower, or "
                                                 "raise the kind of a tile by one less. For midpoints, kinds by depth instead");
    shading_symmetry symmetry MEANING("Turns and mirrors that make one repeat out of what is listed");
    packed_float2 along PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "First step after which it repeats, 0 for a single figure");
    packed_float2 up PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Second step, 0 for a single figure or a border");
    packed_float2 give PARAMETER(parameter_unit_one,
        0.0F,
        INFINITY,
        "Most the contact angle, in radians, and the half width of a strap depart from the look's own where a field drives them. The angle stops where straps would cross others than they do at rest");
    shading_ornament_form form;
    shading_ornament_choosing choosing;
    uint32_t columns MEANING("Tiles in a row of the panel, 0 for one");
    uint32_t rows MEANING("Rows of a panel that no drawing states, 0 for one");
    uint32_t second MEANING("First choice of a second group, which the look takes at a share of its own. 0 for one group");
    shading_ornament_panel panel;
    float split PARAMETER(parameter_unit_one, -0.5F, 0.5F, "Distance from the middle of a side at which a strap meets it, over the side. Two straps then meet each side at two points. 0 for one");
    uint32_t merged PARAMETER(parameter_unit_one, 0, 1, "1 to leave out the line between two tiles of one kind, so that squares of a drawing run together into letters");
    shading_ornament_courses courses MEANING("Rows of oblongs in place of listed tiles and of both steps");
} shading_ornament_design;

// --- [BORDERS]

typedef enum __attribute__((enum_extensibility(closed))) shading_border_corner : uint32_t {
    shading_border_corner_mitered MEANING("Both runs reach the diagonal and meet there as mirror images"),
    shading_border_corner_squared MEANING("Runs stop at a square with a piece of its own"),
    shading_border_corner_round MEANING("One run bends around every corner"),
    shading_border_corner_butted MEANING("One run goes round all sides, each beginning in its own corner and ending against the next, so that script reads on")
} shading_border_corner;

typedef struct SUBJECT(pattern) shading_border {
    packed_float2 half_extent PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Half the width and height of the outer edge. An outline with equal sides takes the first, from the middle to a side")
        SUBJECT(pattern);
    float width PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Breadth of the border, inward from its outer edge, 0 for none") SUBJECT(pattern);
    float radius PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Radius of the outer edge at a round corner") SUBJECT(pattern);
    uint32_t sides PARAMETER(parameter_unit_one, 0, 64, "Sides of the outline: 4 for a rectangle, 3 or 5 and up for equal sides, fewer for a ring") SUBJECT(pattern);
    shading_border_corner corner SUBJECT(pattern);
#ifdef __METAL_VERSION__
    auto operator()(Dual_vector<2, 2> at, float period) const -> struct Border_place;
#endif
} shading_border;

// --- [LOOK]

typedef struct SUBJECT(pattern) shading_ornament_strap {
    float contact PARAMETER(parameter_unit_radian, 0.08F, 1.5F, "Angle at which a strap meets the side of a tile") USUAL(0.5F, 1.35F) SUBJECT(pattern);
    float width PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of a strap over the side of a tile") USUAL(0.03F, 0.25F) SUBJECT(form);
    float swell PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Width a strap gains farthest from a crossing, over its own. The gap stays") USUAL(0.0F, 1.0F) SUBJECT(form);
    float inner PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius of the inner edge where a strap turns, over the side of a tile. 0 for a sharp one") USUAL(0.0F, 0.3F) SUBJECT(form);
    float outer PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius of the outer edge there. 0 runs it to a point") USUAL(0.0F, 0.3F) SUBJECT(form);
    float gap PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Cut beside a strap that passes over, over the side of a tile") USUAL(0.0F, 0.06F) SUBJECT(form);
    float weave PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the strap beneath is cut, 0 where all lie in one plane") SUBJECT(form);
    float dip PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth a strap sinks where it passes under, over its rise") SUBJECT(relief);
    float crown PARAMETER(parameter_unit_one, 0.1F, 64.0F, "Exponent of its section: 1 a ridge, 2 round, more flatter") USUAL(1.0F, 8.0F) SUBJECT(relief);
    float rim PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of half its width over which it falls to its edge") SUBJECT(relief);
    float inlay PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the width a line along its middle takes") SUBJECT(form);
    uint32_t cords PARAMETER(parameter_unit_one, 0, shading_ornament_most_cords, "Rolls side by side across one strap, 0 for one") SUBJECT(form);
    uint32_t beads PARAMETER(parameter_unit_one, 0, 255, "Beads from one joint of a strap to the next") SUBJECT(pattern);
    float phase PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Way the beads have traveled, in beads") USUAL(0.0F, 1.0F) SUBJECT(motion);
    float contrast PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of the beads") SUBJECT(relief);
    float wander PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Standard deviation of an edge from its line, over the side of a tile") USUAL(0.0F, 0.02F) SUBJECT(variation);
    float wander_reach PARAMETER(parameter_unit_one, 0.001F, 10.0F, "Longest distance between those departures, over the side of a tile") USUAL(0.1F, 1.0F) SUBJECT(variation);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Departure each halving of that distance keeps") SUBJECT(variation);
    float stray PARAMETER(parameter_unit_one,
        0.0F,
        0.2F,
        "Standard deviation of a piece from its place along each axis, over the side of a tile, as in cut tile. The strap beside it widens on one side and narrows on the other") USUAL(0.0F, 0.02F)
        SUBJECT(variation);
    float second PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tiles that take a choice of the second group, as crossings among bends") SUBJECT(variation);
    uint32_t seed SEED("Draw of the hand and of the choices of tiles");
} shading_ornament_strap;

// --- [ROWS]

typedef enum __attribute__((enum_extensibility(closed))) shading_ornament_joint : uint32_t {
    shading_ornament_joint_straight MEANING("The strand runs on"),
    shading_ornament_joint_mitered MEANING("The strand turns, both bands ending at the line that halves the angle"),
    shading_ornament_joint_round MEANING("The strand ends, or more than two bands meet")
} shading_ornament_joint;

typedef struct shading_ornament_end {
    packed_float2 middle MEANING("Halfway between the two points of contact it slides between, or the end itself where it slides nowhere");
    packed_float2 inward MEANING("Direction that halves the angle between the two sides it joins, or along which its joint is mitered");
    packed_float2 side MEANING("Direction of the side its strap leaves, with inward as the first axis");
    float across MEANING("Half the way from the first point of contact to the second, to the left of inward");
    float along MEANING("The same, along inward");
    float level MEANING("1 where the band passes over, -1 where it passes under, 0 where nothing crosses");
    float width MEANING("Width over that of the strap");
    float freedom MEANING("Way to the nearest crossing, over the longest in the pattern");
    float passed MEANING("Joints passed on the strand");
    shading_ornament_joint joint;
} shading_ornament_end;

typedef struct shading_ornament_band {
    shading_ornament_end from;
    shading_ornament_end to;
    float bulge;
    uint32_t strand;
    uint32_t choice MEANING("Choice of the tile it belongs to");
    uint32_t left MEANING("Piece on its left in 16 bits, then the steps to its repeat along and up in 8 bits each");
    uint32_t right;
} shading_ornament_band;

typedef struct shading_ornament_piece {
    packed_float2 middle;
    float area MEANING("Below 0 for ground that runs on from repeat to repeat, which is one piece without a middle");
    uint32_t kind MEANING("Kind of its tile where bands run along sides. Elsewhere pieces of one shape share it, counted from the largest");
} shading_ornament_piece;

typedef struct shading_ornament_bucket {
    uint32_t first;
    uint32_t count;
} shading_ornament_bucket;

typedef struct shading_ornament_rows {
    packed_float2 along;
    packed_float2 up;
    packed_float2 low MEANING("Corner of the area the buckets after this record share, in steps");
    packed_float2 span MEANING("Size of that area, in steps");
    uint32_t open MEANING("1 where it repeats along no first step, 2 along no second, 3 along neither");
    uint32_t side MEANING("Buckets on a side of that area");
    uint32_t entries MEANING("Bytes from here to the bands each bucket names: a band in 16 bits, then the steps to its repeat along and up in 8 bits each");
    uint32_t bands;
    uint32_t pieces;
    uint32_t choices;
    uint32_t second;
    shading_ornament_choosing choosing;
    packed_float2 contact MEANING("Least and most contact angle at which its straps cross as they do here");
    float length MEANING("Length of band in a unit of area, each weighed by its width");
    float freed MEANING("The same, weighed by how far it lies from a crossing too");
    float overlap MEANING("Area the bands share where they meet, less what round ends add, for straps of width 1 in a unit of area");
    float crossings MEANING("Part of it where one passes over another");
    packed_float2 kinds MEANING("Mean of the kinds of its pieces by area, and of their squares");
    float farthest MEANING("Half the width at which straps have closed every piece, past which none grows. Infinite for a border or a single figure, whose straps have open ground beside them");
    float radius MEANING("Distance from the middle of a round panel at which its lengths are as stated, 0 for any other. They fall with that distance");
    float least MEANING("Distance from the middle within which they fall no further");
} shading_ornament_rows;

ROWS(shading_ornament_rows);

static_assert(sizeof(shading_border) == 24U && alignof(shading_border) == 4U);
static_assert(sizeof(shading_ornament_design) == 184U && alignof(shading_ornament_design) == 8U && __builtin_offsetof(shading_ornament_design, symmetry) == 80U);
static_assert(sizeof(shading_ornament_courses) == 24U && __builtin_offsetof(shading_ornament_design, courses) == 160U);
static_assert(sizeof(shading_ornament_strap) == 84U && alignof(shading_ornament_strap) == 4U);
static_assert(sizeof(shading_ornament_end) == 52U && sizeof(shading_ornament_band) == 124U && alignof(shading_ornament_band) == 4U);
static_assert(sizeof(shading_ornament_piece) == 16U && sizeof(shading_ornament_bucket) == 8U);
static_assert(sizeof(shading_ornament_rows) == 108U && alignof(shading_ornament_rows) == 4U);

// --- [FIELD]

typedef enum __attribute__((enum_extensibility(closed))) shading_ornament_reading : uint32_t {
    shading_ornament_reading_strap MEANING("Share a strap covers, its height from 0 to 1, the share its inlay covers, and the way along it in joints"),
    shading_ornament_reading_piece
    MEANING("Distance to the edge of the strap around the piece, below 0 on the strap and beside a border, then the kind of the piece, a draw of its own from 0 to 1, and "
            "1 where the strap passes over. Seen from afar each gives its mean and spread"),
    shading_ornament_reading_address
    MEANING("Stable element number, piece index in the repeat, kind, then strap coverage. The first three stay discrete at a boundary. Use the index as a picture layer or a palette column")
} shading_ornament_reading;

typedef struct SUBJECT(pattern) field_ornament {
    shading_ornament_design design;
    shading_ornament_rows_rows made SUPPLIED("Bands and pieces worked out from the design");
    shading_ornament_strap strap;
    field_placement place SUBJECT(pattern);
    float size PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Length of the side of a tile, in the lengths of its basis") SUBJECT(pattern) PER_PIECE;
    shading_ornament_reading reading;
    shading_border border MEANING("Outline the design runs along, standing in the middle of its width with whole repeats from corner to corner. A width of 0 spreads it over the plane");
    float dome PARAMETER(parameter_unit_drawing,
        0.0F,
        INFINITY,
        "Radius of a dome or ball about the origin that the design lies on, its middle where the third axis leaves it. Angles stay, and lengths fall to half toward the rim. 0 for a plane")
        SUBJECT(pattern);
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;

private:
    static auto answered(const field_ornament& ornament, const Dual_vector<2, 2>& at, float2 period, const device void* block) -> Field_sample;
#endif
} field_ornament;

static_assert(sizeof(field_ornament) == 352U && alignof(field_ornament) == 8U && __builtin_offsetof(field_ornament, strap) == 200U && __builtin_offsetof(field_ornament, border) == 320U);

#ifndef __METAL_VERSION__

// --- [CELL]

typedef struct shading_ornament_cell_corner {
    packed_float2 place MEANING("Lengths of a side across and up");
    float bulge MEANING("Bulge of the side that leaves it, above 0 outward");
    uint32_t piece MEANING("Piece it belongs to, the corners of one following each other");
    uint32_t ring MEANING("Line of its piece it lies on: 0 for the outline, counterclockwise, 1 and up for the holes, clockwise");
    uint32_t kind MEANING("Kind of its piece");
} shading_ornament_cell_corner;

typedef struct shading_ornament_cell {
    shading_ornament_cell_corner* _Nullable corners;
    size_t count;
    packed_float2 along MEANING("First step after which the pieces repeat, in lengths of a side, 0 for none");
    packed_float2 up;
} shading_ornament_cell;

// --- [OUTCOMES]

typedef enum __attribute__((enum_extensibility(closed))) shading_ornament_reason : uint32_t {
    shading_ornament_reason_none,
    shading_ornament_reason_empty MEANING("The design lists nothing to draw"),
    shading_ornament_reason_corners MEANING("The tile takes corners past the end of the list, or one or two"),
    shading_ornament_reason_open MEANING("The side of the tile meets no other tile, and the design repeats across a plane"),
    shading_ornament_reason_contact MEANING("The straps of the side never meet at this contact angle"),
    shading_ornament_reason_join MEANING("The join names a side its tile does not have"),
    shading_ornament_reason_choice MEANING("The drawing names a choice no join belongs to, or its rows are not whole"),
    shading_ornament_reason_steps MEANING("The two steps lie on one line, or a round panel goes round in fewer than three columns"),
    shading_ornament_reason_size MEANING("The design makes more bands than one block names"),
    shading_ornament_reason_space MEANING("The lists handed in are too short"),
    shading_ornament_reason_memory
} shading_ornament_reason;

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Where an end lies at a contact angle, given as its cosine and sine. Straps that would run past each other meet between their points of contact") static inline packed_float2
shading_ornament_place(const shading_ornament_end end, const packed_float2 contact) {
    const float cosine = end.side.x * contact.x - end.side.y * contact.y;
    const float sine = end.side.x * contact.y + end.side.y * contact.x;
    const float level = end.across * cosine;
    const float ahead = end.across != 0.0F ? level / sine : 0.0F;
    const float beside = end.along != 0.0F ? end.along * level * end.across * sine / (level * level + end.along * end.along) : 0.0F;
    const packed_float2 place = {end.middle.x + ahead * end.inward.x - beside * end.inward.y, end.middle.y + ahead * end.inward.y + beside * end.inward.x};
    return place;
}

#ifndef __METAL_VERSION__
#pragma clang assume_nonnull begin

[[gnu::nothrow]] MEANING("Pieces of one repeat as outlines that share the middle lines of the straps, for a layout to part by joints. A null list asks for its length, which the count gives back")
field_made shading_ornament_cell_build(const shading_ornament_design* design, const shading_ornament_strap* strap, shading_ornament_cell* cell);

[[gnu::nothrow]] field_made field_ornament_made(const void* record, void* _Nullable block);

#pragma clang assume_nonnull end
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Border_place {
    Dual<2> along MEANING("Repeats clockwise along the run, whose top lies outward: from the nearest corner where each side has a run of its own, else from the first corner or the top of a ring");
    Dual<2> across MEANING("Share of the breadth, 0 at the outer edge and 1 at the inner");
    float mirrored MEANING("-1 on the half of a side whose figure is a mirror image, 1 elsewhere") = 1.0F;
    uint side MEANING("Side whose run it lies on, 0 where one run goes round");
    float count MEANING("Repeats after which that run comes round, 0 where each side has its own");
    bool corner MEANING("In the square of a corner, whose own place runs from 0 to 1 along both sides") = false;
};

struct Ornament_place {
    Dual_vector<2, 2> at MEANING("In sides of a tile, y up");
    Pattern_period period = {};
    float reversed MEANING("-1 to pass under where the design passes over, as in a mirror image of it") = 1.0F;
    int2 part MEANING("Repeats already taken out of the place, or the number of a copy, so that the pieces of each draw their own") = 0;
};

struct Ornament_sample {
    Dual<2> band MEANING("Share of the pixel a strap covers");
    Dual<2> height MEANING("0 at the ground, 1 at the crown of a strap that passes over");
    Dual<2> inlay MEANING("Share the line along the middle of a strap covers");
    Dual<2> edge MEANING("Distance to the nearest edge of a strap, below 0 inside it, in sides of a tile");
    Dual<2> kind MEANING("Kind of the piece the place lies in, or lies nearest to on a strap");
    Dual<2> draw MEANING("Draw of that piece from 0 to 1");
    Dual<2> over MEANING("1 where a strap passes above another");
    float across MEANING("Place across the strap on top, from -1 on its right to 1");
    float along MEANING("Way along it, in joints");
    float2 heading MEANING("Its direction, for brushing and grain");
    uint strand;
    float2 middle MEANING("Middle of that piece, on the tile");
    uint3 address;
};

struct Ornament {
    struct Readings {
        bool strap;
        bool piece;
        bool address;
    };

    const device uchar* block;
    shading_ornament_rows rows;

    static auto in(const device void* const block) -> Ornament {
        return {static_cast<const device uchar*>(block), block != nullptr ? *static_cast<const device shading_ornament_rows*>(block) : shading_ornament_rows{}};
    }

    [[gnu::always_inline]] auto operator()(const shading_ornament_strap& strap, const Ornament_place& place, const Readings need = {true, true, true}) const -> Ornament_sample {
        const bool2 open((rows.open & 1U) != 0U, (rows.open & 2U) != 0U);
        const metal::float2x2 cell(float2(rows.along), float2(rows.up));
        const Repeating_pattern pattern = repeating(shading_symmetry{.turns = 1U}, metal::float2x2(open.x ? float2(0.0F) : cell[0], open.y ? float2(0.0F) : cell[1]), place.period);
        const Pattern_copy laid = pattern.copy(pattern.stated(), int2(0));
        const Dual_vector<2, 2> own = laid.within(place.at);
        const float2 tiled = pattern.steps * metal::select(float2(0.0F), metal::rint(inverted(pattern.steps) * own.value()), open && !pattern.open);
        const Dual_vector<2, 2> drawn = own - tiled;
        const auto shares = inverted(cell) * drawn;
        const int2 site = int2(metal::select(metal::floor(shares.value()), float2(0.0F), open));
        const float2 moved = cell * float2(site);
        const auto within = (shares - (float2(site) + float2(rows.low))) * (float(rows.side) / float2(rows.span));
        const float2 bucket = metal::select(metal::clamp(within.value(), 0.0F, float(rows.side) - 0.5F), within.value(), open);
        const bool held = block != nullptr && metal::all(bucket >= 0.0F && bucket < float(rows.side));
        const float scale = rows.radius > 0.0F ? metal::max(metal::length(drawn.value()), rows.least) / rows.radius : 1.0F;
        const View view{scaled(strap, scale), scale, bearing(metal::clamp(strap.contact, rows.contact.x, rows.contact.y)), pixel(drawn), place.reversed};
        const auto wandered = [&] {
            const shading_octaves spectrum{.detail = 8.0F, .roughness = strap.raggedness, .lacunarity = 2.0F};
            return view.strap.wander * fbm(strap.seed, spectrum).repeating(place.period.length, strap.wander_reach)(placed(place.at.value(), pixel(place.at))).value;
        };
        const auto spanned = [&](const int axis) { return open[axis] ? outline_coverage(within[axis] - 0.5F * float(rows.side), float(rows.side)) : Dual<2>(1.0F); };
        const auto copied = [&](const int2 step, const shading_ornament_piece piece) {
            const bool closed = piece.area >= 0.0F;
            return Laid_piece{closed ? laid.placed(tiled + moved + cell * float2(step) + float2(piece.middle)) : float2(0.0F), closed ? pattern.lattice.wrapped(site + place.part + step) : int2(0)};
        };
        const Found found = fold(Steps<2U>(held ? strap.stray > 0.0F ? 2U : 1U : 0U), Found{}, [&](const uint index, const Found before) {
            const float2 shift = index > 0U && before.met.near_distance < INFINITY ? view.strap.stray * told_by(before.met, before.met.left, strap.seed, copied).strayed : float2(0.0F);
            return Found{walked(pattern, view, drawn.value() - moved - shift, site + place.part, uint2(bucket)), shift};
        });
        const Dual<2> area = need.strap || need.address ? (rows.radius > 0.0F ? shape_coverage(length(drawn) - 0.5F * rows.span.x) : spanned(0) * spanned(1)) : Dual<2>(1.0F);
        return seen(view, drawn - moved - found.shift, found.met, strap.wander > 0.0F ? wandered() : 0.0F, laid.axes, area, copied, need);
    }

private:
    struct Line {
        float2 from;
        float2 to;
        float bulge;
        float share MEANING("Share of its length passed beside the point, below 0 before its start");
        Outline_side side;

        static auto of(const device shading_ornament_band& band, const float2 contact, const float2 shift, const float2 point) -> Line {
            const float3 from(shift + float2(shading_ornament_place(band.from, contact)), band.bulge);
            const float2 to = shift + float2(shading_ornament_place(band.to, contact));
            const Outline_side side = outline_side(from, to, point, 0U);
            return {from.xy, to, band.bulge, curve_side_share(side, from, to, point), side};
        }

        auto heading() const -> float2 { return side.tangent(); }

        auto away(const bool last) const -> float2 {
            const float bend = last ? -bulge : bulge;
            return rotation(float2(1.0F - bend * bend, -2.0F * bend) / (1.0F + bend * bend)) * safe_normalize(last ? from - to : to - from);
        }
    };

    struct View {
        shading_ornament_strap strap MEANING("With its lengths as they are at the place");
        float scale MEANING("Those over the stated ones");
        float2 contact;
        float footprint;
        float reversed;
    };

    struct Entry {
        uint band;
        int2 step;
    };

    struct Layer {
        Entry entry{};
        float rank = -INFINITY;
        float level = 0.0F;

        auto present() const -> bool { return rank > -INFINITY; }
    };

    struct Met {
        Layer top;
        Layer under;
        Entry near;
        float near_distance = INFINITY;
        uint strand = 0U;
        bool left = false;
    };

    struct Found {
        Met met;
        float2 shift MEANING("Way the piece beside the place has strayed");
    };

    struct Laid {
        Dual<2> across MEANING("Distance to its middle line, positive on its left");
        Dual<2> edge MEANING("Distance to its edge, below 0 inside, turns rounded");
        Dual<2> along;
        float half_width;
        float level;
        float2 heading;
        uint strand;
    };

    struct Laid_piece {
        float2 middle;
        int2 address;
    };

    struct Told {
        float2 middle;
        float2 kind_and_draw;
        uint2 address;
        float2 strayed MEANING("Way it lies from its place, in standard deviations. Ground that runs on stays");
    };

    template <typename Row>
    auto row(const uint offset, const uint index) const -> const device Row& {
        return reinterpret_cast<const device Row*>(block + offset)[index];
    }

    auto line_at(const Entry entry, const View& view, const float2 point) const -> Line {
        return Line::of(row<shading_ornament_band>(rows.bands, entry.band), view.contact, metal::float2x2(float2(rows.along), float2(rows.up)) * float2(entry.step), point);
    }

    static auto scaled(const shading_ornament_strap& strap, const float scale) -> shading_ornament_strap {
        return with<&shading_ornament_strap::width,
            &shading_ornament_strap::gap,
            &shading_ornament_strap::inner,
            &shading_ornament_strap::outer,
            &shading_ornament_strap::wander,
            &shading_ornament_strap::stray>(strap, strap.width * scale, strap.gap * scale, strap.inner * scale, strap.outer * scale, strap.wander * scale, strap.stray * scale);
    }

    static auto pixel(const Dual_vector<2, 2>& at) -> float {
        return metal::sqrt(metal::max(metal::length_squared(float2(at[0].slope.x, at[1].slope.x)), metal::length_squared(float2(at[0].slope.y, at[1].slope.y))));
    }

    static auto unpacked(const uint word) -> Entry { return {metal::extract_bits(word, 0U, 16U), int2(metal::extract_bits(int2(as_type<int>(word)) >> int2(0, 8), 16U, 8U))}; }

    template <typename Copied>
    auto told_by(const Met& met, const bool left, const uint seed, const Copied& copied) const -> Told {
        const device shading_ornament_band& band = row<shading_ornament_band>(rows.bands, met.near.band);
        const Entry side = unpacked(left ? band.left : band.right);
        const shading_ornament_piece piece =
            side.band != shading_ornament_no_piece ? shading_ornament_piece(row<shading_ornament_piece>(rows.pieces, side.band)) : shading_ornament_piece{.area = -1.0F};
        const Laid_piece own = copied(met.near.step + side.step, piece);
        const float4 draws = unit_draws(pcg(uint4(as_type<uint2>(own.address), side.band, seed)));
        const float farthest = float(shading_ornament_farthest_stray);
        const float2 strayed = metal::clamp(float2(normal_quantile(draws.y), normal_quantile(draws.z)), -farthest, farthest);
        const uint element = 1U + (pcg(uint4(as_type<uint2>(own.address), side.band, 0U)).x >> 8U);
        return {own.middle, float2(float(piece.kind), draws.x), side.band != shading_ornament_no_piece ? uint2(element, side.band) : uint2(0U), piece.area >= 0.0F ? strayed : float2(0.0F)};
    }

    auto chosen(const int2 address, const shading_ornament_strap& strap) const -> uint {
        const float4 draw = unit_draws(pcg(uint4(as_type<uint2>(address), strap.seed, 1U)));
        const bool second = rows.second > 0U && draw.x < strap.second;
        const uint first = second ? rows.second : 0U;
        const uint count = (second || rows.second == 0U ? rows.choices : rows.second) - first;
        const auto coursed = [&] {
            const auto bit = [&](const int line, const uint stream) { return pcg(uint3(as_type<uint>(line), strap.seed, stream)).x >> 31U; };
            return bit(address.y, 2U) + 2U * bit(address.x, 3U) + 4U * metal::min(uint(draw.y * float(count / 4U)), metal::max(count / 4U, 1U) - 1U);
        };
        return first + (rows.choosing == shading_ornament_choosing_courses ? coursed() : metal::min(uint(draw.y * float(count)), count - 1U));
    }

    auto half_width_at(const device shading_ornament_band& band, const shading_ornament_strap& strap, const float share) const -> float {
        const float at = metal::saturate(share);
        const float swollen = 1.0F + strap.swell * metal::smoothstep(0.0F, 1.0F, metal::mix(band.from.freedom, band.to.freedom, at));
        return metal::min(0.5F * strap.width * metal::mix(band.from.width, band.to.width, at) * swollen, rows.farthest);
    }

    static auto level_at(const device shading_ornament_band& band, const View& view, const float share) -> float {
        const float2 ends = metal::asin(metal::clamp(float2(band.from.level, band.to.level), -1.0F, 1.0F));
        return view.reversed * metal::sin(metal::mix(ends.x, ends.y, metal::saturate(share)));
    }

    static auto beyond(const device shading_ornament_band& band, const float share) -> bool {
        return (share < 0.0F && band.from.joint == shading_ornament_joint_round) || (share > 1.0F && band.to.joint == shading_ornament_joint_round);
    }

    auto walked(const Repeating_pattern& pattern, const View& view, const float2 point, const int2 site, const uint2 place) const -> Met {
        constexpr float overlap = 0x1p-14F;
        constexpr float nearness = 0.125F;
        const shading_ornament_strap& strap = view.strap;
        const shading_ornament_bucket named = row<shading_ornament_bucket>(sizeof(shading_ornament_rows), place.y * rows.side + place.x);
        const auto visited = [&](const uint index, const Met held) {
            const Entry entry = unpacked(row<uint>(rows.entries, named.first + index));
            const device shading_ornament_band& band = row<shading_ornament_band>(rows.bands, entry.band);
            const auto measured = [&]() {
                const Line line = line_at(entry, view, point);
                const auto owned = [&](const shading_ornament_end end, const bool last) {
                    const float2 inward(end.inward);
                    const float2 joint = last ? line.to : line.from;
                    const float margin = end.joint == shading_ornament_joint_mitered ? wedge(inward, point - joint) * wedge(inward, line.away(last)) : last ? 1.0F - line.share : line.share;
                    return end.joint == shading_ornament_joint_round || margin >= -overlap;
                };
                const bool own = owned(band.from, false) && owned(band.to, true);
                const float reach = line.share < 0.0F ? metal::distance(point, line.from) : line.share > 1.0F ? metal::distance(point, line.to) : metal::abs(line.side.level);
                const float distance = beyond(band, line.share) ? reach : metal::abs(line.side.level);
                const float near = own ? reach : metal::fma(reach, 1.0F + 1e-5F, 1e-6F);
                const float level = level_at(band, view, line.share);
                const float rank = level - nearness * distance;
                const bool hit = own && distance < half_width_at(band, strap, line.share) + strap.gap + strap.inner + 4.0F * strap.wander + view.footprint;
                const bool joined = held.top.present() && band.strand == held.strand && metal::abs(level - held.top.level) < 0.3F;
                const bool over = hit && rank > held.top.rank;
                const bool under = hit && !over && !joined && rank > held.under.rank;
                const bool nearer = near < held.near_distance;
                const Layer reached{entry, rank, level};
                return Met{
                    over ? reached : held.top,
                    over && !joined ? held.top
                    : under         ? reached
                                    : held.under,
                    nearer ? entry : held.near,
                    nearer ? near : held.near_distance,
                    over ? band.strand : held.strand,
                    nearer ? line.side.level < 0.0F : held.left
                };
            };
            return rows.choices <= 1U || chosen(pattern.lattice.wrapped(site + entry.step), strap) == band.choice ? measured() : held;
        };
        return fold(Steps<shading_ornament_no_piece>(named.count), Met{}, visited);
    }

    [[gnu::always_inline]] auto laid_at(const Entry entry, const View& view, const Dual_vector<2, 2>& at, const float shift) const -> Laid {
        constexpr float sharpest = 0x1p-6F;
        const shading_ornament_strap& strap = view.strap;
        const device shading_ornament_band& band = row<shading_ornament_band>(rows.bands, entry.band);
        const float2 point = at.value();
        const Line line = line_at(entry, view, point);
        const float len = curve_side_length(line.to - line.from, line.bulge);
        const float half_width = half_width_at(band, strap, line.share) + shift;
        const Dual<2> across = len > 0.0F ? -line.side.measured(at) : Dual<2>();
        const auto turned = [&](const Dual_vector<2, 2>& held, const shading_ornament_end end, const bool last) -> Dual_vector<2, 2> {
            const auto rounded = [&]() -> Dual_vector<2, 2> {
                const float2 joint = last ? line.to : line.from;
                const float2 away = line.away(last);
                const float2 inward(end.inward);
                const float2 into = metal::dot(away, inward) < 0.0F ? -inward : inward;
                const float turn = wedge(away, into);
                const float slope = metal::max(metal::abs(turn), sharpest);
                const float most = len * slope / metal::max(metal::dot(away, into), sharpest);
                const float inner = metal::min(strap.inner, metal::max(most - half_width, 0.0F));
                const float outer = metal::min(strap.outer, most + half_width);
                const bool left = (turn > 0.0F) != last;
                const auto arced = [&](const Dual<2> edge, const float inset, const float radius, const float side) {
                    const float2 center = joint + into * (inset / slope);
                    return radius > 0.0F && metal::dot(point - center, away) < 0.0F ? (length(at - center) - radius) * side : edge;
                };
                const Dual<2> inside = arced(left ? held[0] : held[1], half_width + inner, inner, -1.0F);
                const Dual<2> outside = arced(left ? held[1] : held[0], outer - half_width, outer, 1.0F);
                return {{{left ? inside : outside, left ? outside : inside}}};
            };
            return end.joint == shading_ornament_joint_mitered && strap.inner + strap.outer > 0.0F ? rounded() : held;
        };
        const Dual_vector<2, 2> both = turned(turned({{{across - half_width, -across - half_width}}}, band.from, false), band.to, true);
        const float pace = safe_div(band.to.passed - band.from.passed, len);
        return {
            across,
            beyond(band, line.share) ? length(at - (line.share < 0.0F ? line.from : line.to)) - half_width : max(both[0], both[1]),
            composed<2>(Dual<2>(metal::mix(band.from.passed, band.to.passed, line.share), line.heading() * pace), at),
            half_width,
            level_at(band, view, line.share),
            line.heading(),
            band.strand
        };
    }

    static auto section_mean(const shading_ornament_strap& strap) -> float { return 1.0F - strap.rim / (strap.crown + 1.0F); }

    static auto raised(const Laid& strand, const View& view) -> Dual<2> {
        const shading_ornament_strap& strap = view.strap;
        const float inverse = safe_div(1.0F, strand.half_width);
        const auto rolled = [&] {
            const Dual<2> turns = (strand.across * inverse + 1.0F) * (0.5F * float(strap.cords));
            return abs((turns - (metal::floor(turns.value) + 0.5F)) * 2.0F);
        };
        const Dual<2> place = saturate(strap.cords > 1U ? rolled() : strand.edge * inverse + 1.0F);
        const Dual<2> fallen = max((place - (1.0F - strap.rim)) * safe_div(1.0F, strap.rim, 1.0F), 0.0F);
        const float lifted = 1.0F - strap.dip * (0.5F - 0.5F * strand.level);
        const float told = strap.cords > 1U ? 1.0F - metal::smoothstep(0.25F, 0.5F, 0.5F * float(strap.cords) * inverse * view.footprint) : 1.0F;
        const Dual<2> section = mix(Dual<2>(section_mean(strap)), 1.0F - powr(fallen, strap.crown), told) * lifted;
        const auto beaded = [&] {
            const Dual<2> turns = strand.along * float(strap.beads);
            return 1.0F - strap.contrast * (0.5F - 0.5F * sinc(metal::length(turns.slope)) * cospi(2.0F * (turns - strap.phase)));
        };
        return strap.beads > 0U && strap.contrast > 0.0F ? section * beaded() : section;
    }

    template <typename Copied>
    [[gnu::always_inline]] auto seen(
        const View& view, const Dual_vector<2, 2>& at, const Met& met, const float shift, const metal::float2x2 axes, const Dual<2> area, const Copied& copied, const Readings need) const
        -> Ornament_sample {
        const shading_ornament_strap& strap = view.strap;
        const float spacing = safe_div(view.scale, rows.length);
        const float resolved = 1.0F - metal::smoothstep(1.0F, 2.0F, safe_div(view.footprint, spacing));
        const float stated = strap.width / view.scale;
        const float crossing = metal::saturate(stated * stated * rows.crossings);
        const float inked = metal::fdim(rows.length + strap.swell * rows.freed, 2.0F * strap.gap / view.scale * strap.weave * rows.crossings);
        const float widest = rows.overlap > 0.0F ? metal::min(stated, 0.5F * inked / rows.overlap) : stated;
        const float mean = metal::saturate(widest * (inked - widest * rows.overlap));
        const bool band = need.strap || need.address;
        const bool topped = met.top.present();
        const bool crossed = met.under.present();
        const float apart = topped && crossed ? metal::saturate(met.top.level - met.under.level) : 0.0F;
        const Laid top = band && topped ? laid_at(met.top.entry, view, at, shift) : Laid{};
        const Laid under = band && crossed ? laid_at(met.under.entry, view, at, shift) : Laid{};
        const auto filled = [&](const Dual<2> edge, const float width) __attribute__((always_inline)) { return shape_coverage(edge) - shape_coverage(edge + width); };
        const auto lined = [&](const Laid& strand) __attribute__((always_inline)) { return filled(abs(strand.across) - strand.half_width * strap.inlay, 2.0F * strand.half_width * strap.inlay); };
        const Dual<2> upper = band && topped ? filled(top.edge, 2.0F * top.half_width) : Dual<2>();
        const Dual<2> cut = band && crossed ? filled(top.edge - strap.gap, 2.0F * (top.half_width + strap.gap)) * (strap.weave * apart) : Dual<2>();
        const Dual<2> lower = band && crossed ? filled(under.edge, 2.0F * under.half_width) * (1.0F - cut) * (1.0F - upper) : Dual<2>();
        const Dual<2> height = need.strap ? (topped ? upper * raised(top, view) : Dual<2>()) + (crossed ? lower * raised(under, view) : Dual<2>()) : Dual<2>();
        const Dual<2> inlay = need.strap && strap.inlay > 0.0F ? (topped ? lined(top) : Dual<2>()) + (crossed ? lined(under) * lower : Dual<2>()) : Dual<2>();
        const float level_mean = mean * section_mean(strap) * (1.0F - 0.5F * strap.dip) * (strap.beads > 0U ? 1.0F - 0.5F * strap.contrast : 1.0F);
        const bool reached = met.near_distance < INFINITY;
        const auto same = [](const Entry a, const Entry b) { return a.band == b.band && metal::all(a.step == b.step); };
        const Laid beside = !need.piece || !reached                              ? Laid{}
                            : band && topped && same(met.near, met.top.entry)    ? top
                            : band && crossed && same(met.near, met.under.entry) ? under
                                                                                 : laid_at(met.near, view, at, shift);
        const Told here = reached && (need.address || need.piece) ? told_by(met, met.left, strap.seed, copied) : Told{};
        const Told beyond = need.piece && reached ? told_by(met, !met.left, strap.seed, copied) : Told{};
        const Dual<2> kept = need.piece && reached ? shape_coverage(-abs(beside.across)) : Dual<2>(1.0F);
        const auto afar = [&](const Dual<2> near, const float middle, const float spread) {
            const float drift = near.value - middle;
            return with<&Dual<2>::variance>(mix(Dual<2>(middle), near, resolved), metal::mix(spread, near.variance, resolved) + resolved * (1.0F - resolved) * drift * drift);
        };
        const auto told = [&](const int lane, const float middle, const float spread) {
            const float change = here.kind_and_draw[lane] - beyond.kind_and_draw[lane];
            return afar(beyond_slope(with<&Dual<2>::variance>(kept * change + beyond.kind_and_draw[lane], kept.value * (1.0F - kept.value) * change * change)), middle, spread);
        };
        return {
            .band = band ? mix(area * mean, upper + lower, resolved) : Dual<2>(),
            .height = need.strap ? mix(area * level_mean, height, resolved) : Dual<2>(),
            .inlay = need.strap ? mix(area * (mean * strap.inlay), inlay, resolved) : Dual<2>(),
            .edge = need.piece && reached ? afar(beside.edge, 0.25F * spacing * (1.0F - 2.0F * mean), spacing * spacing / 48.0F) : Dual<2>(INFINITY),
            .kind = need.piece ? told(0, rows.kinds.x, metal::fdim(rows.kinds.y, rows.kinds.x * rows.kinds.x)) : Dual<2>(),
            .draw = need.piece ? told(1, 0.5F, 1.0F / 12.0F) : Dual<2>(),
            .over = need.piece ? afar(Dual<2>(float(crossed && apart > 0.0F)), crossing, crossing * (1.0F - crossing)) : Dual<2>(),
            .across = topped ? top.across.value * safe_div(1.0F, top.half_width) : 0.0F,
            .along = top.along.value,
            .heading = safe_normalize(axes * top.heading),
            .strand = top.strand,
            .middle = here.middle,
            .address = uint3(here.address, uint(here.kind_and_draw.x))
        };
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto shading_border::operator()(const Dual_vector<2, 2> at, const float period) const -> Border_place {
    const float2 half_size(half_extent);
    const float2 place = at.value();
    const auto whole = [&](const float length) { return metal::max(Lattice_repeat::fitted(float2(length, 0.0F), float2(period)).count.x, 1.0F); };
    const auto ringed = [&] {
        const float count = whole(math_tau * (half_size.x - 0.5F * width));
        return Border_place{metal::any(place != 0.0F) ? turn(at[1], at[0]) * count : Dual<2>(0.0F), (half_size.x - length(at)) / width, 1.0F, 0U, count};
    };
    const auto sided = [&] {
        struct Side {
            Dual<2> depth;
            Dual<2> along MEANING("Way from its middle, clockwise");
            uint number;
        };

        const bool boxed = sides == 4U;
        const float angle = math_tau / float(sides);
        const float2 bend = bearing(angle);
        const float lean = bend.y / (1.0F + bend.x);
        const auto length_of = [&](const uint side) { return 2.0F * (boxed ? half_size[side & 1U] : half_size.x * lean); };
        const auto rectangular = [&] {
            const int lane = int(half_size.y - metal::abs(place.y) < half_size.x - metal::abs(place.x));
            const float outward = place[lane] < 0.0F ? -1.0F : 1.0F;
            return Side{half_size[lane] - at[lane] * outward, at[1 - lane] * (lane == 1 ? outward : -outward), uint(lane == 0) + 2U * uint(outward < 0.0F)};
        };
        const auto equal = [&] {
            const float number = metal::rint(metal::any(place != 0.0F) ? metal::precise::atan2(place.y, place.x) / angle : 0.0F);
            const float2 heading = bearing(number * angle);
            return Side{half_size.x - dot(at, heading), dot(at, float2(heading.y, -heading.x)), uint(int(sides) - int(number)) % sides};
        };
        const Side side = boxed ? rectangular() : equal();
        const auto mirrored_run = [&] {
            const bool squared = corner == shading_border_corner_squared;
            const float reach = width * lean;
            const float length = length_of(side.number);
            const float run = length - 2.0F * reach;
            const Dual<2> passed = 0.5F * length - abs(side.along);
            const float per = safe_div(1.0F, period);
            const float count = whole(squared ? run : length);
            const float base = squared ? 0.0F : reach * per;
            const float pace = run > 0.0F ? (count - 2.0F * base) / run : per;
            const bool near = passed.value < reach;
            const Dual<2> along = near ? passed * (squared ? 1.0F / reach : per) : (passed - reach) * pace + base;
            return Border_place{along, side.depth / width, side.along.value > 0.0F ? -1.0F : 1.0F, side.number, 0.0F, squared && near};
        };
        const auto one_run = [&] {
            const bool rounded = corner == shading_border_corner_round;
            const float reach = metal::clamp(radius, 0.0F, boxed ? metal::min(half_size.x, half_size.y) : half_size.x);
            const Dual<2> ahead = 0.5F * length_of(side.number) - side.along;
            const auto bent = [&] {
                const float straight = 0.5F * length_of(side.number) - reach * lean;
                const Dual<2> past = abs(side.along) - straight;
                const Dual<2> inner = reach - side.depth;
                const Dual<2> run = straight + turn(inner, past) * (math_tau * reach);
                return past.value > 0.0F ? Side{reach - length(inner, past), side.along.value < 0.0F ? -run : run, side.number} : side;
            };
            const auto butted = [&] {
                const uint next = (side.number + 1U) % sides;
                const Side beyond{ahead * bend.y + side.depth * bend.x, side.depth * bend.y - ahead * bend.x - 0.5F * length_of(next), next};
                return side.depth.value >= 0.0F && beyond.depth.value < width ? beyond : side;
            };
            const Side own = rounded ? bent() : butted();
            const float lost = rounded ? reach * (2.0F * lean - angle) : width * lean;
            const float pace = 0.5F * (length_of(0U) + length_of(1U)) - lost;
            const float count = whole(float(sides) * pace);
            const Dual<2> run = own.along + (float(own.number) * pace + 0.5F * (length_of(0U) - lost) + (rounded ? 0.0F : 0.5F * width / bend.y));
            return Border_place{run * safe_div(count, float(sides) * pace), own.depth / width, 1.0F, 0U, count};
        };
        return corner == shading_border_corner_mitered || corner == shading_border_corner_squared ? mirrored_run() : one_run();
    };
    return sides < 3U ? ringed() : sided();
}

[[gnu::noinline]] inline auto field_ornament::answered(const field_ornament& ornament, const Dual_vector<2, 2>& at, const float2 period, const device void* const block) -> Field_sample {
    constexpr float nowhere = 0x1p20F;
    const Ornament drawn = Ornament::in(block);
    const shading_ornament_rows rows = drawn.rows;
    const float inverse = safe_div(1.0F, ornament.size);
    const float step = metal::length(float2(rows.along));
    const bool framed = ornament.border.width > 0.0F;
    const Border_place run = framed ? ornament.border(at, step * ornament.size) : Border_place{};
    const Dual<2> beside = (0.5F - run.across) * ornament.border.width;
    const auto bordered = [&]() __attribute__((always_inline)) {
        const auto axes = rotation(float2(rows.along) / step);
        const float middle = metal::dot(axes[1], float2(rows.up)) * (rows.low.y + 0.5F * rows.span.y);
        const Dual_vector<2, 2> own{{{run.along * step, run.corner ? Dual<2>(nowhere) : beside * inverse + middle}}};
        const Pattern_period round(float2(metal::abs(rows.along.y) <= 0.0F ? run.count * step : 0.0F, 0.0F));
        return Ornament_place{axes * own, round, run.mirrored, int2(0, int(2U * run.side) + int(run.mirrored < 0.0F))};
    };
    const Ornament::Readings need{
        .strap = ornament.reading == shading_ornament_reading_strap, .piece = ornament.reading == shading_ornament_reading_piece, .address = ornament.reading == shading_ornament_reading_address
    };
    const Ornament_sample found = drawn(ornament.strap, framed ? bordered() : Ornament_place{at * inverse, Pattern_period(period * inverse)}, need);
    const Dual<2> kept = framed ? outline_coverage(beside, float(ornament.border.width)) : Dual<2>(1.0F);
    const Dual<2> edge = found.edge * ornament.size;
    switch (ornament.reading) {
    case shading_ornament_reading_strap:
        return {found.band * kept, found.height * kept, found.inlay * kept, Dual<2>(found.along)};
    case shading_ornament_reading_piece:
        return {framed ? min(edge, 0.5F * ornament.border.width - abs(beside)) : edge, found.kind, found.draw, found.over};
    case shading_ornament_reading_address: {
        const float3 address = float3(found.address) * float(kept.value > 0.0F);
        return {Dual<2>(address.x), Dual<2>(address.y), Dual<2>(address.z), found.band * kept};
    }
    }
}

template <typename Read>
[[gnu::always_inline]] inline auto field_ornament::operator()(const Field_site at, const Read read) const -> Field_sample {
    const Field_site laid = place(read.placed(at, place.basis));
    const Dual_vector<3, 2> offset = place_duals(laid);
    const Dual<2> scale = dome > 0.0F ? safe_div(Dual<2>(2.0F * dome), length(offset) + offset[2]) : Dual<2>(1.0F);
    const auto block = read.rows(made);
    return size > 0.0F && block != nullptr ? answered(*this, Dual_vector<2, 2>{{{offset[0] * scale, -offset[1] * scale}}}, dome > 0.0F ? float2(0.0F) : laid.period().xy, block)
                                           : Field_sample(float4(reading == shading_ornament_reading_piece ? INFINITY : 0.0F, 0.0F, 0.0F, 0.0F));
}

#endif
