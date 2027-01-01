#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

#include "field.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/bezier.h"

#include "repeats.h"
#else
#include <stddef.h>
#include <stdint.h>

#if __STDC_HOSTED__
#include <math.h>
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { field_none = ~0U, field_tree_children = 4U, field_tree_levels = 12U, field_tree_leaf_limit = 1U << (2U * field_tree_levels) };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [STROKES]

typedef struct SUBJECT(form) field_waypoint {
    packed_float3 position PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Place on the path, in the units distances are asked in");
    float width PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Half width of the stroke there");
    packed_float3 facing PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Outward normal of the surface the path lies on, 0, 0, 1 on a page. 0 for a path on no surface, which has no sides");
    float pressure PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Pressure of the hand");
    uint32_t from MEANING("Earlier waypoint the path runs here from, field_none where a path begins. Several name the same one where a path forks");
    float smoothness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "A corner at 0, a curve through the place at 1");
} field_waypoint;

ROWS(field_waypoint);

typedef enum __attribute__((enum_extensibility(closed))) field_stroke_reading : uint32_t {
    field_stroke_reading_place MEANING("Distance past the edge of the stroke, distance along it, pressure, and the place across it from -1 on the left to 1. Left is that of someone who walks the "
                                       "stroke on the outside of an object. On a tile or a page, whose y runs down, a viewer sees that side on the right"),
    field_stroke_reading_extent MEANING("Length of the path to its farthest end, the distance left to that end, the distance along to the nearest corner, and the turn there, positive to the left"),
    field_stroke_reading_heading MEANING("Unit direction of the path in three lanes, then the number of the path")
} field_stroke_reading;

// --- [BRANCHES]

typedef struct field_branch_station {
    packed_float3 position MEANING("Place in the scene in meters, or on a sheet with z 0");
    float radius MEANING("Half the width there. 0 ends a branch in a point");
    float distance MEANING("Way from the start to here along the branches");
    float arrival MEANING("Seconds after the start at which growth came here. 0 throughout for a tree drawn at once");
    uint32_t parent
        MEANING("Row it grew from, counted from 1 and earlier than its own. 0 where a tree starts. A row that names the one before it goes on with the same path, any other opens a new one");
    uint32_t order MEANING("0 on the way that reached its target, one more at each fork off it. Rows of order 0 come first");
} field_branch_station;

typedef struct SUBJECT(form) field_branch_bends {
    float displacement PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Sway of a piece at its middle over its length") USUAL(0.0F, 0.6F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that sway each further halving keeps. 0 leaves one bend, 0.5 a smooth wander, 1 a ragged line") USUAL(0.3F, 0.8F);
    uint32_t depth PARAMETER(parameter_unit_one, 0, 12, "Times each piece is halved") USUAL(2, 7);
    float drift PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Place in a slow change of the bends, which pass from one draw to the next between whole numbers. 0 holds them still")
        USUAL(0.0F, 8.0F);
    packed_float3 facing PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction the bends keep out of, as 0, 0, 1 on a sheet. 0 bends to every side");
    shading_random_seed seed;
} field_branch_bends;

typedef struct SUBJECT(form) field_branch_girth {
    float tip PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Radius of a growing tip");
    float widest PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Radius no branch grows beyond");
    float power PARAMETER(parameter_unit_one, 1.0F, 8.0F, "Radii raised to this power add up at a fork. 2 keeps the area of the cut, as trees do, and 3 the effort of the flow, as vessels do")
        USUAL(1.8F, 3.0F);
    float thickening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius gained for each meter back from the tip") USUAL(0.0F, 0.01F);
} field_branch_girth;

// --- [TREE]

typedef struct field_tree {
    uint32_t leaf_count;
    uint32_t node_count;
    uint32_t level_count;
    uint32_t waypoint_count MEANING("0 for the outline of a shape, whose inside lies on its left");
    float seam MEANING("Distance within which two ends count as one, and the edges of two shapes as a border they share");
    uint32_t first_node MEANING("First node of each level, from the one over the leaves to the root")[field_tree_levels];
} field_tree;

typedef struct field_tree_node {
    packed_float4 low MEANING("Least place of the four children along each axis")[3];
    packed_float4 high[3];
    packed_float4 width MEANING("Widest half width in each child");
} field_tree_node;

typedef struct field_tree_leaf {
    packed_float3 start;
    float start_along;
    packed_float3 control;
    float end_along;
    packed_float3 end;
    uint32_t source MEANING("Waypoint the path runs to, or the shape an outline belongs to. field_none leaves the piece out");
    packed_float2 widths MEANING("Half width at both ends");
    packed_float2 shares MEANING("Share of the way to its waypoint at both ends");
    uint32_t contour;
} field_tree_leaf;

typedef struct field_path_extent {
    float length MEANING("From the start of the path to the farthest end past this waypoint");
    packed_float2 before MEANING("Distance along the path of the nearest corner behind, then its turn");
    packed_float2 after;
} field_path_extent;

typedef struct field_nearest {
    packed_float3 direction MEANING("Unit direction in which the distance grows: out of a shape, to the right across a path, and away from a path on no surface");
    float distance MEANING("To the middle line of a path or the edge of a shape. Negative on the left of a path and inside a shape");
    packed_float3 heading MEANING("Unit direction of the path there");
    float along MEANING("Distance along the path from its start");
    float width MEANING("Half width there");
    float pressure;
    float share MEANING("Share of the way to source from the waypoint before it");
    uint32_t source MEANING("Waypoint the path runs to, or the shape an edge belongs to. field_none beyond the reach");
    uint32_t contour MEANING("Path, numbered in the order they begin. field_none for the edge of a shape");
} field_nearest;

