#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#include "outlines.h" // IWYU pragma: export

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/strokes.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { vector_none MEMBER(vector_shape, absent_index) = ~0U, vector_curve_limit = 1U << 24U, vector_dash_limit = 1U << 16U };

#ifndef __METAL_VERSION__

enum : uint32_t { vector_marks_station_count = 18U };

#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [OUTLINES]

typedef struct vector_curve {
    packed_float2 start;
    packed_float2 start_control;
    packed_float2 end_control;
    packed_float2 end;
    float weight MEANING("Weight of both control points against the ends, 1 for a polynomial");
} vector_curve;

typedef struct vector_contour {
    uint32_t first_curve;
    uint32_t curve_count;
    uint32_t closed;
} vector_contour;

// --- [STROKES]

typedef enum __attribute__((enum_extensibility(closed))) vector_unit : uint16_t {
    vector_unit_user MEANING("In the path, before the transforms of the shape and its copies"),
    vector_unit_pixels,
    vector_unit_viewport_width,
    vector_unit_viewport_height,
    vector_unit_viewport_min,
    vector_unit_viewport_max,
    vector_unit_drawing MEANING("After the transforms of the shape and its copies, before the view")
} vector_unit;

typedef struct vector_stroke_length {
    float value;
    vector_unit unit;
} vector_stroke_length;

MEMBER(vector_stroke_length, pixelLength(self:in:)) static inline float vector_length_in_pixels(const vector_stroke_length length, const packed_float2 viewport) {
    switch (length.unit) {
    case vector_unit_user:
    case vector_unit_drawing:
    case vector_unit_pixels:
        return length.value;
    case vector_unit_viewport_width:
        return length.value * viewport.x;
    case vector_unit_viewport_height:
        return length.value * viewport.y;
    case vector_unit_viewport_min:
        return length.value * (viewport.x < viewport.y ? viewport.x : viewport.y);
    case vector_unit_viewport_max:
        return length.value * (viewport.x > viewport.y ? viewport.x : viewport.y);
    }
    return length.value;
}

typedef struct SUBJECT(form) vector_nib {
    float flattening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which the pen is narrower one way than the other, 0 for a round pen and 1 for an edge") USUAL(0.0F, 0.95F);
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction of its broad side, held to the page however the path turns, and to the screen on a ribbon")
        USUAL(-3.1415927F, 3.1415927F);
} vector_nib;

typedef struct SUBJECT(form) vector_tip {
    float offset PARAMETER(parameter_unit_drawing, -INFINITY, INFINITY, "Distance to the left of the path, shortened by a flat nib as the width is");
    vector_nib nib;
    packed_float2 taper PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Lengths over which the stroke grows from zero at its start and end") LANES("start", "end");
    packed_float2 bristles PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Width and longest reach of one bristle of a brushed cap") LANES("width", "length");
} vector_tip;

typedef struct SUBJECT(form) vector_station {
    float position MEANING("Share of the contour's length");
    float left PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Factor on the half width to the left");
    float right PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Factor on the half width to the right");
    vector_tip tip MEANING("Pen at this place, in the units of the stroke");
} vector_station;

typedef struct SUBJECT(form) vector_end {
    vector_cap cap;
    float reach MEANING("Farthest the line runs on straight past the end of its path");
    float stray PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that length by which one path can fall short of it, 0 where all lines run on alike");
    packed_float2 arrow MEANING("Half the width and half the length of an arrowhead whose tip is the end of the line, 0 for none") LANES("width", "length");
    float arrow_lean PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Side its tip lies to, seen along the line toward it, -1 over its right corner and 1 over its left");
} vector_end;

PROPERTY(vector_end, isPointed) static inline bool vector_end_pointed(const vector_end end) { return end.arrow.x > 0.0F && end.arrow.y > 0.0F; }

