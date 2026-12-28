#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/vectors.h"

#ifndef __METAL_VERSION__
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#include "graphics/shading/fields/strokes.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { vector_none = ~0U, vector_pixel_steps = 1U << 11U, vector_curve_limit = 1U << 24U, vector_curve_pieces = 1U << 20U, vector_dash_limit = 1U << 16U };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [OUTLINES]

typedef enum __attribute__((enum_extensibility(closed))) vector_fill_rule : uint16_t {
    vector_fill_rule_nonzero,
    vector_fill_rule_evenodd,
    vector_fill_rule_nonoverlapping MEANING("The outlines never overlap, so coverage is the winding itself and no sample is taken")
} vector_fill_rule;

typedef enum __attribute__((enum_extensibility(closed))) vector_verb : uint8_t {
    vector_verb_move MEANING("A point, where a contour starts"),
    vector_verb_line MEANING("A point"),
    vector_verb_quadratic MEANING("A control point and an end"),
    vector_verb_cubic MEANING("Two control points and an end"),
    vector_verb_conic MEANING("A control point and an end, with a weight. The weight cos(a / 2) draws a circular arc of angle a"),
    vector_verb_close MEANING("No point. A stroke joins the end to the start. Fills close every contour")
} vector_verb;

typedef struct vector_path {
    uint32_t verb_count MEANING("Verbs of this path, which follow those of the path before it");
    uint32_t sample_count MEANING("Pen samples of this path, 0 where no hand was recorded");
    uint32_t seed MEANING("Random draws that stay with the path");
    uint32_t revision MEANING("Raised by the caller when the path changes, so an update compares no points");
} vector_path;

typedef struct SUBJECT(form) vector_pen_sample {
    float distance MEANING("Distance along the path, which counts on through its contours");
    float pressure PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Pressure of the hand");
    float altitude PARAMETER(parameter_unit_radian, 0.0F, 1.5707964F, "Angle between the pen and the page, a quarter turn upright");
    float azimuth PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction the pen leans in, on the page");
    float roll PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn of the pen about its own length");
    float time PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time since the pen came down");
    packed_float4 values MEANING("Four numbers whose meaning the caller gives");
} vector_pen_sample;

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

typedef struct vector_span {
    float distance MEANING("Length of the contour before this curve");
    float whole MEANING("Length of the contour");
    uint32_t contour;
    uint32_t previous MEANING("Curve of some length before this one along the contour, vector_none where there is none");
    uint32_t next MEANING("Curve of some length after this one along the contour, vector_none where there is none");
} vector_span;

typedef struct vector_arc {
    packed_float2 start;
    packed_float2 control;
    packed_float2 end;
    uint32_t placed MEANING("Placed shape it belongs to");
} vector_arc;

typedef struct vector_run {
    uint32_t contour;
    packed_float2 along MEANING("Distance along the contour where an arc of the middle of a stroke begins and where it ends, in units of the stroke");
    packed_float2 half_width MEANING("Half the width of the line there, square to it, in pixels, and below 0 in a view that mirrors it");
    packed_float2 pressure MEANING("Share the line has there of the width stated");
} vector_run;

typedef struct vector_piece {
    uint32_t placed;
    uint32_t curve;
    uint32_t dash MEANING("Number of the dash along its contour, 0 for a fill or a solid stroke and vector_none for an arrowhead, at the start of the contour where the piece lies at 0");
    float start MEANING("Distance along the contour, minus infinity where the line runs on over the seam of a closed path");
    float end MEANING("Distance along the contour, infinity where the line runs on over the seam");
} vector_piece;

// --- [STROKES]

typedef enum __attribute__((enum_extensibility(closed))) vector_cap : uint32_t { vector_cap_butt, vector_cap_square, vector_cap_round, vector_cap_brushed } vector_cap;

typedef enum __attribute__((enum_extensibility(closed))) vector_join : uint16_t { vector_join_miter, vector_join_round, vector_join_bevel } vector_join;

typedef enum __attribute__((enum_extensibility(closed))) vector_width_space : uint16_t { vector_width_space_path, vector_width_space_pixels } vector_width_space;

typedef struct SUBJECT(form) vector_width {
    float position MEANING("Share of the contour's length");
    float left PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Half width on the left, 1 at the stroke's own width");
    float right PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Half width on the right, 1 at the stroke's own width");
} vector_width;

typedef struct SUBJECT(form) vector_nib {
    float flattening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which the pen is narrower one way than the other, 0 for a round pen and 1 for an edge") USUAL(0.0F, 0.95F);
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction of its broad side, held to the page however the path turns, and to the screen on a ribbon");
} vector_nib;