static_assert(sizeof(field_waypoint) == 40U && alignof(field_waypoint) == 4U);
static_assert(sizeof(field_branch_station) == 32U && alignof(field_branch_station) == 4U && __builtin_offsetof(field_branch_station, parent) == 24U);
static_assert(sizeof(field_branch_bends) == 40U && alignof(field_branch_bends) == 4U && __builtin_offsetof(field_branch_bends, seed) == 28U);
static_assert(sizeof(field_branch_girth) == 16U && alignof(field_branch_girth) == 4U);
static_assert(sizeof(field_tree) == 68U && alignof(field_tree) == 4U && __builtin_offsetof(field_tree, first_node) == 20U);
static_assert(sizeof(field_tree_node) == 112U && alignof(field_tree_node) == 4U);
static_assert(sizeof(field_tree_leaf) == 68U && alignof(field_tree_leaf) == 4U && __builtin_offsetof(field_tree_leaf, widths) == 48U);
static_assert(sizeof(field_path_extent) == 20U && alignof(field_path_extent) == 4U);
static_assert(sizeof(field_nearest) == 52U && alignof(field_nearest) == 4U && __builtin_offsetof(field_nearest, width) == 32U);

// --- [FIELD]

typedef struct SUBJECT(form) field_stroke {
    field_waypoint_rows waypoints
        MEANING("Places along every stroke, in meters, or one text of SVG path data. Its curves become places no more than 0.6 radians of their turn apart, which keeps within a thousandth of their "
                "size. They lie on a page, drawn with full pressure and without a width, so a stroke that swells is written as rows");
    float width PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Factor on the width of every waypoint. 0 hides strokes that have a width, and bare lines keep the distance to them") USUAL(0.25F, 4.0F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance past the edge at which a stroke is no longer felt") USUAL(0.0F, 0.5F);
    float corner PARAMETER(parameter_unit_radian, 0.0F, 3.14159265F, "Least turn that counts as a corner") USUAL(0.1F, 1.0F);
    packed_float2 period PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Width and height of the tile the strokes repeat on, 0 for none");
    field_stroke_reading reading;
    uint32_t enclosed PARAMETER(parameter_unit_one,
        0,
        1,
        "1 for what closed strokes have on their left, as a letter drawn by its outline, 0 for the strokes themselves. On a tile or a page that is the inside of an outline a viewer sees run "
        "clockwise");
    uint32_t reserved;
#ifdef __METAL_VERSION__
    auto tree() const -> struct Path_tree;
    [[gnu::always_inline]] auto drawn(struct Path_tree tree, const Surface_location& at, float within) const -> struct Drawn_stroke;
    template <typename Read>
    [[gnu::always_inline]] auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} field_stroke;

static_assert(sizeof(field_stroke) == 48U && alignof(field_stroke) == 8U && __builtin_offsetof(field_stroke, period) == 28U && __builtin_offsetof(field_stroke, enclosed) == 40U);

#ifndef __METAL_VERSION__

#if __STDC_HOSTED__
#pragma clang assume_nonnull begin
#pragma clang unsafe_buffer_usage begin

// --- [PATH_DATA]

typedef struct field_path_reading {
    uint32_t count MEANING("Rows a text of SVG path data takes");
    uint32_t stopped MEANING("Place of the first letter that could not be read, counted from 1, 0 where all of it was");
} field_path_reading;

typedef struct field_curve {
    simd_double2 points MEANING("Ends and control points of a cubic, or the middle of an ellipse and its two half axes")[4];
    double from MEANING("Angle an ellipse is entered at");
    double sweep MEANING("Angle it is followed over, 0 for a cubic");
} field_curve;

typedef struct field_pen {
    const char* at;
    const char* end;
    field_waypoint* _Nullable rows;
    uint32_t capacity;
    uint32_t count;
    uint32_t begun MEANING("Row the subpath in hand starts at");
    simd_double2 place;
    simd_double2 start;
    simd_double2 control MEANING("Last control point, which a smooth command mirrors");
    simd_double2 leaving MEANING("Direction the subpath starts in");
    simd_double2 arriving;
} field_pen;

#pragma clang unsafe_buffer_usage end
#pragma clang assume_nonnull end
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#if __STDC_HOSTED__
#pragma clang assume_nonnull begin
#pragma clang unsafe_buffer_usage begin

// --- [PATH_DATA]

static inline simd_double2 field_curve_place(const field_curve curve, const double share) {
    const double rest = 1.0 - share;
    return fabs(curve.sweep) > 0.0
               ? curve.points[0] + curve.points[1] * cos(curve.from + curve.sweep * share) + curve.points[2] * sin(curve.from + curve.sweep * share)
               : curve.points[0] * (rest * rest * rest) + curve.points[1] * (3.0 * share * rest * rest) + curve.points[2] * (3.0 * share * share * rest) + curve.points[3] * (share * share * share);
}

static inline double field_curve_apart(const simd_double2 from, const simd_double2 to) { return fabs(to.x - from.x) + fabs(to.y - from.y); }

static inline double field_curve_turned(const simd_double2 from, const simd_double2 to) { return fabs(atan2(from.x * to.y - from.y * to.x, from.x * to.x + from.y * to.y)); }

