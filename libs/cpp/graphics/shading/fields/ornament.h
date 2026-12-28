#pragma once

#include "field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "rows.h"
#include "symmetry.h"
#ifdef __METAL_VERSION__
#include "coverage.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "noise.h"
#include "repeats.h"
#else
#include <stddef.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { shading_ornament_most_bands = 65535U, shading_ornament_most_entries = 1024U, shading_ornament_most_cords = 8U, shading_ornament_no_piece = 65535U };

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [DESIGN]

typedef enum __attribute__((enum_extensibility(closed))) shading_ornament_form : uint32_t {
    shading_ornament_form_sides MEANING("Bands run along the sides of the tiles, as in grids, bricks and lattice windows"),
    shading_ornament_form_contact MEANING("Straps leave the middle of each side at the contact angle, as in girih"),
    shading_ornament_form_joins MEANING("Bands join the sides of a tile, as in plaits, knots and Truchet tiles"),
    shading_ornament_form_drawn MEANING("Bands are listed one by one, straight or bent")
} shading_ornament_form;

typedef enum __attribute__((enum_extensibility(closed))) shading_ornament_choosing : uint32_t {
    shading_ornament_choosing_listed MEANING("A drawing of the panel states the choice of each tile, row by row from the lowest"),
    shading_ornament_choosing_tile MEANING("Each tile draws its own"),
    shading_ornament_choosing_courses MEANING(
        "Each row and each column draws one bit, so strands run straight through and keep their direction. Choices count the bit of the row, then twice that of the column")
} shading_ornament_choosing;

typedef struct shading_ornament_corner {
    packed_float2 place PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Corner of a tile, in lengths of its side, counterclockwise with y up");
} shading_ornament_corner;

typedef struct shading_ornament_tile {
    uint32_t corners MEANING("Corners it takes in turn from the list");
    uint32_t kind MEANING("Entry of the colors, and of a layout's kinds");
    uint32_t skip PARAMETER(parameter_unit_one, 0, 64, "Sides a strap passes before it turns back. 0 and 1 meet the strap of the next side, 2 and up cross others first");
} shading_ornament_tile;

typedef struct shading_ornament_join {
    uint32_t from MEANING("Side it enters, counted over the list of corners. A side is named for the corner it leaves");
    uint32_t to MEANING("Side it leaves");
    uint32_t choice MEANING("Choice of the tile it belongs to");
    float bulge PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Bend of the band: tangent of a quarter of its arc, above 0 to the right of its way");
    float level PARAMETER(parameter_unit_one, -1.0F, 1.0F, "1 to pass over every other of its tile, -1 to pass under, 0 for over and under in turn");
} shading_ornament_join;

typedef struct shading_ornament_arc {
    packed_float2 from PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Where the band begins, in lengths of a side");
    packed_float2 to PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Where it ends");
    float bulge PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Bend of the band: tangent of a quarter of its arc, above 0 to the right of its way");
    packed_float2 widths PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Width at both ends, over that of the strap. 0 at both for the strap's own");
} shading_ornament_arc;

typedef struct shading_ornament_choice {
    uint32_t choice;
} shading_ornament_choice;

ROWS(shading_ornament_corner);
ROWS(shading_ornament_tile);
ROWS(shading_ornament_join);
ROWS(shading_ornament_arc);
ROWS(shading_ornament_choice);

typedef struct shading_ornament_design {
    shading_ornament_corner_rows corners;
    shading_ornament_tile_rows tiles;
    shading_ornament_join_rows joins;
    shading_ornament_arc_rows arcs;
    shading_ornament_choice_rows choices MEANING("Drawing of the panel, for listed choices: 0 leaves a tile out, and a strap turns back at its side. 1 and up take the choice of joins one lower");
    shading_symmetry symmetry MEANING("Turns and mirrors that make one repeat out of what is listed");
    packed_float2 along PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "First step after which it repeats, 0 for a single figure");
    packed_float2 up PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Second step, 0 for a single figure or a border");
    packed_float2 give PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Most the contact angle, in radians, and the half width of a strap depart from the look's own where a field drives them");
    shading_ornament_form form;
    shading_ornament_choosing choosing;
    uint32_t columns MEANING("Tiles in a row of that drawing");
    uint32_t second MEANING("First choice of a second group, which the look takes at a share of its own. 0 for one group");
    uint32_t single PARAMETER(parameter_unit_one, 0, 1, "1 to draw the panel once, as a frame or a letter, 0 to repeat it");
    float split PARAMETER(parameter_unit_one, -0.5F, 0.5F, "Distance from the middle of a side at which a strap meets it, over the side. Two straps then meet each side at two points. 0 for one");
} shading_ornament_design;