typedef struct SUBJECT(form) vector_end {
    vector_cap cap;
    float taper MEANING("Length over which the width grows from 0 at this end");
    float reach MEANING("Farthest the line runs on straight past the end of its path");
    float stray PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that length by which one path can fall short of it, 0 where all lines run on alike");
    packed_float2 arrow MEANING("Half the width and half the length of an arrowhead whose tip is the end of the line, 0 for none") LANES("width", "length");
    float arrow_lean PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Side its tip lies to, seen along the line toward it, -1 over its right corner and 1 over its left");
} vector_end;

typedef struct SUBJECT(form) vector_stroke {
    float width MEANING("Lengths of a stroke are units of the path or pixels, as its space says. The broad side of a flat nib");
    float offset MEANING("Distance of the stroke's middle from the path, positive on its left. A flat nib shortens it as it does the width");
    float miter_limit PARAMETER(parameter_unit_one, 1.0F, 1000.0F, "Longest miter as a multiple of the width, a bevel beyond it");
    vector_nib nib;
    vector_end start;
    vector_end end;
    float bristle_width MEANING("Width of one bristle of a brushed cap");
    float bristle_length MEANING("Longest reach of a bristle past the end");
    float dash_phase MEANING("Length into the pattern at which the path starts");
    float dash_fade MEANING("Length over which the ends of a dash fade on a ribbon. Outlines keep them sharp");
    uint32_t first_dash;
    uint32_t dash_count MEANING("Lengths drawn and left out in turn, at most vector_dash_limit, 0 for a solid stroke");
    uint32_t dash_fit MEANING("1 to stretch or shrink the whole pattern a little, so a path begins and ends with its first dash or dot and a closed one holds a whole number of patterns. "
                              "The phase then moves a closed path alone");
    uint32_t first_width;
    uint32_t width_count MEANING("Entries of the width profile, ascending in position, 0 for an even width");
    vector_join join;
    vector_width_space space;
} vector_stroke;

static_assert(sizeof(vector_verb) == 1U && sizeof(vector_path) == 16U && alignof(vector_path) == 4U);
static_assert(sizeof(vector_pen_sample) == 40U && alignof(vector_pen_sample) == 4U && __builtin_offsetof(vector_pen_sample, values) == 24U);
static_assert(sizeof(vector_curve) == 36U && alignof(vector_curve) == 4U);
static_assert(sizeof(vector_contour) == 12U && alignof(vector_contour) == 4U);
static_assert(sizeof(vector_span) == 20U && alignof(vector_span) == 4U);
static_assert(sizeof(vector_piece) == 20U && alignof(vector_piece) == 4U);
static_assert(sizeof(vector_arc) == 28U && alignof(vector_arc) == 4U);
static_assert(sizeof(vector_width) == 12U && alignof(vector_width) == 4U);
static_assert(sizeof(vector_run) == 28U && alignof(vector_run) == 4U);
static_assert(sizeof(vector_nib) == 8U && sizeof(vector_end) == 28U && alignof(vector_end) == 4U);
static_assert(sizeof(vector_stroke) == 116U && alignof(vector_stroke) == 4U);
static_assert(__builtin_offsetof(vector_stroke, start) == 20U && __builtin_offsetof(vector_stroke, first_dash) == 92U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline float vector_end_reach(const vector_end end, const float line) {
    const float arrow = 2.0F * (end.arrow[0] + end.arrow[1]);
    return end.reach + (line > arrow ? line : arrow);
}

static inline float vector_stroke_reach(const vector_stroke stroke) {
    const float square = 1.41421356F;
    const float corner = stroke.join == vector_join_miter && stroke.miter_limit > square ? stroke.miter_limit : square;
    const float line = ((stroke.offset < 0.0F ? -stroke.offset : stroke.offset) + 0.5F * stroke.width) * corner + stroke.bristle_length;
    const float start = vector_end_reach(stroke.start, line);
    const float end = vector_end_reach(stroke.end, line);
    return start > end ? start : end;
}

static inline bool vector_stroke_measured(const vector_stroke stroke) { return stroke.dash_count != 0U || stroke.width_count != 0U || stroke.start.taper > 0.0F || stroke.end.taper > 0.0F; }

#ifndef __METAL_VERSION__

#if __STDC_HOSTED__

// --- [CURVES]

static inline vector_curve vector_cubic(const simd_float2 start, const simd_float2 start_control, const simd_float2 end_control, const simd_float2 end) {
    const vector_curve curve = {{start.x, start.y}, {start_control.x, start_control.y}, {end_control.x, end_control.y}, {end.x, end.y}, 1.0F};
    return curve;
}

static inline vector_curve vector_quadratic(const simd_float2 start, const simd_float2 control, const simd_float2 end) {
    return vector_cubic(start, start + (control - start) * (2.0F / 3.0F), end + (control - end) * (2.0F / 3.0F), end);
}

static inline vector_curve vector_conic(const simd_float2 start, const simd_float2 control, const simd_float2 end, const float weight) {
    const float share = 1.0F / (1.0F + 2.0F * weight);
    vector_curve curve = vector_cubic(start, share * start + (2.0F * weight * share) * control, share * end + (2.0F * weight * share) * control, end);
    curve.weight = (1.0F + 2.0F * weight) / 3.0F;
    return curve;
}

static inline vector_curve vector_line(const simd_float2 start, const simd_float2 end) { return vector_cubic(start, start + (end - start) / 3.0F, end + (start - end) / 3.0F, end); }

#endif

// --- [PATHS]

typedef struct vector_paths {
    const vector_path* _Nullable paths;
    size_t path_count;
    const vector_verb* _Nullable verbs;
    size_t verb_count;
    const packed_float2* _Nullable points;
    size_t point_count;
    const float* _Nullable weights MEANING("One for each conic");
    size_t weight_count;
    const vector_pen_sample* _Nullable samples;
    size_t sample_count;
} vector_paths;

typedef struct vector_outline {
    uint32_t curve_count;
    uint32_t contour_count;
} vector_outline;

#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Turns verbs into curves joined end to end and the contours they form, and returns how many of each there are. Null arrays only count. contours_before has a place for "
                         "each path and one more, and receives the contours of all paths before it. No path at all comes back where the verbs do not take exactly the points and weights given, "
                         "one draws before its path has moved, or a weight is not a finite number above 0")