static inline field_curve field_curve_arc(const simd_double2 from, const simd_double2 to, const simd_double2 radii, const double tilt, const bool large, const bool onward) {
    const simd_double2 across = simd_make_double2(cos(tilt), sin(tilt));
    const simd_double2 down = simd_make_double2(-across.y, across.x);
    const simd_double2 half_way = (from - to) * 0.5;
    const simd_double2 local = simd_make_double2(simd_dot(half_way, across), simd_dot(half_way, down)) / radii;
    const double grown = fmax(simd_length(local), 1.0);
    const simd_double2 scaled = local / grown;
    const double apart = simd_length_squared(scaled);
    const double aside = (large == onward ? -1.0 : 1.0) * sqrt(fmax(1.0 - apart, 0.0) / apart);
    const double start = atan2(scaled.y + aside * scaled.x, scaled.x - aside * scaled.y);
    const double turn = atan2(-scaled.y + aside * scaled.x, -scaled.x - aside * scaled.y) - start;
    const double whole = 2.0 * acos(-1.0);
    const simd_double2 major = across * (grown * radii.x);
    const simd_double2 minor = down * (grown * radii.y);
    const field_curve arc = {
        {(from + to) * 0.5 + major * (aside * scaled.y) - minor * (aside * scaled.x), major, minor}, start, onward ? (turn < 0.0 ? turn + whole : turn) : (turn > 0.0 ? turn - whole : turn)
    };
    return arc;
}

static inline void field_pen_put(field_pen* const pen, const simd_double2 place, const float smoothness) {
    const field_waypoint row = {{STATIC_CAST(float, place.x), STATIC_CAST(float, place.y), 0.0F}, 0.0F, {0.0F, 0.0F, 1.0F}, 1.0F, pen->count > pen->begun ? pen->count - 1U : field_none, smoothness};
    if (pen->count < pen->capacity) {
        pen->rows[pen->count] = row;
    }
    pen->count++;
}

static inline void field_pen_join(field_pen* const pen, const uint32_t row, const simd_double2 from, const simd_double2 to) {
    if (row < pen->capacity) {
        pen->rows[row].smoothness = field_curve_turned(from, to) < 0.03125 ? 1.0F : 0.0F;
    }
}

static inline void field_pen_draw(field_pen* const pen, const field_curve curve, const simd_double2 to) {
    const double step = 0x1p-6;
    const double least = 0x1p-12;
    simd_double2 points[65];
    double turns[64] = {0.0};
    for (uint32_t at = 0U; at <= 64U; at++) {
        points[at] = field_curve_place(curve, at * step);
    }
    for (uint32_t at = 1U; at < 64U; at++) {
        turns[at] = turns[at - 1U] + field_curve_turned(points[at] - points[at - 1U], points[at + 1U] - points[at]);
    }
    const bool drawn = field_curve_apart(pen->place, to) + field_curve_apart(pen->place, points[32]) > 0x1p-40 * (fabs(to.x) + fabs(to.y));
    const bool bent = turns[63] > 0.001;
    const double spacing = turns[63] / ceil(turns[63] / 0.6);
    const bool home = field_curve_apart(to, pen->start) <= 1.0e-6 * field_curve_apart(to, pen->place);
    if (drawn) {
        const simd_double2 leaving = field_curve_place(curve, least) - points[0];
        if (pen->count == pen->begun) {
            field_pen_put(pen, pen->place, 0.0F);
            pen->leaving = leaving;
        } else {
            field_pen_join(pen, pen->count - 1U, pen->arriving, leaving);
        }
        for (uint32_t at = 1U; at < 64U && bent; at++) {
            if (at == 1U || at == 63U || floor(turns[at] / spacing) > floor(turns[at - 1U] / spacing)) {
                field_pen_put(pen, points[at], 1.0F);
            }
        }
        field_pen_put(pen, home ? pen->start : to, 0.0F);
        pen->arriving = points[64] - field_curve_place(curve, 1.0 - least);
    }
    pen->place = home ? pen->start : to;
}

static inline void field_pen_lift(field_pen* const pen) {
    if (pen->count > pen->begun + 2U && field_curve_apart(pen->place, pen->start) <= 0.0) {
        field_pen_join(pen, pen->begun, pen->arriving, pen->leaving);
        field_pen_join(pen, pen->count - 1U, pen->arriving, pen->leaving);
    }
    pen->begun = pen->count;
}

static inline bool field_pen_waits(field_pen* const pen) {
    while (pen->at < pen->end && (*pen->at == ' ' || *pen->at == ',' || (*pen->at >= '\t' && *pen->at <= '\r'))) {
        pen->at++;
    }
    return pen->at < pen->end;
}

static inline uint32_t field_pen_taken(field_pen* const pen, const uint32_t one, const uint32_t other) {
    const uint32_t letter = pen->at < pen->end ? STATIC_CAST(uint8_t, *pen->at) : 0U;
    const bool taken = letter == one || letter == other;
    pen->at += taken ? 1 : 0;
    return taken ? letter : 0U;
}

static inline double field_pen_digits(field_pen* const pen, const uint32_t most) {
    double read = 0.0;
    for (uint32_t digit = 0U; digit < most && pen->at < pen->end && *pen->at >= '0' && *pen->at <= '9'; digit++) {
        read = 10.0 * read + (*pen->at++ - '0');
    }
    return read;
}