typedef struct SUBJECT(form) vector_stroke {
    float width MEANING("Broad side of a flat nib. All lengths of the stroke, its stations and dashes use its unit");
    float miter_limit PARAMETER(parameter_unit_one, 1.0F, 1000.0F, "Longest miter as a multiple of the width, a bevel beyond it");
    vector_tip tip;
    vector_end start;
    vector_end end;
    float dash_phase MEANING("Length into the pattern at which the path starts");
    float dash_fade MEANING("Length over which the ends of a dash fade on a ribbon. Outlines keep them sharp");
    uint32_t first_dash;
    uint32_t dash_count PARAMETER(parameter_unit_one, 0U, vector_dash_limit, "Lengths drawn and left out in turn, 0 for a solid stroke");
    uint32_t dash_fit MEANING("1 to stretch or shrink the whole pattern a little, so a path begins and ends with its first dash or dot and a closed one holds a whole number of patterns. "
                              "The phase then moves a closed path alone");
    uint32_t first_station;
    uint32_t station_count MEANING("Stations in ascending position. None draws with the stated tip throughout");
    vector_join join;
    vector_unit unit;
    float excursion MEANING("Largest reach across the stroke at a station, set by the drawing or by vector_stroke_excursion for ribbons");
} vector_stroke;

static_assert(sizeof(vector_curve) == 36U && alignof(vector_curve) == 4U);
static_assert(sizeof(vector_contour) == 12U && alignof(vector_contour) == 4U);
static_assert(sizeof(vector_stroke_length) == 8U && sizeof(vector_station) == 40U && alignof(vector_station) == 4U);
static_assert(sizeof(vector_nib) == 8U && sizeof(vector_tip) == 28U && sizeof(vector_end) == 24U && alignof(vector_end) == 4U);
static_assert(sizeof(vector_stroke) == 120U && alignof(vector_stroke) == 4U);
static_assert(__builtin_offsetof(vector_stroke, start) == 36U && __builtin_offsetof(vector_stroke, first_dash) == 92U);

#ifndef __METAL_VERSION__

// --- [PATHS]

typedef struct vector_outline {
    uint32_t curve_count;
    uint32_t contour_count;
} vector_outline;

// --- [CONTROLS]

typedef enum __attribute__((enum_extensibility(closed))) vector_driver : uint32_t {
    vector_driver_pressure = 1,
    vector_driver_tilt,
    vector_driver_azimuth,
    vector_driver_roll,
    vector_driver_speed,
    vector_driver_time,
    vector_driver_share,
    vector_driver_distance,
    vector_driver_remaining,
    vector_driver_heading,
    vector_driver_turn,
    vector_driver_values MEANING("Fields sampled at the hand, as a tone in a picture or the height of the paper"),
    vector_driver_length,
    vector_driver_draw MEANING("One draw for a whole path or bristle, from the first place and control row"),
    vector_driver_noise MEANING("One draw per sample, joined along the line")
} vector_driver;

typedef enum __attribute__((enum_extensibility(closed))) vector_target : uint32_t {
    vector_target_left = __builtin_offsetof(vector_station, left),
    vector_target_right = __builtin_offsetof(vector_station, right),
    vector_target_offset = __builtin_offsetof(vector_station, tip.offset),
    vector_target_flattening = __builtin_offsetof(vector_station, tip.nib.flattening),
    vector_target_angle = __builtin_offsetof(vector_station, tip.nib.angle),
    vector_target_start_taper = __builtin_offsetof(vector_station, tip.taper),
    vector_target_end_taper = __builtin_offsetof(vector_station, tip.taper) + sizeof(float),
    vector_target_bristle_width = __builtin_offsetof(vector_station, tip.bristles),
    vector_target_bristle_length = __builtin_offsetof(vector_station, tip.bristles) + sizeof(float)
} vector_target;

typedef struct SUBJECT(form) vector_load {
    float hairline PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Width in millimeters at the least load");
    float opening PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Millimeters the point opens per unit of load");
    packed_float2 range PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Loads at which the point starts and stops opening, in newtons for a nib or millimeters pressed for a brush");
} vector_load;

// --- [HANDS]