vector_outline vector_paths_outline(vector_paths paths, vector_curve* _Nullable curves, vector_contour* _Nullable contours, uint32_t* _Nullable contours_before);

// --- [LENGTHS]

[[gnu::nothrow]] MEANING("Fills a span for each curve of the contours from the first one named, lengths in the units the transform leads to. Spans start at the first curve of that "
                         "contour") void
vector_paths_measure(const vector_curve* _Nullable curves,
    uint32_t curve_count,
    const vector_contour* _Nullable contours,
    uint32_t contour_count,
    uint32_t first_contour,
    metal_packed_float3x3 transform,
    vector_span* _Nullable spans);

#pragma clang assume_nonnull begin

// --- [HANDS]

typedef struct SUBJECT(quality) vector_smoothing {
    float window PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time over which a place is averaged. 0 keeps every place the hand was seen at. It needs the times of the samples") USUAL(0.0F, 0.4F);
    float trimmed PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of the places in the window that lie farthest out and are left out of the average") USUAL(0.0F, 0.4F);
    float returned PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wobble taken out that is given back") USUAL(0.0F, 0.5F);
    float corner PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Least turn that stays a corner. A half turn keeps none") USUAL(0.6F, 1.2F);
    float tolerance PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Farthest a curve lies from the smoothed hand");
    uint32_t closed MEANING("1 where the end joins the start");
} vector_smoothing;

typedef struct SUBJECT(variation) vector_hand {
    float unit PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Meters of paper for one unit of the paths");
    float duration PARAMETER(parameter_unit_second, 0.0F, 600.0F, "Time a straight line of 0.1 m takes") USUAL(0.2F, 0.5F);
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
    float azimuth PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction the pen leans in at the origin of the page");
    float azimuth_drift PARAMETER(parameter_unit_one, -100.0F, 100.0F, "Radians by which that direction turns for each meter to the right") USUAL(0.0F, 1.48F);
    float sway PARAMETER(parameter_unit_radian, 0.0F, 1.0F, "Deviation of both angles within a line") USUAL(0.03F, 0.07F);
    float roll PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn of the pen about its own length");
    float twist PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Deviation of the roll within a line") USUAL(0.044F, 0.11F);
    uint32_t seed SEED("Another hand drawing the same paths. The seed of a path keeps its own line");
} vector_hand;

static_assert(sizeof(vector_smoothing) == 24U && alignof(vector_smoothing) == 4U);
static_assert(sizeof(vector_hand) == 108U && alignof(vector_hand) == 4U);

[[gnu::nothrow]] MEANING("Turns the places a hand was seen at into one path of curves and returns the bytes that takes. Storage of that size, aligned to 8 bytes, starts with the vector_paths made. "
                         "Corners stay corners whatever the window. Samples are null, or one for each point, and come back with their pressure, angles and time at their distance along the "
                         "path") size_t