static inline bool field_pen_number(field_pen* const pen, const bool flag, double* const number) {
    const double sign = field_pen_waits(pen) && !flag && field_pen_taken(pen, '-', '+') == '-' ? -1.0 : 1.0;
    const char* const first = pen->at;
    const double whole = field_pen_digits(pen, flag ? 1U : ~0U);
    const bool pointed = !flag && field_pen_taken(pen, '.', '.') != 0U;
    const char* const point = pen->at;
    const double part = pointed ? field_pen_digits(pen, ~0U) : 0.0;
    const double places = STATIC_CAST(double, pen->at - point);
    const bool read = pen->at - first > (pointed ? 1 : 0);
    const bool raised = read && !flag && field_pen_taken(pen, 'e', 'E') != 0U;
    const double way = raised && field_pen_taken(pen, '-', '+') == '-' ? -1.0 : 1.0;
    const char* const exp_at = pen->at;
    const double exponent = raised ? field_pen_digits(pen, ~0U) : 0.0;
    const bool valid = read && (!raised || pen->at > exp_at);
    *number = sign * (whole + part * pow(10.0, -places)) * pow(10.0, raised ? way * exponent : 0.0);
    pen->at = valid ? pen->at : first;
    return valid;
}

MEANING("Writes the places along SVG path data, as the d attribute of a path holds it, as many as capacity holds") static inline field_path_reading field_path_read(
    const char* const text, const size_t length, field_waypoint* _Nullable const rows, const uint32_t capacity) {
    field_pen pen = {text, text + length, rows, capacity, 0U, 0U, {0.0, 0.0}, {0.0, 0.0}, {0.0, 0.0}, {0.0, 0.0}, {0.0, 0.0}};
    uint32_t command = 0U;
    uint32_t before = 0U;
    bool read = true;
    while (read && field_pen_waits(&pen)) {
        const uint32_t byte = STATIC_CAST(uint8_t, *pen.at);
        const uint32_t letter = byte | 32U;
        const bool named = letter >= 'a' && letter <= 'z';
        const uint32_t asked = named ? byte : command == 'm' ? 'l' : command == 'M' ? 'L' : command;
        const uint32_t kind = asked | 32U;
        const uint32_t wanted = kind == 'h' || kind == 'v' ? 1U : kind == 'm' || kind == 'l' || kind == 't' ? 2U : kind == 's' || kind == 'q' ? 4U : kind == 'c' ? 6U : kind == 'a' ? 7U : 0U;
        read = (wanted > 0U || (kind == 'z' && named)) && (before != 0U || kind == 'm');
        pen.at += read && named ? 1 : 0;
        double held[7] = {0.0};
        for (uint32_t index = 0U; index < wanted && read; index++) {
            read = field_pen_number(&pen, kind == 'a' && (index == 3U || index == 4U), &held[index]);
        }
        const simd_double2 from = pen.place;
        const simd_double2 base = from * (asked >= 'a' ? 1.0 : 0.0);
        const simd_double2 last = base + simd_make_double2(held[wanted > 1U ? wanted - 2U : 0U], held[wanted > 0U ? wanted - 1U : 0U]);
        const simd_double2 to = kind == 'z' ? pen.start : simd_make_double2(kind == 'v' ? from.x : last.x, kind == 'h' ? from.y : last.y);
        const bool square = kind == 'q' || kind == 't';
        const bool mirrors = (kind == 's' && (before == 'c' || before == 's')) || (kind == 't' && (before == 'q' || before == 't'));
        const simd_double2 first = kind == 'c' || kind == 'q' ? base + simd_make_double2(held[0], held[1]) : mirrors ? from * 2.0 - pen.control : from;
        const simd_double2 second = square ? first : kind == 'c' || kind == 's' ? base + simd_make_double2(held[wanted - 4U], held[wanted - 3U]) : to;
        const field_curve bent = {{from, square ? from + (first - from) * (2.0 / 3.0) : first, square ? to + (second - to) * (2.0 / 3.0) : second, to}, 0.0, 0.0};
        const simd_double2 radii = simd_make_double2(fabs(held[0]), fabs(held[1]));
        const bool round = kind == 'a' && radii.x * radii.y > 0.0 && field_curve_apart(from, to) > 0.0;
        if (read && kind != 'm') {
            field_pen_draw(&pen, round ? field_curve_arc(from, to, radii, held[2] * acos(-1.0) / 180.0, held[3] > 0.0, held[4] > 0.0) : bent, to);
        }
        if (read && (kind == 'm' || kind == 'z')) {
            field_pen_lift(&pen);
            pen.place = to;
            pen.start = to;
        }
        pen.control = square ? first : second;
        command = asked;
        before = kind;
    }
    field_pen_lift(&pen);
    const field_path_reading reading = {pen.count, read ? 0U : STATIC_CAST(uint32_t, pen.at - text) + 1U};
    return reading;
}

#pragma clang unsafe_buffer_usage end
#pragma clang assume_nonnull end
#endif

// --- [BRANCHES]

static inline field_waypoint field_branch_waypoint(const field_branch_station station) {
    const field_waypoint waypoint = {station.position, station.radius, {0.0F, 0.0F, 0.0F}, 1.0F, station.parent > 0U ? station.parent - 1U : field_none, 0.0F};
    return waypoint;
}

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Draw from -1 to 1 that one use makes of one node of a row, and that changes with the drift") float field_branch_draw(
    const field_branch_bends* _Nonnull bends, uint32_t row, uint32_t node, uint32_t use);

[[gnu::nothrow]]
MEANING("Unit direction that turns off a heading by an angle, to a side the second angle picks around it. On the sheet the bends keep to, the sign of the first picks the side") packed_float3
field_branch_turned(const field_branch_bends* _Nonnull bends, packed_float3 heading, float turn, float around);

[[gnu::nothrow]] MEANING("Puts the bends of every piece between its two ends, which stay where they are. Gives the rows that takes, and writes them where capacity holds that many") size_t
field_branches_bend(const field_branch_station* _Nullable COUNTED_BY(count) stations __attribute__((noescape)),
    size_t count,
    const field_branch_bends* _Nonnull bends,
    field_branch_station* _Nullable COUNTED_BY(capacity) bent __attribute__((noescape)),
    size_t capacity);