typedef struct SUBJECT(quality) vector_smoothing {
    float window PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time over which a place is averaged. 0, or samples without times, keep every place the hand was seen at") USUAL(0.0F, 0.4F);
    float trimmed PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of the places in the window that lie farthest out and are left out of the average") USUAL(0.0F, 0.4F);
    float returned PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wobble taken out that is given back") USUAL(0.0F, 0.5F);
    float corner PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Least turn that stays a corner. A half turn keeps none") USUAL(0.6F, 1.2F);
    float tolerance PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Farthest a curve lies from the smoothed hand");
    uint32_t closed MEANING("1 where the end joins the start");
} vector_smoothing;

typedef struct SUBJECT(variation) vector_hand {
    float unit PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Meters of paper for one unit of the paths");
    float duration PARAMETER(parameter_unit_second, 0.001F, 600.0F, "Time a straight line of 0.1 m takes") USUAL(0.2F, 0.5F);
    float lengthening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Power by which that time grows with the length. 1 draws at one speed, 0 in one time") USUAL(0.24F, 0.56F);
    float bending PARAMETER(
        parameter_unit_meter_per_second, 0.0F, 10.0F, "Speed in a steady bend of 1 mm radius, which grows with the radius to the power 2/3. 0 for a hand that keeps its speed in bends")
        USUAL(0.02F, 0.04F);
    float pace PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Speed along a straight line at the start and after each fifth of its time, against its peak") USUAL(0.1F, 1.0F)[6];
    float pressure PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Pressure of the line once the pen has settled");
    float pressure_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of that pressure from path to path, as a share of it") USUAL(0.09F, 0.3F);
    float landing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Pressure as the pen touches, as a share of the line's") USUAL(0.19F, 0.44F);
    float settling PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time until the pen presses in full") USUAL(0.0F, 0.2F);
    float lifting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Pressure as the pen leaves, as a share of the line's") USUAL(0.45F, 1.0F);
    float release PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time over which the pressure drops to it") USUAL(0.0F, 0.02F);
    float wavering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of the pressure within a line") USUAL(0.05F, 0.1F);
    float memory PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time after which that waver has forgotten itself") USUAL(0.05F, 0.07F);
    float bow PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Height of the arc a straight line bends into, as a share of its length") USUAL(0.0F, 0.011F);
    float wobble PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Deviation of the hand from its way, slow and fast together. A faster hand draws the same wobble longer") USUAL(0.0F, 0.00014F);
    float altitude PARAMETER(parameter_unit_radian, 0.0F, 1.5707964F, "Angle between the pen and the page") USUAL(0.89F, 1.08F);
    float azimuth PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction the pen leans in at the origin of the page") USUAL(-3.1415927F, 3.1415927F);
    float azimuth_drift PARAMETER(parameter_unit_one, -100.0F, 100.0F, "Radians by which that direction turns for each meter to the right") USUAL(0.0F, 1.48F);
    float sway PARAMETER(parameter_unit_radian, 0.0F, 1.0F, "Deviation of both angles within a line") USUAL(0.03F, 0.07F);
    float roll PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of the pen about its own length") USUAL(-3.1415927F, 3.1415927F);
    float twist PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Deviation of the roll within a line") USUAL(0.044F, 0.11F);
    uint32_t seed SEED("Another hand drawing the same paths. The seed of a path keeps its own line");
} vector_hand;

static_assert(sizeof(vector_smoothing) == 24U && alignof(vector_smoothing) == 4U);
static_assert(sizeof(vector_hand) == 108U && alignof(vector_hand) == 4U);

// --- [BLENDS]

typedef struct vector_path_blend {
    packed_float2 starts MEANING("Start on each contour as a share of its length. Closed contours wrap and open ones run from there to the end");
    float exponent MEANING("Power of the step fraction, above one to crowd the first path and below one to crowd the last");
    float spacing MEANING("Longest interval sampled along either contour in drawing units");
    uint32_t steps MEANING("Number of intermediate paths, excluding both originals");
} vector_path_blend;

// --- [CLEARANCE]