vector_paths_fit(const packed_float2* points,
    const vector_pen_sample* _Nullable samples,
    size_t count,
    const vector_smoothing* smoothing,
    void* _Nullable storage,
    size_t size,
    scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Draws paths as a hand would and returns the bytes that takes, in storage laid out as above. Every contour gets a time from its length and its bends, and samples of "
                         "pressure and angles from that time. With bow or wobble the paths stray as the hand does, and without either they keep their own curves") size_t
vector_paths_draw_by_hand(const vector_paths* paths, const vector_hand* hand, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

// --- [HATCHES]

enum : uint32_t { vector_marks_width_count = 18U };

typedef struct SUBJECT(pattern) vector_hatch {
    hatch_family family MEANING("Direction, spacing and dashes of the lines. Unevenness moves a whole line and leaning turns it, dashed and solid ones too. The stroke that draws them states their "
                                "width, pressure and tone");
    float drift PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Deviation of a slow turn that builds over ten lines") USUAL(0.0F, 0.044F);
    packed_float2 clearance PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Distance by which a line stops short of the edge at its start and at its end");
    packed_float2 scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of its start and of its end from there, as a share of its length. Without any the tips draw a second outline")
        USUAL(0.0F, 0.11F);
    float bow PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Height of the arc a line bends into, as a share of its length") USUAL(0.0F, 0.012F);
    float same_side PARAMETER(parameter_unit_one, 0.5F, 1.0F, "Share of the lines that bend to one side") USUAL(0.7F, 1.0F);
    float joined PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the solid lines from which the pen goes on into the next, turning back at the edge. 0 lifts it after each, 1 draws one zigzag");
    float rounding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roundness of those turns, 0 for a sharp one and 1 for a half circle, which passes the edge by half a gap");
    uint32_t seed SEED("Which lines stray, and how");
    double start MEANING("Where the pattern truly starts, seen from the place the area is measured from, so a hatch on a large site matches its view")[2];
} vector_hatch;

static_assert(sizeof(vector_hatch) == sizeof(hatch_family) + 60U && alignof(vector_hatch) == 8U);

[[gnu::nothrow]] MEANING("Covers an area with ruled families and returns the bytes that takes. Storage of that size, aligned to 8 bytes, starts with the vector_paths made. Every line is a path that "
                         "ends on the outline, one contour for each of its dashes, and a dot is a contour without length. Dashes count from the origin of the family, so they line up from row to "
                         "row and from area to area. All lines run one way, but for those a pen draws to and fro as one path") size_t
vector_paths_hatch(const vector_hatch* _Nullable hatches, size_t count, const vector_paths* area, vector_fill_rule rule, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Fills vector_marks_width_count rows for the width_count of the stroke that draws a hatch, so each loose line presses and tapers as the marks of its family do where "
                         "they shade") void
vector_marks_widths(Stroke_marks marks, vector_width* widths);

// --- [AREAS]

typedef struct vector_area {
    packed_float2 middle MEANING("Center of the area");
    packed_float2 along MEANING("Unit direction in which it spreads farthest, 1, 0 where it spreads alike in all");
    packed_float2 size MEANING("Length and width of the rectangle with the same spread");
    float covered MEANING("Square units of the paths, holes left out. 0 for a path that encloses nothing");
} vector_area;

static_assert(sizeof(vector_area) == 28U && alignof(vector_area) == 4U);

[[gnu::nothrow]] MEANING("Writes the edges of the area each path encloses as a field_tree and returns the bytes that takes, in the units of the paths. Edges buried in the area of their own path "
                         "are left out, holes count as outside, and source is the path. Paths may touch, but an edge in the area of another path stays. An edge leaves its curve by flatness at "
                         "most, 0 for the finest a tree holds. areas receives a row for each path") size_t
vector_paths_areas(const vector_paths* paths, vector_fill_rule rule, float flatness, vector_area* _Nullable areas, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

typedef enum __attribute__((enum_extensibility(closed))) vector_length_unit : uint8_t {
    vector_length_unit_pixels,
    vector_length_unit_viewport_width,
    vector_length_unit_viewport_height,
    vector_length_unit_viewport_short_side,
    vector_length_unit_viewport_long_side
} vector_length_unit;

#if __STDC_HOSTED__
static inline float vector_length_in_pixels(const float length, const vector_length_unit unit, const simd_uint2 viewport) {
    const simd_float2 extent = simd_float(viewport);
    const simd_float4 sides = {extent.x, extent.y, simd_reduce_min(extent), simd_reduce_max(extent)};
    return unit == vector_length_unit_pixels ? length : length * sides[unit - vector_length_unit_viewport_width];
}
#endif

#endif