[[gnu::nothrow]] MEANING("Trims trees back to a moment. A piece its tip was on ends where the tip was, and what came later goes. A girth gives each place the radius it has by then, without one it "
                         "keeps its own. Gives "
                         "the rows that takes, never more than there were, and writes them where capacity holds that many") size_t
field_branches_trim(const field_branch_station* _Nullable COUNTED_BY(count) stations __attribute__((noescape)),
    size_t count,
    float time,
    const field_branch_girth* _Nullable girth,
    field_branch_station* _Nullable COUNTED_BY(capacity) trimmed __attribute__((noescape)),
    size_t capacity);

// --- [TREE]

[[gnu::nothrow]] MEANING("Bytes of the tree over these waypoints, 0 where they need more than field_tree_leaf_limit leaves") size_t field_tree_size(
    const field_waypoint* _Nullable COUNTED_BY(count) waypoints __attribute__((noescape)), uint32_t count);

[[gnu::nothrow]] MEANING("Writes the tree a stroke is read through, of any 4-byte alignment and with no addresses in it. corner is the least turn that counts as a corner, in "
                         "radians") void
field_tree_write(const field_waypoint* _Nullable COUNTED_BY(count) waypoints __attribute__((noescape)), uint32_t count, float corner, field_tree* _Nonnull tree);

[[gnu::nothrow]] MEANING("Bytes of the tree over the outline of a shape") size_t field_outline_tree_size(uint32_t leaf_count);

[[gnu::nothrow]] MEANING("Start of the tree over the outline of a shape, whose nodes and leaves follow it") field_tree field_outline_tree_layout(uint32_t leaf_count, float seam);

[[gnu::nothrow]] MEANING("Writes the tree over the pieces of an outline, in any order with the inside on their left, none of them lying on another of its own shape. Two leaves hold the halves of "
                         "each piece and stay neighbors in the "
                         "tree") void
field_outline_tree_write(const field_tree_leaf* _Nullable COUNTED_BY(leaf_count) leaves __attribute__((noescape)), uint32_t leaf_count, float seam, field_tree* _Nonnull tree);

#ifdef __cplusplus
}
#endif

#else

// --- [TYPES] ---------------------------------------------------------------------------

struct Path_search {
    float reach = INFINITY;
    float body = 0.0F;
    float3 facing = 0.0F;
};

struct Path_place {
    float distance;
    float leaning;
    float side;
    float parameter;
    uint leaf;

    static auto beyond(const float reach) -> Path_place { return {reach, INFINITY, 0.0F, 0.0F, field_none}; }

    auto found() const -> bool { return leaf != field_none; }

    auto ended() const -> bool { return parameter <= 0.0F || parameter >= 1.0F; }
};

struct Space_arc {
    float3 start;
    float3 control;
    float3 end;

    static auto of(const field_tree_leaf leaf) -> Space_arc { return {float3(leaf.start), float3(leaf.control), float3(leaf.end)}; }

    auto at(const float t, const float3 origin) const -> Quadratic_sample<float3> { return Quadratic_curve::sampled(float3(t), start, control, end, origin); }

    auto heading(const float3 tangent) const -> float3 {
        const float3 chord = end - start;
        return safe_normalize(metal::length_squared(tangent) > FLT_EPSILON * metal::length_squared(chord) ? tangent : chord);
    }

    auto closest(const float3 point) const -> float {
        constexpr float flat = 0x1p-36F;
        const float3 chord = end - start;
        const float3 rise = control - start;
        const float3 reach = point - start;
        const float3 across = safe_normalize(metal::any(chord != 0.0F) ? chord : rise);
        const float3 bulge = rise - metal::dot(rise, across) * across;
        const float3 up = safe_normalize(bulge, metal::max(flat * metal::length_squared(rise), FLT_MIN));
        return Quadratic_curve{float2(0.0F), float2(metal::dot(rise, across), metal::dot(bulge, up)), float2(metal::dot(chord, across), 0.0F)}
            .closest(float2(metal::dot(reach, across), metal::dot(reach, up)))
            .parameter;
    }

    auto traveled(const float t) const -> float {
        constexpr float3 nodes(0.1127016654F, 0.5F, 0.8872983346F);
        constexpr float3 weights(5.0F / 18.0F, 8.0F / 18.0F, 5.0F / 18.0F);
        const auto speed = [&](const float at) { return metal::length(metal::mix(control - start, end - control, at)); };
        const auto until = [&](const float last) __attribute__((always_inline)) { return last * metal::dot(weights, float3(speed(last * nodes.x), speed(last * nodes.y), speed(last * nodes.z))); };
        return safe_div(until(t), until(1.0F), t);
    }
};

struct Path_end {
    float3 place;
    float3 reach;
    float3 far;
    float onward;

    static auto of(const Space_arc arc, const float t, const float3 point) -> Path_end {
        const bool leaving = t < 0.5F;
        const float3 end = leaving ? arc.start : arc.end;
        const float3 far = (leaving ? arc.end : arc.start) - end;
        const float3 reach = arc.control - end;
        return {end - point, metal::length_squared(reach) > FLT_EPSILON * metal::length_squared(far) ? reach : 0.5F * far, far, leaving ? 1.0F : -1.0F};
    }
};

struct Path_tree {
    const device field_tree* held;

    auto nodes() const -> const device field_tree_node* { return reinterpret_cast<const device field_tree_node*>(held + 1); }