// --- [LOOK]

typedef struct shading_ornament_strap {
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
    float second PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tiles that take a choice of the second group, as crossings among bends") SUBJECT(variation);
    uint32_t seed MEANING("Draw of the hand and of the choices of tiles");
} shading_ornament_strap;

// --- [ROWS]

typedef struct shading_ornament_end {
    packed_float2 corner MEANING("Where the two sides a strap joins would meet, or the end itself where it slides nowhere");
    packed_float2 inward MEANING("Direction from there in which the end slides with the contact angle, or along which a joint is mitered");
    float reach MEANING("Mean distance from there to the two points of contact");
    float skew MEANING("Half of what the point clockwise of that direction lies farther away than the other");
    float half_angle MEANING("Half the angle between the two sides");
    float level MEANING("1 where the band passes over, -1 where it passes under, 0 where nothing crosses");
} shading_ornament_end;

typedef enum __attribute__((flag_enum)) shading_ornament_joint : uint32_t {
    shading_ornament_joint_straight MEANING("The strand runs on") = 0U,
    shading_ornament_joint_mitered MEANING("The strand turns, both bands ending at the line that halves the angle") = 1U << 0U,
    shading_ornament_joint_round MEANING("The strand ends, or more than two bands meet") = 1U << 1U
} shading_ornament_joint;

typedef struct shading_ornament_band {
    shading_ornament_end from;
    shading_ornament_end to;
    float bulge;
    packed_float2 widths MEANING("Width at both ends over that of the strap");
    packed_float2 freedom MEANING("Way to the nearest crossing at both ends, over the longest in the pattern");
    packed_float2 along MEANING("Joints passed on the strand at both ends");
    uint32_t strand;
    uint32_t left MEANING("Piece on its left in 16 bits, then the steps to its repeat along and up in 8 bits each");
    uint32_t right;
    uint32_t joints MEANING("Joint at its first end, then at its second in the next 8 bits, then the choice of the tile in the last 16");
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
    packed_float2 low MEANING("Corner of the area the buckets share, in steps");
    packed_float2 span MEANING("Size of that area, in steps");
    uint32_t open MEANING("1 where it repeats along no first step, 2 along no second, 3 along neither");
    uint32_t side MEANING("Buckets on a side of that area");
    uint32_t band_count;
    uint32_t piece_count;
    uint32_t buckets MEANING("Bytes from here to the buckets");
    uint32_t entries MEANING("Bytes to the bands each bucket names: a band in 16 bits, then the steps to its repeat along and up in 8 bits each");
    uint32_t bands;
    uint32_t pieces;
    uint32_t choices;
    uint32_t second;
    shading_ornament_choosing choosing;
    float length MEANING("Length of band in a unit of area");
    float freed MEANING("The same, each length weighed by how far it lies from a crossing");
    float crossings MEANING("Area two straps of width 1 share at the crossings in a unit of area");
    uint32_t reserved[2];
} shading_ornament_rows;

ROWS(shading_ornament_rows);

static_assert(sizeof(shading_ornament_design) == 152U && alignof(shading_ornament_design) == 8U && __builtin_offsetof(shading_ornament_design, symmetry) == 80U);
static_assert(sizeof(shading_ornament_strap) == 80U && alignof(shading_ornament_strap) == 4U);
static_assert(sizeof(shading_ornament_end) == 32U && sizeof(shading_ornament_band) == 108U && alignof(shading_ornament_band) == 4U);
static_assert(sizeof(shading_ornament_piece) == 16U && sizeof(shading_ornament_bucket) == 8U);
static_assert(sizeof(shading_ornament_rows) == 96U && alignof(shading_ornament_rows) == 4U);