typedef struct vector_clearance {
    const packed_float4* _Nullable COUNTED_BY(count) pixels MEANING("Signed pixel distance in red as written by the distance pass, negative inside");
    size_t count;
    uint32_t width;
    packed_float3x2 frame MEANING("Places in the path to pixels, the first center at half a pixel");
    float gap MEANING("Pixels to leave between the contour and the outline");
} vector_clearance;

// --- [MARKS]

typedef struct vector_mark {
    packed_float2 place;
    packed_float2 tangent MEANING("Unit direction along the contour. Its left normal on a page is (y, -x)");
    float distance MEANING("Length along the contour in path units");
    uint32_t contour;
} vector_mark;

typedef enum __attribute__((enum_extensibility(closed))) vector_mark_site : uint32_t {
    vector_mark_site_side,
    vector_mark_site_start,
    vector_mark_site_end,
    vector_mark_site_outer,
    vector_mark_site_inner,
    vector_mark_site_branch,
    vector_mark_site_turning
} vector_mark_site;

typedef enum __attribute__((enum_extensibility(closed))) vector_mark_form : uint32_t { vector_mark_form_aligned, vector_mark_form_upright, vector_mark_form_bent } vector_mark_form;

typedef enum __attribute__((enum_extensibility(closed))) vector_mark_fit : uint32_t {
    vector_mark_fit_spaced,
    vector_mark_fit_stretch,
    vector_mark_fit_distribute,
    vector_mark_fit_once
} vector_mark_fit;

typedef enum __attribute__((enum_extensibility(closed))) vector_mark_origin : uint32_t { vector_mark_origin_start, vector_mark_origin_middle, vector_mark_origin_end } vector_mark_origin;

typedef enum __attribute__((enum_extensibility(closed))) vector_mark_crossing : uint32_t { vector_mark_crossing_higher, vector_mark_crossing_sum, vector_mark_crossing_top } vector_mark_crossing;

typedef struct vector_pattern_station {
    float position MEANING("Fraction of contour length in increasing order");
    float size MEANING("Factor on the width, also the width an end piece inherits");
    float spacing MEANING("Factor on the spacing");
    float scatter MEANING("Displacement to the right in drawing units");
    float turn MEANING("Added rotation in radians");
    uint32_t branch MEANING("A strand leaves the contour at this station");
} vector_pattern_station;

typedef struct vector_pattern {
    float spacing MEANING("Distance between marks in path units");
    float width MEANING("Size of one artwork unit in path units");
    float scatter MEANING("Distance to the right in path units");
    float turn MEANING("Rotation in radians");
    float angle MEANING("Accumulated turn per mark in radians for the turning site");
    packed_float2 stretch MEANING("Interval of the artwork that takes changes of length, in fractions from left to right. An empty interval stretches all");
    packed_float2 up MEANING("Up on the page for rigid marks. Zero allows either way up");
    float flatness MEANING("Deviation in drawing units for fitting the artwork to the path");
    vector_mark_site site;
    vector_mark_form form MEANING("Along the tangent, fixed to the page or bent around the path");
    vector_mark_fit fit;
    vector_mark_origin origin;
    vector_join join;
    uint16_t restart MEANING("Start a new run at every corner. Angles under 45 degrees always start a new run");
    uint32_t alternate MEANING("Change the side of the scatter on alternate marks");
    uint32_t mirror MEANING("Reflect alternate marks about their length");
    uint32_t whole MEANING("Omit any mark a run would cut");
    uint32_t separate MEANING("Give each mark its own path, otherwise draw all in one ink");
    vector_mark_crossing crossing MEANING("At a crossing take the higher contribution, add them or lay the later mark on top");
} vector_pattern;

// --- [HATCHES]