    MEANING("Widest half width of any path, 0 for bare lines") auto widest() const -> float {
        const float4 most = held->level_count > 0U ? float4(nodes()[held->first_node[held->level_count - 1U]].width) : float4(0.0F);
        return metal::max(metal::max3(most.x, most.y, most.z), most.w);
    }

    auto leaves() const -> const device field_tree_leaf* { return reinterpret_cast<const device field_tree_leaf*>(nodes() + held->node_count); }

    auto waypoints() const -> const device field_waypoint* { return reinterpret_cast<const device field_waypoint*>(leaves() + held->leaf_count); }

    auto extents() const -> const device field_path_extent* { return reinterpret_cast<const device field_path_extent*>(waypoints() + held->waypoint_count); }

    template <typename Read>
    auto across_waypoints(const field_tree_leaf leaf, const Read read, const decltype(read(field_waypoint{}, field_waypoint{})) fallback) const {
        const auto span = [&] {
            const field_waypoint to = waypoints()[leaf.source];
            return read(waypoints()[to.from], to);
        };
        return held->waypoint_count > 0U ? span() : fallback;
    }

    auto facing(const field_tree_leaf leaf, const float share) const -> float3 {
        return across_waypoints(leaf, [share](const field_waypoint from, const field_waypoint to) { return metal::mix(float3(from.facing), float3(to.facing), share); }, float3(0.0F, 0.0F, 1.0F));
    }

    template <typename State, typename Bound, typename Limit, typename Step>
    [[gnu::always_inline]] auto walked(const State start, const Bound bound, const Limit limit, const Step step) const -> State {
        constexpr uint level_bit = 28U;
        constexpr uint children = field_tree_children;

        struct Branch {
            float bound;
            uint place;
        };

        struct Cursor {
            uint waiting;
            State state;
        };

        const field_tree tree = *held;
        metal::array<Branch, (children - 1U) * field_tree_levels + 1U> branches;
        branches[0] = {-INFINITY, tree.level_count << level_bit};
        const auto opened = [&](const Cursor cursor, const uint level, const uint index) __attribute__((always_inline)) {
            struct Sorted {
                float4 b;
                uint4 p;
            };

            const auto swap = [](const Sorted s, const float4 sb, const uint4 sp, const bool4 hi) -> Sorted {
                const bool4 take = metal::select(sb < s.b, s.b < sb, hi);
                return {metal::select(s.b, sb, take), metal::select(s.p, sp, take)};
            };
            const Sorted s0{bound(nodes()[tree.first_node[level - 1U] + index]), (((level - 1U) << level_bit) | (children * index)) + uint4(0U, 1U, 2U, 3U)};
            const Sorted s1 = swap(s0, float4(s0.b.y, s0.b.x, s0.b.w, s0.b.z), uint4(s0.p.y, s0.p.x, s0.p.w, s0.p.z), bool4(true, false, true, false));
            const Sorted s2 = swap(s1, float4(s1.b.z, s1.b.w, s1.b.x, s1.b.y), uint4(s1.p.z, s1.p.w, s1.p.x, s1.p.y), bool4(true, true, false, false));
            const Sorted next = swap(s2, float4(s2.b.x, s2.b.z, s2.b.y, s2.b.w), uint4(s2.p.x, s2.p.z, s2.p.y, s2.p.w), bool4(true, true, false, false));
            const float most = limit(cursor.state);
            const uint waiting = fold(Steps<children>(), cursor.waiting, [&](const uint at, const uint depth) {
                const bool reached = next.b[at] < most;
                reached ? void(branches[depth] = Branch{next.b[at], next.p[at]}) : void();
                return depth + uint(reached);
            });
            return Cursor{waiting, cursor.state};
        };
        const auto popped = [&](const Cursor cursor) __attribute__((always_inline)) {
            const Cursor rest{cursor.waiting - 1U, cursor.state};
            const Branch branch = branches[rest.waiting];
            const uint level = branch.place >> level_bit;
            const uint index = metal::extract_bits(branch.place, 0U, level_bit);
            const auto visited = [&]() __attribute__((always_inline)) { return Cursor{rest.waiting, step(leaves()[index], index, cursor.state)}; };
            return branch.bound >= limit(cursor.state) ? rest : level > 0U ? opened(rest, level, index) : visited();
        };
        return fold(
            Steps<2U * field_tree_leaf_limit>(tree.node_count + tree.leaf_count),
            Cursor{uint(tree.level_count > 0U), start},
            [&](const uint, const Cursor cursor) __attribute__((always_inline)) { return cursor.waiting > 0U ? popped(cursor) : cursor; },
            [](const Cursor& cursor) { return cursor.waiting > 0U; })
            .state;
    }

    auto apart(const device field_tree_node& node, const float3 point, const float body = 0.0F) const -> float4 {
        const auto squared = [&](const uint axis) {
            const float at = point[axis];
            const float4 gap = metal::max3(float4(node.low[axis]) - at, at - float4(node.high[axis]), float4(0.0F));
            return gap * gap;
        };
        return metal::sqrt(squared(0U) + squared(1U) + squared(2U)) - body * float4(node.width);
    }