// --- [FIELD]

typedef enum __attribute__((enum_extensibility(closed))) shading_ornament_reading : uint32_t {
    shading_ornament_reading_strap MEANING("Share a strap covers, its height from 0 to 1, the share its inlay covers, and the way along it in joints"),
    shading_ornament_reading_piece MEANING(
        "Distance to the edge of the strap around the piece, below 0 on the strap, then the kind of the piece, a draw of its own from 0 to 1, and 1 where the strap passes over")
} shading_ornament_reading;

typedef struct field_ornament {
    shading_ornament_design design;
    shading_ornament_rows_rows made SUPPLIED("Bands and pieces worked out from the design");
    shading_ornament_strap strap;
    field_placement place SUBJECT(pattern);
    float size PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Length of the side of a tile, in the lengths of its basis") SUBJECT(pattern);
    shading_ornament_reading reading;
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} field_ornament;

static_assert(sizeof(field_ornament) == 288U && alignof(field_ornament) == 8U && __builtin_offsetof(field_ornament, strap) == 168U);

// --- [CELL]

typedef struct shading_ornament_cell_corner {
    packed_float4 reach MEANING("Lengths of a side across and 0, then lengths up and 0, in the terms of a layout's cell");
    float bulge MEANING("Bulge of the side that leaves it, above 0 outward");
} shading_ornament_cell_corner;

typedef struct shading_ornament_cell_part {
    uint32_t corners;
    uint32_t kind;
} shading_ornament_cell_part;

typedef struct shading_ornament_cell {
    shading_ornament_cell_corner* _Nullable corners;
    shading_ornament_cell_part* _Nullable parts;
    size_t corner_count;
    size_t part_count;
    packed_float4 along;
    packed_float4 up;
} shading_ornament_cell;

// --- [OUTCOMES]

typedef enum __attribute__((enum_extensibility(closed))) shading_ornament_reason : uint32_t {
    shading_ornament_reason_none,
    shading_ornament_reason_empty MEANING("The design lists nothing to draw"),
    shading_ornament_reason_corners MEANING("The tile takes corners past the end of the list, or fewer than three"),
    shading_ornament_reason_open MEANING("The side of the tile meets no other tile, and the design repeats across a plane"),
    shading_ornament_reason_contact MEANING("The straps of the side never meet at this contact angle"),
    shading_ornament_reason_join MEANING("The join names a side its tile does not have"),
    shading_ornament_reason_choice MEANING("The drawing names a choice no join belongs to, or its rows are not whole"),
    shading_ornament_reason_steps MEANING("The two steps lie on one line"),
    shading_ornament_reason_size MEANING("The design makes more bands than one block names"),
    shading_ornament_reason_space MEANING("The lists handed in are too short"),
    shading_ornament_reason_memory
} shading_ornament_reason;

typedef struct field_made field_made;

#ifndef __METAL_VERSION__
#pragma clang assume_nonnull begin

[[gnu::nothrow]] field_made shading_ornament_build(const shading_ornament_design* design, const shading_ornament_strap* strap, void* _Nullable block);

[[gnu::nothrow]] MEANING(
    "Pieces of one repeat as outlines that share the middle lines of the straps, for a layout to part by joints. Null lists ask for their lengths, which the counts give back") field_made
    shading_ornament_cell_build(const shading_ornament_design* design, const shading_ornament_strap* strap, shading_ornament_cell* cell);

[[gnu::nothrow]] field_made field_ornament_made(const void* record, void* _Nullable block);

#pragma clang assume_nonnull end
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

struct Ornament_sample {
    Dual<2> band MEANING("Share of the pixel a strap covers");
    Dual<2> height MEANING("0 at the ground, 1 at the crown of a strap that passes over");
    Dual<2> inlay MEANING("Share the line along the middle of a strap covers");
    Dual<2> edge MEANING("Distance to the nearest edge of a strap, below 0 inside it, in sides of a tile");
    float breadth MEANING("Width of the nearest strap, 0 where pieces touch");
    float across MEANING("Place across the strap on top, from -1 on its right to 1");
    float along MEANING("Way along it, in joints");
    float2 heading MEANING("Its direction, for brushing and grain");
    uint strand;
    bool over MEANING("It passes above another here");
    uint piece MEANING("Piece the place lies in, or lies nearest to on a strap. shading_ornament_no_piece outside every one");
    uint kind;
    float2 middle MEANING("Middle of that piece, on the tile");
    int2 address MEANING("Repeat it lies in, the same one tile on");
    float seen MEANING("Share of the pattern the pixel resolves");

    auto draws(const uint field) const -> float4 { return unit_draws(pcg(uint4(as_type<uint2>(address), piece, field))); }
};

struct Ornament_line {
    float2 from;
    float2 to;
    float2 chord MEANING("Unit direction from one end to the other");
    float length;
    float bulge;
    float2 center;
    float radius;

    static auto of(const device shading_ornament_band& band, const float contact, const float2 shift) -> Ornament_line {
        const float sine = metal::sin(contact);
        const auto slid = [&](const shading_ornament_end end) {
            const float2 inward(end.inward);
            const float turned = end.half_angle + contact;
            const float along = end.reach != 0.0F ? end.reach * sine / metal::sin(turned) : 0.0F;
            const float beside = end.skew != 0.0F ? end.skew * sine / metal::cos(turned) : 0.0F;
            return float2(end.corner) + shift + inward * along + float2(-inward.y, inward.x) * beside;
        };
        const float2 first = slid(band.from);
        const float2 last = slid(band.to);
        const float2 way = last - first;
        const float span = metal::length(way);
        const float bend = band.bulge;
        const float2 middle = 0.5F * (first + last) - float2(way.y, -way.x) * safe_div(1.0F - bend * bend, 4.0F * bend);
        return {first, last, safe_div(way, float2(span)), span, bend, middle, safe_div(span * (1.0F + bend * bend), 4.0F * metal::abs(bend))};
    }

    auto sweep() const -> float { return 4.0F * metal::atan(metal::abs(bulge)); }

    auto heading(const float2 point) const -> float2 {
        const float2 spoke = metal::copysign(1.0F, bulge) * safe_normalize(point - center);
        return bulge != 0.0F ? float2(-spoke.y, spoke.x) : chord;
    }

    auto share(const float2 point) const -> float {
        const auto bent = [&] {
            const float2 first = from - center;
            const float2 here = point - center;
            const float turned = metal::copysign(1.0F, bulge) * metal::precise::atan2(wedge(first, here), metal::dot(first, here));
            return (turned < 0.5F * sweep() - M_PI_F ? turned + math_tau : turned) / sweep();
        };
        return bulge != 0.0F ? bent() : safe_div(metal::dot(point - from, chord), length);
    }

    auto side(const float2 point) const -> float { return bulge != 0.0F ? metal::copysign(1.0F, bulge) * (radius - metal::distance(point, center)) : wedge(chord, point - from); }

    auto side(const Dual_vector<2, 2> at) const -> Dual<2> { return bulge != 0.0F ? (radius - ::length(at - center)) * metal::copysign(1.0F, bulge) : dot(at - from, float2(-chord.y, chord.x)); }
};

struct Ornament {
    const device uchar* block;
    shading_ornament_rows rows;

    static auto in(const device void* const block) -> Ornament {
        return {static_cast<const device uchar*>(block), block != nullptr ? *static_cast<const device shading_ornament_rows*>(block) : shading_ornament_rows{}};
    }

    [[gnu::always_inline]] auto operator()(
        const shading_ornament_strap strap, const Dual_vector<2, 2> at, const Pattern_period period = {}, const float angle = 0.0F, const float reversed = 1.0F) const -> Ornament_sample {
        const bool2 open((rows.open & 1U) != 0U, (rows.open & 2U) != 0U);
        const metal::float2x2 cell(float2(rows.along), float2(rows.up));
        const Repeating_pattern pattern = repeating(shading_symmetry{.turns = 1U}, metal::float2x2(open.x ? float2(0.0F) : cell[0], open.y ? float2(0.0F) : cell[1]), period, angle);
        const Pattern_copy laid = pattern.copy(pattern.stated(), int2(0));
        const Dual_vector<2, 2> own = laid.within(at);
        const float2 tiled = pattern.steps * metal::select(float2(0.0F), metal::rint(inverted(pattern.steps) * own.value()), open && !pattern.open);
        const Dual_vector<2, 2> drawn = own - tiled;
        const float2 point = drawn.value();
        const float2 share = inverted(cell) * point;
        const int2 site = int2(metal::select(metal::floor(share), float2(0.0F), open));
        const float2 moved = cell * float2(site);
        const float2 within = (share - float2(site) - float2(rows.low)) / float2(rows.span) * float(rows.side);
        const float2 place = metal::select(metal::clamp(within, 0.0F, float(rows.side) - 0.5F), within, open);
        const bool held = block != nullptr && metal::all(place >= 0.0F && place < float(rows.side));
        const float2 across(drawn[0].slope.x, drawn[1].slope.x);
        const float2 down(drawn[0].slope.y, drawn[1].slope.y);
        const float footprint = metal::sqrt(metal::max(metal::length_squared(across), metal::length_squared(down)));
        const auto found = [&]() __attribute__((always_inline)) { return walked(pattern, strap, point - moved, site, bucket(uint2(place)), footprint, reversed); };
        const Met met = held ? found() : Met{};
        const auto strayed = [&] {
            const metal_octaves_parameters spectrum{.detail = 8.0F, .roughness = strap.raggedness, .lacunarity = 2.0F};
            const float2 right(at[0].slope.x, at[1].slope.x);
            const float2 below(at[0].slope.y, at[1].slope.y);
            const float pixel = metal::sqrt(metal::max(metal::length_squared(right), metal::length_squared(below)));
            return strap.wander * fbm(strap.seed, spectrum).repeating(period.length, strap.wander_reach)(placed(at.value(), pixel)).value;
        };
        const float2 base = tiled + moved;
        const auto middle = [&](const int2 step, const float2 inside) { return laid.placed(base + cell * float2(step) + inside); };
        const auto named = [&](const int2 step) { return pattern.lattice.wrapped(site + step); };
        return seen(strap, drawn - moved, met, footprint, strap.wander > 0.0F ? strayed() : 0.0F, laid.axes, middle, named);
    }

private:
    struct Entry {
        uint band;
        int2 step;
    };

    struct Met {
        Entry top;
        Entry under;
        Entry near;
        float top_distance = INFINITY;
        float under_distance = INFINITY;
        float near_distance = INFINITY;
        float top_level = -2.0F;
        float under_level = -2.0F;
        bool left = false;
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

    template <typename Row>
    auto row(const uint offset, const uint index) const -> const device Row& {
        return reinterpret_cast<const device Row*>(block + offset)[index];
    }

    auto bucket(const uint2 place) const -> shading_ornament_bucket { return row<shading_ornament_bucket>(rows.buckets, place.y * rows.side + place.x); }

    static auto unpacked(const uint word) -> Entry { return {metal::extract_bits(word, 0U, 16U), int2(metal::extract_bits(int2(as_type<int>(word)) >> int2(0, 8), 16U, 8U))}; }

    auto chosen(const int2 address, const shading_ornament_strap strap) const -> uint {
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

    static auto half_width_at(const device shading_ornament_band& band, const shading_ornament_strap strap, const float share) -> float {
        const float at = metal::saturate(share);
        return 0.5F * strap.width * metal::mix(band.widths[0], band.widths[1], at) * (1.0F + strap.swell * metal::smoothstep(0.0F, 1.0F, metal::mix(band.freedom[0], band.freedom[1], at)));
    }

    static auto level_at(const device shading_ornament_band& band, const float share) -> float {
        return metal::sin(metal::mix(metal::asin(metal::clamp(band.from.level, -1.0F, 1.0F)), metal::asin(metal::clamp(band.to.level, -1.0F, 1.0F)), metal::saturate(share)));
    }

    [[gnu::always_inline]] auto walked(
        const Repeating_pattern pattern, const shading_ornament_strap strap, const float2 point, const int2 site, const shading_ornament_bucket named, const float footprint, const float reversed)
        const -> Met {
        const metal::float2x2 cell(float2(rows.along), float2(rows.up));
        const auto visited = [&](const uint index, const Met held) __attribute__((always_inline)) {
            const Entry entry = unpacked(row<uint>(rows.entries, named.first + index));
            const device shading_ornament_band& band = row<shading_ornament_band>(rows.bands, entry.band);
            const auto measured = [&]() __attribute__((always_inline)) {
                const Ornament_line line = Ornament_line::of(band, strap.contact, cell * float2(entry.step));
                const float share = line.share(point);
                const float side = line.side(point);
                const float2 before = point - line.from;
                const float2 after = point - line.to;
                const uint first = band.joints & 0xFFU;
                const uint last = (band.joints >> 8U) & 0xFFU;
                const auto owned = [&](const uint joint, const shading_ornament_end end, const float2 offset, const float2 end_point, const float sense, const bool on) {
                    const float2 inward(end.inward);
                    return joint == shading_ornament_joint_round || (joint == shading_ornament_joint_mitered ? sense * wedge(inward, offset) * wedge(inward, line.heading(end_point)) >= 0.0F : on);
                };
                const bool own = owned(first, band.from, before, line.from, 1.0F, share >= 0.0F) && owned(last, band.to, after, line.to, -1.0F, share <= 1.0F);
                const float reach = share < 0.0F ? metal::length(before) : share > 1.0F ? metal::length(after) : metal::abs(side);
                const bool capped = (share < 0.0F && first != shading_ornament_joint_mitered) || (share > 1.0F && last != shading_ornament_joint_mitered);
                const float distance = !own ? INFINITY : capped ? reach : metal::abs(side);
                const float near = own ? reach : metal::fma(reach, 1.0F + 1e-5F, 1e-6F);
                const float level = reversed * level_at(band, share);
                const bool hit = distance < half_width_at(band, strap, share) + strap.gap + strap.inner + 4.0F * strap.wander + footprint;
                const bool joined = held.top_distance < INFINITY && band.strand == row<shading_ornament_band>(rows.bands, held.top.band).strand && metal::abs(level - held.top_level) < 0.3F;
                const bool over = hit && (joined ? distance < held.top_distance : level > held.top_level);
                const bool under = hit && !joined && !over && level > held.under_level;
                const bool lowered = over && !joined;
                const bool nearer = near < held.near_distance;
                return Met{
                    over ? entry : held.top,
                    lowered ? held.top
                    : under ? entry
                            : held.under,
                    nearer ? entry : held.near,
                    over ? distance : held.top_distance,
                    lowered ? held.top_distance
                    : under ? distance
                            : held.under_distance,
                    nearer ? near : held.near_distance,
                    over ? level : held.top_level,
                    lowered ? held.top_level
                    : under ? level
                            : held.under_level,
                    nearer ? side > 0.0F : held.left
                };
            };
            const bool drawn = rows.choices <= 1U || chosen(pattern.lattice.wrapped(site + entry.step), strap) == band.joints >> 16U;
            return drawn ? measured() : held;
        };
        return fold(Steps<shading_ornament_most_entries>(named.count), Met{}, visited);
    }

    [[gnu::always_inline]] auto laid_at(const Entry entry, const shading_ornament_strap strap, const Dual_vector<2, 2> at, const float level, const float shift) const -> Laid {
        constexpr float straight = 0.05F;
        const device shading_ornament_band& band = row<shading_ornament_band>(rows.bands, entry.band);
        const Ornament_line line = Ornament_line::of(band, strap.contact, metal::float2x2(float2(rows.along), float2(rows.up)) * float2(entry.step));
        const float2 point = at.value();
        const float share = line.share(point);
        const Dual<2> across = line.side(at);
        const float half_width = half_width_at(band, strap, share) + shift;
        const float2 heading = line.heading(point);
        const float2 passed(band.along);
        const float pace = (passed.y - passed.x) / (line.bulge != 0.0F ? line.sweep() * line.radius : line.length);
        const Dual<2> along(metal::mix(passed.x, passed.y, share), float2(metal::dot(heading, float2(at[0].slope.x, at[1].slope.x)), metal::dot(heading, float2(at[0].slope.y, at[1].slope.y))) * pace);

        const bool before = share < 0.5F;
        const float2 joint = before ? line.from : line.to;
        const float2 inward(before ? band.from.inward : band.to.inward);
        const bool mitered = ((band.joints >> (before ? 0U : 8U)) & 0xFFU) == shading_ornament_joint_mitered;
        const bool capped = !mitered && (share < 0.0F || share > 1.0F);
        const Dual<2> edge = (capped ? length(at - joint) : abs(across)) - half_width;
        const float2 away = (before ? 1.0F : -1.0F) * line.heading(joint);
        const float bend = metal::dot(away, inward);
        const auto turned = [&]() __attribute__((always_inline)) {
            const float2 beside(-away.y, away.x);
            const Dual_vector<2, 2> offset = at - joint;
            const Dual<2> reach = dot(offset, inward);
            const Dual<2> other = abs(reach * (2.0F * metal::dot(inward, beside)) - dot(offset, beside)) - half_width;
            const bool inside = reach.value * bend > 0.0F;
            const float radius = inside ? strap.inner : strap.outer;
            const Dual<2> first = inside ? radius - edge : radius + edge;
            const Dual<2> second = inside ? radius - other : radius + other;
            const auto rounded = [&] {
                const Dual<2> corner = length(first, second) - radius;
                return inside ? min(edge, -corner) : max(edge, corner);
            };
            return radius > 0.0F && first.value > 0.0F && second.value > 0.0F ? rounded() : edge;
        };
        return {across, mitered && metal::abs(bend) > straight ? turned() : edge, along, half_width, level, heading, band.strand};
    }

    static auto raised(const Laid strand, const shading_ornament_strap strap) -> Dual<2> {
        const float inverse = safe_div(1.0F, strand.half_width);
        const auto rolled = [&] {
            const Dual<2> turns = (strand.across * inverse + 1.0F) * (0.5F * float(strap.cords));
            return abs((turns - (metal::floor(turns.value) + 0.5F)) * 2.0F);
        };
        const Dual<2> place = saturate(strap.cords > 1U ? rolled() : strand.edge * inverse + 1.0F);
        const Dual<2> fallen = max((place - (1.0F - strap.rim)) * safe_div(1.0F, strap.rim, 1.0F), 0.0F);
        const float lifted = 1.0F - strap.dip * (0.5F - 0.5F * strand.level);
        const auto beaded = [&] { return 1.0F - strap.contrast * (0.5F - 0.5F * cospi(2.0F * (strand.along * float(strap.beads) - strap.phase))); };
        const Dual<2> section = (1.0F - powr(fallen, strap.crown)) * lifted;
        return strap.beads > 0U && strap.contrast > 0.0F ? section * beaded() : section;
    }

    template <typename Middle, typename Named>
    [[gnu::always_inline]] auto seen(
        const shading_ornament_strap strap, const Dual_vector<2, 2> at, const Met met, const float footprint, const float shift, const metal::float2x2 axes, const Middle middle, const Named address)
        const -> Ornament_sample {
        const float resolved = 1.0F - metal::smoothstep(0.5F, 1.0F, 0.5F * footprint * rows.length);
        const float mean = metal::saturate(strap.width * (rows.length + strap.swell * rows.freed) - strap.width * strap.width * rows.crossings);
        const bool topped = met.top_distance < INFINITY;
        const bool crossed = met.under_distance < INFINITY;
        const Laid top = topped ? laid_at(met.top, strap, at, met.top_level, shift) : Laid{};
        const Laid under = crossed ? laid_at(met.under, strap, at, met.under_level, shift) : Laid{};
        const float apart = metal::saturate(met.top_level - met.under_level);
        const Dual<2> upper = topped ? shape_coverage(top.edge) : Dual<2>();
        const Dual<2> cut = crossed ? shape_coverage(top.edge - strap.gap) * (strap.weave * apart) : Dual<2>();
        const Dual<2> lower = crossed ? shape_coverage(under.edge) * (1.0F - cut) * (1.0F - upper) : Dual<2>();
        const auto lined = [&](const Laid strand) { return shape_coverage(abs(strand.across) - strand.half_width * strap.inlay); };
        const Dual<2> covered = upper + lower;
        const Dual<2> height = (topped ? upper * raised(top, strap) : Dual<2>()) + (crossed ? lower * raised(under, strap) : Dual<2>());
        const Dual<2> inlay = (topped ? lined(top) : Dual<2>()) + (crossed ? lined(under) * lower : Dual<2>());
        const float level_mean = mean * strap.crown / (strap.crown + 1.0F) * (1.0F - 0.5F * strap.dip);

        const auto named = [&] {
            const device shading_ornament_band& band = row<shading_ornament_band>(rows.bands, met.near.band);
            return unpacked(met.left ? band.left : band.right);
        };
        const bool reached = met.near_distance < INFINITY;
        const Entry side = reached ? named() : Entry{shading_ornament_no_piece, int2(0)};
        const bool enclosed = side.band != shading_ornament_no_piece;
        const int2 step = met.near.step + side.step;
        const shading_ornament_piece piece = enclosed ? shading_ornament_piece(row<shading_ornament_piece>(rows.pieces, side.band)) : shading_ornament_piece{};
        const Laid beside = reached ? laid_at(met.near, strap, at, 0.0F, shift) : Laid{};
        return {
            .band = mix(Dual<2>(mean), covered, resolved),
            .height = mix(Dual<2>(level_mean), height, resolved),
            .inlay = mix(Dual<2>(mean * strap.inlay), strap.inlay > 0.0F ? inlay : Dual<2>(), resolved),
            .edge = reached ? beside.edge : Dual<2>(INFINITY),
            .breadth = 2.0F * metal::max(beside.half_width, 0.0F),
            .across = topped ? top.across.value * safe_div(1.0F, top.half_width) : 0.0F,
            .along = top.along.value,
            .heading = safe_normalize(axes * top.heading),
            .strand = top.strand,
            .over = crossed && apart > 0.0F,
            .piece = side.band,
            .kind = piece.kind,
            .middle = piece.area >= 0.0F ? middle(step, float2(piece.middle)) : float2(0.0F),
            .address = piece.area >= 0.0F ? address(step) : int2(0),
            .seen = resolved
        };
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto ornament_rings(const int2 from, const int2 to) -> int {
    const int2 apart = metal::abs(to - from);
    return metal::max3(apart.x, apart.y, metal::abs(to.x - from.x + to.y - from.y));
}

template <typename Read>
[[gnu::always_inline]] inline auto field_ornament::operator()(const Field_site at, const Read read) const -> Field_sample {
    const auto offset = place_duals(place(read.placed(at, place.basis)));
    const float scale = safe_div(1.0F, size);
    const Ornament_sample found = Ornament::in(read.rows(made))(strap, Dual_vector<2, 2>{{{offset[0] * scale, offset[1] * scale}}});
    const auto strapped = [&] { return Field_sample(found.band, found.height, found.inlay, Dual<2>(found.along)); };
    const auto pieced = [&] { return Field_sample(found.edge * size, Dual<2>(float(found.kind)), Dual<2>(found.draws(strap.seed).x), Dual<2>(float(found.over))); };
    return reading == shading_ornament_reading_strap ? strapped() : pieced();
}

#endif