typedef struct SUBJECT(pattern) vector_hatch {
    shading_hatch_family family
        MEANING("Direction, spacing and dashes of the lines. Unevenness moves a whole line and leaning turns it, dashed and solid ones too. The stroke that draws them states their "
                "width, pressure and tone");
    float drift PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Deviation of a slow turn that builds over ten lines") USUAL(0.0F, 0.044F);
    packed_float2 clearance PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Distance by which a line stops short of the edge at its start and at its end");
    packed_float2 scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of its start and of its end from there, as a share of its length. Without any the tips draw a second outline")
        USUAL(0.0F, 0.11F);
    float bow PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Height of the arc a line bends into, as a share of its length") USUAL(0.0F, 0.012F);
    float same_side PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the lines that bend to one side, 0.5 for as many to the other") USUAL(0.7F, 1.0F);
    float joined PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the solid lines from which the pen goes on into the next, turning back at the edge. 0 lifts it after each, 1 draws one zigzag");
    float rounding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roundness of those turns, 0 for a sharp one and 1 for a half circle, which passes the edge by half a gap");
    uint32_t seed SEED("Which lines stray, and how");
    double start MEANING("Where the pattern truly starts, seen from the place the area is measured from, so a hatch on a large site matches its view")[2];
} vector_hatch;

static_assert(sizeof(vector_hatch) == sizeof(shading_hatch_family) + 60U && alignof(vector_hatch) == 8U);

// --- [AREAS]

typedef struct vector_area {
    packed_float2 middle MEANING("Center of the area");
    packed_float2 along MEANING("Unit direction in which it spreads farthest, 1, 0 where it spreads alike in all");
    packed_float2 size MEANING("Length and width of the rectangle with the same spread");
    float covered MEANING("Square units of the paths, holes left out. 0 for a path that encloses nothing");
} vector_area;