    auto preferred(
        const float3 point, const field_tree_leaf& leaf, const thread Space_arc& arc, const float3 at, const float gone, const float3 up, const Path_place place, const Path_place best) const
        -> Path_place {
        constexpr float rounding = 0x1p-20F;
        const float seam = held->seam;
        const field_tree_leaf rival = leaves()[best.leaf];
        const Space_arc other = Space_arc::of(rival);
        const float apart = metal::distance(at, other.at(best.parameter, point).position);
        const bool own = held->waypoint_count > 0U || leaf.source == rival.source;
        const bool joined = apart <= seam;
        const bool closer = place.distance < best.distance;
        const auto leaner = [&] {
            const float lead = best.leaning - place.leaning;
            const bool tied = !joined || metal::abs(lead) * gone <= apart + rounding * gone;
            const bool shared = !own && (joined || metal::max(place.leaning, best.leaning) == 0.0F) && place.side != best.side;
            return (!tied ? lead > 0.0F : shared ? place.side < best.side : closer) ? place : best;
        };
        const auto cornered = [&] {
            const Path_end one = Path_end::of(arc, place.parameter, point);
            const Path_end two = Path_end::of(other, best.parameter, point);
            const auto turn = [&](const float3 from, const float3 to) { return metal::dot(metal::cross(from, to), up); };
            const float2 reaches(metal::length(one.reach), metal::length(two.reach));
            const float2 shares = safe_div(float2(metal::min(reaches.x, reaches.y)), reaches);
            const float opening = safe_div(turn(one.reach, two.reach), metal::max(reaches.x, reaches.y));
            const float2 bends = 0.25F * safe_div(shares * shares * float2(turn(one.reach, one.far), turn(two.reach, two.far)), reaches);
            const float2 aside = safe_div(float2(turn(one.reach, one.place), turn(two.reach, two.place)), reaches);
            const auto parted = [&] { return (aside.x < 0.0F ? opening < 0.0F : opening > 0.0F) ? place : best; };
            const auto along = [&] {
                const float side = aside.x + aside.y < 0.0F ? -1.0F : 1.0F;
                const float spread = opening + bends.y - bends.x;
                const float offset = safe_div(turn(two.reach, two.place - one.place), reaches.y);
                const float lead = side * (own ? spread + offset : metal::abs(spread) > seam ? spread : 0.0F);
                const bool first = lead != 0.0F ? lead > 0.0F : own ? closer : side * one.onward < side * two.onward;
                return with<&Path_place::side>(first ? place : best, side * (first ? one : two).onward);
            };
            return metal::abs(opening) <= seam && metal::dot(one.reach, two.reach) > 0.0F ? along() : aside.x * aside.y > 0.0F ? parted() : leaner();
        };
        return joined && place.ended() && best.ended() && metal::any(up != 0.0F) ? cornered() : leaner();
    }

    MEANING("Whether a piece was drawn on another side of the body than the one that looks out this way") auto turned_away(const field_tree_leaf leaf, const float3 outward) const -> bool {
        const float3 up = facing(leaf, 0.5F * (leaf.shares.x + leaf.shares.y));
        return metal::any(up != 0.0F) && metal::dot(up, outward) <= 0x1p-10F;
    }

    auto nearer(const float3 point, const Path_search search, const field_tree_leaf& leaf, const uint index, const Path_place best) const -> Path_place {
        const auto met = [&] {
            const float seam = held->seam;
            const Space_arc arc = Space_arc::of(leaf);
            const float t = arc.closest(point);
            const Quadratic_sample<float3> place = arc.at(t, point);
            const float gone = metal::length(place.position);
            const float distance = gone - search.body * metal::mix(leaf.widths.x, leaf.widths.y, t);
            const float gap = distance - best.distance;
            const auto compared = [&] {
                const float3 up = facing(leaf, metal::mix(leaf.shares.x, leaf.shares.y, t));
                const float3 heading = arc.heading(place.tangent);
                const Path_place reached{distance, 0.0F, metal::sign(metal::dot(metal::cross(heading, place.position), up)), t, index};
                const Path_place found = reached.ended() ? with<&Path_place::leaning>(reached, safe_div(metal::abs(metal::dot(heading, place.position)), gone)) : reached;
                return best.found() && metal::abs(gap) <= seam ? preferred(point, leaf, arc, place.position, gone, up, found, best) : gap < 0.0F ? found : best;
            };
            return gap <= seam ? compared() : best;
        };
        return leaf.source == field_none || (metal::any(search.facing != 0.0F) && turned_away(leaf, search.facing)) ? best : met();
    }

    auto nearest(const float3 point, const Path_search search, const Path_place start) const -> Path_place {
        const float seam = held->seam;
        return walked(
            start,
            [&](const device field_tree_node& node) { return apart(node, point, search.body); },
            [&](const Path_place best) { return best.distance + seam; },
            [&](const field_tree_leaf leaf, const uint index, const Path_place best) { return nearer(point, search, leaf, index, best); });
    }

    auto answer(const float3 point, const Path_place place) const -> field_nearest {
        const auto found = [&] {
            const field_tree_leaf leaf = leaves()[place.leaf];
            const Space_arc arc = Space_arc::of(leaf);
            const Quadratic_sample<float3> at = arc.at(place.parameter, point);
            const float3 heading = arc.heading(at.tangent);
            const float traveled = arc.traveled(place.parameter);
            const float share = metal::mix(leaf.shares.x, leaf.shares.y, traveled);
            const float apart = metal::length(at.position);
            const float3 right = safe_normalize(metal::cross(heading, facing(leaf, share)));
            const bool beside = apart > held->seam || metal::all(right == 0.0F);
            const float3 direction = beside ? (place.side < 0.0F ? at.position : -at.position) * safe_div(1.0F, apart) : right;
            return field_nearest{
                packed_float3(direction),
                place.side < 0.0F ? -apart : apart,
                packed_float3(heading),
                metal::mix(leaf.start_along, leaf.end_along, traveled),
                metal::mix(leaf.widths.x, leaf.widths.y, traveled),
                across_waypoints(
                    leaf, [share](const field_waypoint from, const field_waypoint to) { return metal::mix(from.pressure, to.pressure, share); }, 0.0F),
                share,
                leaf.source,
                leaf.contour
            };
        };
        return place.found() ? found() : field_nearest{packed_float3(0.0F), place.distance, packed_float3(0.0F), 0.0F, 0.0F, 0.0F, 0.0F, field_none, field_none};
    }

    MEANING("Change of half width and of pressure in a unit of the way, at a place that was found") auto swelling(const Path_place place) const -> float2 {
        const field_tree_leaf leaf = leaves()[place.leaf];
        const auto rate = [span = leaf.shares.y - leaf.shares.x](const field_waypoint from, const field_waypoint to) { return (to.pressure - from.pressure) * span; };
        return safe_div(float2(leaf.widths.y - leaf.widths.x, across_waypoints(leaf, rate, 0.0F)), float2(leaf.end_along - leaf.start_along));
    }
};

struct Stroke_place {
    float3 point MEANING("Point asked about, in the copy of the tile the stroke found lies in");
    Path_place place;
};

struct Drawn_stroke {
    Dual<2> edge MEANING("Units past the edge of what is drawn, below 0 inside it") = INFINITY;
    Dual<2> across MEANING("Units from the line to its right") = 0.0F;
    Dual<2> along = 0.0F;
    Dual<2> breadth MEANING("Half the width of the stroke, infinite for what a closed one encloses") = INFINITY;
    Dual<2> pressure = 1.0F;
    float upright MEANING("Cosine between the way out of the body here and where it was drawn, 1 for a stroke drawn on no surface") = 1.0F;
    Stroke_place seen{};
    field_nearest line{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto field_stroke::tree() const -> Path_tree { return {reinterpret_cast<const device field_tree*>(waypoints.first)}; }

[[gnu::always_inline]] inline auto field_stroke::drawn(const Path_tree tree, const Surface_location& at, const float within) const -> Drawn_stroke {
    const bool enclosing = enclosed != 0U;
    const float2 repeat(period);
    const bool2 repeated = repeat > 0.0F;
    const float2 cell = metal::select(at.point.xy, at.point.xy - repeat * metal::floor(at.point.xy / repeat), repeated);
    const float3 outward = at.normal();
    const Path_search search{enclosing ? INFINITY : within, width, outward};
    const Stroke_place seen = over_neighbors(repeated, Stroke_place{float3(cell, at.point.z), Path_place::beyond(search.reach)}, [&](const int2 step, const Stroke_place held) {
        const float3 point(cell + float2(step) * repeat, at.point.z);
        const Path_place place = tree.nearest(point, search, Path_place::beyond(held.place.distance));
        return place.found() ? Stroke_place{point, place} : held;
    });
    const auto found = [&]() __attribute__((always_inline)) -> Drawn_stroke {
        const field_nearest line = tree.answer(seen.point, seen.place);
        const float2 change = tree.swelling(seen.place);
        const float2 run = at.differential(float3(line.heading));
        const Dual<2> across(line.distance, at.differential(float3(line.direction)));
        const Dual<2> half_width(width * line.width, (width * change.x) * run);
        const float3 up = safe_normalize(tree.facing(tree.leaves()[seen.place.leaf], line.share));
        return {
            .edge = enclosing ? across : abs(across) - half_width,
            .across = across,
            .along = Dual<2>(line.along, run),
            .breadth = enclosing ? Dual<2>(INFINITY) : half_width,
            .pressure = Dual<2>(line.pressure, change.y * run),
            .upright = metal::any(up != 0.0F) && metal::any(outward != 0.0F) ? metal::saturate(metal::dot(up, outward)) : 1.0F,
            .seen = seen,
            .line = line
        };
    };
    return seen.place.found() ? found() : Drawn_stroke{.edge = within, .seen = seen};
}

template <typename Read>
[[gnu::always_inline]] inline auto field_stroke::operator()(const Field_site at, const Read read) const -> Field_sample {
    const Path_tree tree{reinterpret_cast<const device field_tree*>(read.rows(waypoints))};
    const bool shown = enclosed != 0U || width > 0.0F || tree.widest() <= 0.0F;
    const Field_sample empty(float4(reading == field_stroke_reading_place ? reach : 0.0F, 0.0F, 0.0F, 0.0F));
    const auto evaluated = [&]() __attribute__((always_inline)) {
        const Drawn_stroke stroke = drawn(tree, at.location(), reach);
        const auto answered = [&]() -> Field_sample {
            switch (reading) {
            case field_stroke_reading_place:
                return {min(stroke.edge, reach), stroke.along, stroke.pressure, max(min(safe_div(stroke.across, stroke.breadth), 1.0F), -1.0F)};
            case field_stroke_reading_extent: {
                const field_path_extent extent = tree.extents()[stroke.line.source];
                const float2 gap(stroke.line.along - extent.before.x, extent.after.x - stroke.line.along);
                const bool behind = gap.x <= gap.y;
                const float nearest = behind ? gap.x : gap.y;
                const bool cornered = nearest < extent.length;
                return {
                    Dual<2>(extent.length),
                    extent.length - stroke.along,
                    Dual<2>(cornered ? nearest : extent.length, stroke.along.slope * (cornered ? (behind ? 1.0F : -1.0F) : 0.0F)),
                    Dual<2>(cornered ? (behind ? extent.before.y : extent.after.y) : 0.0F)
                };
            }
            case field_stroke_reading_heading:
                return Field_sample(float4(float3(stroke.line.heading), float(stroke.line.contour)));
            }
        };
        return stroke.seen.place.found() ? answered() : empty;
    };
    return shown ? evaluated() : empty;
}

#endif