static_assert(sizeof(vector_area) == 28U && alignof(vector_area) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __cplusplus
extern "C" {
#endif

// --- [PATHS]

[[gnu::nothrow]] MEANING("Turns verbs into curves joined end to end and the contours they form, and returns how many of each there are. Null arrays only count. contours_before has a place for "
                         "each path and one more, and receives the contours of all paths before it. No path at all comes back where the verbs do not take exactly the points and weights given, "
                         "one draws before its path has moved, or a weight is not a finite number above 0") vector_outline
vector_paths_outline(vector_paths paths, vector_curve* _Nullable curves, vector_contour* _Nullable contours, uint32_t* _Nullable contours_before);

#pragma clang assume_nonnull begin

// --- [CONTROLS]

[[gnu::nothrow]] MEANING("Width in millimeters at a load in the measure of the tool") float vector_load_width(vector_load tool, float load);

[[gnu::nothrow]] MEANING("Samples a stroke once, including the places it crosses response knots. The field of each control is a vector_driver. Its offset and lanes name consecutive floats of "
                         "vector_station after position, beginning at the stated byte offset. Repeated answers for one number multiply. A null destination asks for the count") size_t
vector_controls(vector_tip tip,
    const vector_pen_sample* _Nullable COUNTED_BY(sample_count) samples,
    size_t sample_count,
    const field_control* _Nullable COUNTED_BY(control_count) controls,
    size_t control_count,
    vector_station* _Nullable stations);

[[gnu::nothrow]] MEANING("Largest half width and offset with bristles across the stations, starting at the first row given") float vector_stroke_excursion(
    float width, const vector_station* _Nullable COUNTED_BY(count) stations, size_t count);

[[gnu::nothrow]] MEANING("Reach including ends and joins, in pixels for viewport lengths and in the unit stated for drawing and path lengths") float vector_stroke_margin(
    vector_stroke stroke, packed_float2 viewport);

// --- [HANDS]

[[gnu::nothrow]] MEANING("Turns the places a hand was seen at into one path of curves and returns the bytes that takes. Storage of that size, aligned to 8 bytes, starts with the vector_paths made. "
                         "Corners stay corners whatever the window. The samples come back on the path, at their distance along it, with their pressure, angles and time") size_t
vector_paths_fit(
    const vector_pen_sample* COUNTED_BY(count) samples, size_t count, const vector_smoothing* smoothing, void* _Nullable SIZED_BY(size) storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Draws paths as a hand would and returns the bytes that takes, in storage laid out as above. Every contour gets a time from its length and its bends, and samples of "
                         "pressure and angles from that time. With bow or wobble the paths stray as the hand does, and without either they keep their own curves") size_t
vector_paths_draw_by_hand(const vector_paths* paths, const vector_hand* hand, void* _Nullable SIZED_BY(size) storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Measures the hand that drew strokes from their samples as they were recorded, a vector_path for each stroke whose verbs are not read. usual states the unit, and what the "
                         "strokes do not show stays as it says. Straight strokes show the time, the pace, the bow and the wobble, bent ones without a corner the speed in a bend") vector_hand
vector_hand_measured(vector_hand usual, vector_paths strokes, vector_smoothing smoothing);

// --- [BLENDS]

[[gnu::nothrow]] MEANING("Pairs contours in order by distance along them, keeping the corners of both. Returns the storage for vector_paths, one path per step") size_t vector_paths_blend(
    const vector_paths* from, const vector_paths* to, vector_path_blend blend, void* _Nullable SIZED_BY(size) storage, size_t size, scheduling_refusal* _Nullable refusal);

// --- [CLEARANCE]

[[gnu::nothrow]] MEANING("Stops and resumes each contour at the requested clearance. Each surviving run is a path. Open ends on the same side of a closed seam stay joined") size_t vector_paths_clear(
    const vector_paths* paths, vector_clearance clearance, void* _Nullable SIZED_BY(size) storage, size_t size, scheduling_refusal* _Nullable refusal);

// --- [MARKS]

[[gnu::nothrow]] MEANING("Places the marks of a pattern along each contour in drawing order, with a single mark at a closed seam. A null destination asks for the count") size_t vector_marks(
    vector_paths paths, vector_pattern pattern, const vector_pattern_station* _Nullable COUNTED_BY(count) stations, size_t count, vector_mark* _Nullable marks);

[[gnu::nothrow]] MEANING("Draws a row of artwork on each contour. One path per alternative figure, one unit across the strand, increasing x along the strand and y to the right. The origin anchors a "
                         "rigid mark, the left and right bounds a stretched one. Returns the storage for vector_paths") size_t
vector_paths_pattern(const vector_paths* paths,
    const vector_paths* figures,
    const vector_pattern* pattern,
    const vector_pattern_station* _Nullable COUNTED_BY(count) stations,
    size_t count,
    void* _Nullable SIZED_BY(size) storage,
    size_t size,
    scheduling_refusal* _Nullable refusal);

// --- [HATCHES]

[[gnu::nothrow]] MEANING("Covers an area with ruled families and returns the bytes that takes. Storage of that size, aligned to 8 bytes, starts with the vector_paths made. Every line is a path that "
                         "ends on the outline, one contour for each of its dashes, and a dot is a contour without length. Dashes count from the origin of the family, so they line up from row to "
                         "row and from area to area. All lines run one way, but for those a pen draws to and fro as one path") size_t
vector_paths_hatch(const vector_hatch* _Nullable COUNTED_BY(count) hatches,
    size_t count,
    const vector_paths* area,
    vector_fill_rule rule,
    void* _Nullable SIZED_BY(size) storage,
    size_t size,
    scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Fills vector_marks_station_count rows for the station_count of the stroke that draws a hatch, so each loose line presses and tapers as the marks of its family do where "
                         "they shade") void
vector_marks_stations(shading_stroke_marks marks, vector_station* stations);

// --- [AREAS]

[[gnu::nothrow]] MEANING("Writes the edges of the area each path encloses as a field_tree and returns the bytes that takes, in the units of the paths. Edges buried in the area of their own path "
                         "are left out, holes count as outside, and source is the path. Paths may touch, but an edge in the area of another path stays. An edge leaves its curve by flatness at "
                         "most, 0 for the finest a tree holds. areas receives a row for each path") size_t
vector_paths_areas(
    const vector_paths* paths, vector_fill_rule rule, float flatness, vector_area* _Nullable areas, void* _Nullable SIZED_BY(size) storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif
