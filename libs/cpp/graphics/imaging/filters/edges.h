#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/imaging/masks/keying.h"
#include "graphics/imaging/masks/selection.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/random/hash.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_edge_constant_down MEANING("1 to follow the columns of what the rows gave"), imaging_edge_constant_final MEANING("1 to keep only connected edges") };

enum { imaging_line_profile_taps = 64, imaging_line_trace_taps = 32, imaging_edge_trace_tile = 16, imaging_edge_trace_reach = 192 };

CONSTANT float imaging_line_deviation = 0.7F;
CONSTANT float imaging_line_surround_deviation = 1.12F;
CONSTANT float imaging_line_surround_reach = 2.8F;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [EDGES]

typedef struct imaging_edge_source {
    imaging_measure measure MEANING("Quantity whose changes count as edges. A hue is a point on a circle as wide as the color is strong, so a gray lies in its middle and red stays beside magenta");
    imaging_light_weights light MEANING("Shares of the channels in light, for the measures that read it");
} imaging_edge_source;

typedef enum __attribute__((enum_extensibility(closed))) imaging_edge_trace_role : uint32_t {
    imaging_edge_trace_role_scene,
    imaging_edge_trace_role_edges MEANING("White along every edge, one pixel wide, and black elsewhere")
} imaging_edge_trace_role;

typedef struct SUBJECT(pattern) imaging_edge_trace {
    imaging_edge_source source MEANING("Quantity whose steps are edges, any but a hue");
    float deviation PARAMETER(parameter_unit_pixel, 0.5F, 64.0F, "Standard deviation of the softening under which finer detail shows no edge") USUAL(1.0F, 3.0F);
    float low PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Height of a step, in the unit of the measure, that carries on an edge already begun") USUAL(0.02F, 0.2F);
    float high PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Height of a step that begins an edge") USUAL(0.05F, 0.4F);
    uint32_t rounds PARAMETER(parameter_unit_one, 0U, 64U, "Times faint edges are followed on from those that began one, each time across a tile of 16 pixels. 0 for the latter alone") USUAL(1U, 8U);
} imaging_edge_trace;

static_assert(sizeof(imaging_edge_source) == 16U && alignof(imaging_edge_source) == 4U);
static_assert(sizeof(imaging_edge_trace) == 32U && alignof(imaging_edge_trace) == 4U);

// --- [CONTOURS]

typedef enum __attribute__((enum_extensibility(closed))) imaging_contour_kind : uint32_t {
    imaging_contour_kind_mask MEANING("A picture that is the line itself, wherever any of its colors lies above the limit"),
    imaging_contour_kind_fraction MEANING("Numbers in red that differ from one thing to the next, stored as fractions. They take no limit"),
    imaging_contour_kind_unsigned MEANING("The same stored as integers from 0 up"),
    imaging_contour_kind_signed MEANING("The same stored as integers of either sign"),
    imaging_contour_kind_crease MEANING("Normals, whose surfaces meet in a crease where they turn by more than the limit"),
    imaging_contour_kind_silhouette MEANING("Depth in meters in red, where a surface ends in front of another")
} imaging_contour_kind;

typedef struct imaging_contour_mark {
    imaging_contour_kind kind;
    float limit MEANING("Light for a mask, radians for a crease, and for a silhouette the bend in depth as a share of the depth itself");
} imaging_contour_mark;

typedef struct SUBJECT(pattern) imaging_contour_line {
    packed_float4 color MEANING("Linear light, premultiplied");
    float width PARAMETER(parameter_unit_pixel, 0.0F, __FLT_MAX__, "Width of the line, and the most a width in meters may take") USUAL(1.0F, 12.0F);
    float meters PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Width in the scene at the depth of the mark, 0 for a width in pixels alone") USUAL(0.0F, 0.05F);
    float alignment PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Side of the edge the line lies on, -1 for the nearer surface, 0 for half on each, 1 for the farther one");
    float wobble PARAMETER(parameter_unit_pixel, 0.0F, __FLT_MAX__, "How far the line strays from its edge") USUAL(0.0F, 6.0F);
    float breaks PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the line left as gaps");
    float spacing PARAMETER(parameter_unit_pixel, 0.0F, __FLT_MAX__, "Distance from one stray or gap to the next") USUAL(4.0F, 64.0F);
    uint32_t seed MEANING("Another number gives other strays and gaps");
} imaging_contour_line;

typedef struct SUBJECT(pattern) imaging_contour_sheet {
    shading_camera_lens lens MEANING("Lens the depth is seen through, for widths in meters and for silhouettes");
    imaging_canvas canvas MEANING("Lengths and time the fields are read in. Their third length is the depth of the mark in meters, so a line can thin or fade with it");
    packed_float4 paper MEANING("Light under the lines where no picture lies there, premultiplied");
    float kept PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the picture under the lines that stays");
    float widest PARAMETER(parameter_unit_pixel,
        0.0F,
        16384.0F,
        "Most width and most stray a line takes from the fields it follows, by which a large picture is drawn in parts. 0 for any, so that all of the "
        "picture decides each part") USUAL(8.0F, 64.0F);
    shading_kernel_origin origin SUPPLIED("Pixel of the whole picture at the first pixel of this one");
    shading_kernel_origin whole SUPPLIED("Pixels of the whole picture where this one is a part of it, 0 where it is all of it. The lens, the fields and their pictures are those of the whole");
} imaging_contour_sheet;

typedef struct imaging_contour_search {
    float light MEANING("Light above which a mask is a line");
    float crease MEANING("Cosine of the angle between two normals below which their surfaces meet in a crease");
    float bend MEANING("Bend in depth, as a share of the depth itself, from which a surface ends in front of another");
    uint32_t orthographic MEANING("1 where depth is seen without perspective");
    uint32_t stroke MEANING("Number of the stroke that searches, counted from 1. It leaves what an earlier one marked");
} imaging_contour_search;

static_assert(sizeof(imaging_contour_line) == 44U && alignof(imaging_contour_line) == 4U && __builtin_offsetof(imaging_contour_line, width) == 16U);
static_assert(sizeof(imaging_contour_sheet) == 128U && alignof(imaging_contour_sheet) == 4U && __builtin_offsetof(imaging_contour_sheet, canvas) == 72U);
static_assert(__builtin_offsetof(imaging_contour_sheet, paper) == 88U && sizeof(imaging_contour_search) == 20U && alignof(imaging_contour_search) == 4U);

#ifndef __METAL_VERSION__

typedef enum __attribute__((enum_extensibility(open))) imaging_contour_role : uint32_t {
    imaging_contour_role_drawing MEANING("The lines over what lies under them"),
    imaging_contour_role_depth MEANING("Meters to what each place shows, in red. It tells the nearer side of an edge from the farther one, and widths in meters need it"),
    imaging_contour_role_under MEANING("Picture under the lines"),
    imaging_contour_role_guide MEANING("Picture of the first mark. Those of the others take the roles after it, then come those the fields read, stroke by stroke")
} imaging_contour_role;

typedef struct imaging_contour_stroke {
    imaging_contour_line line;
    uint32_t marks MEANING("Marks it follows, taken from the list after those of the strokes before it");
    const void* _Nullable fields MEANING("Chain field_graph_lower wrote for controls of the line, read at the middle of the mark. Null where the line is even");
} imaging_contour_stroke;

typedef struct imaging_contours {
    const imaging_contour_stroke* _Nonnull strokes MEANING("Each keeps what it marks from those after it, and lies over them");
    size_t stroke_count;
    const imaging_contour_mark* _Nonnull marks;
    size_t mark_count;
    imaging_contour_sheet sheet;
} imaging_contours;

#endif

// --- [LINES]

typedef struct SUBJECT(pattern) imaging_coherent_lines {
    packed_float4 ink;
    packed_float4 paper;
    imaging_light_weights light MEANING("Shares of the channels in the light a line stands out by");
    float width PARAMETER(parameter_unit_pixel, 0x1p-126F, __FLT_MAX__, "Width of a line in texels") USUAL(0.5F, 16.0F);
    float threshold PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Least difference in light between a line of that width and its surroundings, as a share of white") USUAL(0.0F, 0.1F);
    float softness PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Rise in that difference from paper to full ink") USUAL(0.0F, 0.1F);
    float coherence PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Reach of the smoothing each way along a line in line widths, 0 to keep every break") USUAL(0.0F, 2.0F);
    float fill PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Light below which the paper fills with ink, 0 for lines alone") USUAL(0.0F, 0.5F);
    imaging_structure structure MEANING("How the directions along which lines join are gathered, where no form is supplied");
    shading_kernel_origin origin SUPPLIED("Pixel of the whole picture at the first pixel of this one");
    shading_kernel_origin whole SUPPLIED("Pixels of the whole picture where this one is a part of it, 0 where it is all of it. A part takes the form of the whole, gathered from a copy of any size");
} imaging_coherent_lines;

static_assert(sizeof(imaging_coherent_lines) == 88U && alignof(imaging_coherent_lines) == 4U && __builtin_offsetof(imaging_coherent_lines, structure) == 64U);

#ifndef __METAL_VERSION__

typedef enum __attribute__((enum_extensibility(closed))) imaging_coherent_lines_role : uint32_t {
    imaging_coherent_lines_role_picture,
    imaging_coherent_lines_role_form MEANING("Structure tensor of another form for the lines to join along, over the whole picture at any size"),
    imaging_coherent_lines_role_drawing
} imaging_coherent_lines_role;

#endif

// --- [MATTES]

typedef enum __attribute__((enum_extensibility(closed))) imaging_edge_matte_role : uint32_t { imaging_edge_matte_role_picture, imaging_edge_matte_role_matte } imaging_edge_matte_role;

typedef struct imaging_edge_matte {
    imaging_threshold_matte matte MEANING("Slope of light at which a texel counts as an edge, where 1 is black to white within the reach, and its two colors");
    float reach PARAMETER(parameter_unit_pixel, 0.0F, __FLT_MAX__, "Width each way over which the slope is measured, 0 for none") USUAL(0.0F, 8.0F);
} imaging_edge_matte;

static_assert(sizeof(imaging_edge_matte) == 56U && alignof(imaging_edge_matte) == 4U);

// --- [SHARPNESS]

typedef enum __attribute__((enum_extensibility(closed))) imaging_sharpening_role : uint32_t { imaging_sharpening_role_picture, imaging_sharpening_role_sharp } imaging_sharpening_role;

typedef struct imaging_adaptive_sharpen {
    imaging_light_weights light MEANING("Shares of the channels in the light whose contrast sets the gain");
    float amount PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Contrast added where the neighbors differ little, 0 for none") USUAL(0.0F, 2.0F);
    float radius PARAMETER(parameter_unit_drawing, 0.0F, __FLT_MAX__, "Pixels to the neighbors compared") USUAL(0.5F, 3.0F);
    float onset PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Contrast at which the gain starts to fall") USUAL(0.0F, 1.0F);
    float ceiling PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Contrast that stays as it is") USUAL(0.0F, 1.0F);
} imaging_adaptive_sharpen;

static_assert(sizeof(imaging_adaptive_sharpen) == 28U && alignof(imaging_adaptive_sharpen) == 4U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that trace the edges of a picture one pixel wide, and carry the sure ones on along the faint") size_t imaging_edge_trace_plan(
    const imaging_edge_trace* _Nonnull trace, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that draw where a picture is darker than its surroundings, as lines that join along its form") size_t imaging_coherent_lines_plan(
    const imaging_coherent_lines* _Nonnull lines, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that draw lines along the marks of pictures, over a picture or a paper") RECORD(imaging_contour_role) size_t
    imaging_contours_plan(const imaging_contours* _Nonnull contours, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Pass that marks where the light of a picture changes fast") size_t imaging_edge_matte_plan(
    const imaging_edge_matte* _Nonnull edge, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Pass that raises the contrast of fine detail, least where it is strong already") size_t imaging_sharpening_plan(
    const imaging_adaptive_sharpen* _Nonnull sharpening, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MATTES]

template <typename Read>
[[gnu::always_inline]] inline auto edge_matted(const Read read, const float2 at, const imaging_edge_matte edge) -> float4 {
    const auto slope = [&]() {
        const auto level = [&](const float2 point) __attribute__((always_inline)) { return luminance(read(point), float3(edge.matte.luminance)); };
        const auto across = [&](const float2 axis) __attribute__((always_inline)) { return level(at + edge.reach * axis) - level(at - edge.reach * axis); };
        const float down = across(float2(1.0F, 1.0F));
        const float up = across(float2(1.0F, -1.0F));
        return metal::length(10.0F * float2(across(float2(1.0F, 0.0F)), across(float2(0.0F, 1.0F))) + 3.0F * float2(down + up, down - up)) / 16.0F;
    };
    return matted(edge.matte, edge.reach > 0.0F ? slope() : 0.0F, read(at).a);
}

// --- [SHARPNESS]

template <typename Read>
[[gnu::always_inline]] static inline auto sharpened_detail(const float4 center, const imaging_adaptive_sharpen settings, const Read read) -> float4 {
    struct Ring {
        float3 low;
        float3 high;
        float3 detail;
    };

    const auto sharpened = [&] {
        constexpr float2 isotropic(0.2F, 0.05F);
        const float3 rgb = unpremultiply(center).rgb;
        const auto straight = [&](const float2 offset) __attribute__((always_inline)) {
            const float4 tap = read(offset);
            return metal::mix(rgb, unpremultiply(tap).rgb, metal::saturate(tap.a / center.a));
        };
        const auto ring = [&](const float2 first) {
            const metal::float4x3 taps(straight(first), straight(-first), straight(float2(-first.y, first.x)), straight(float2(first.y, -first.x)));
            const float3 low = metal::min(metal::min(taps[0], taps[1]), metal::min(taps[2], taps[3]));
            const float3 high = metal::max(metal::max(taps[0], taps[1]), metal::max(taps[2], taps[3]));
            return Ring{metal::min(rgb, low), metal::max(rgb, high), 4.0F * rgb - taps * float4(1.0F)};
        };
        const Ring cross = ring(float2(settings.radius, 0.0F));
        const Ring corners = ring(float2(settings.radius));
        const float3 low = 0.5F * (cross.low + metal::min(cross.low, corners.low));
        const float3 high = 0.5F * (cross.high + metal::max(cross.high, corners.high));
        const float contrast = settings.light(high - low) / metal::max(1.0F, metal::abs(settings.light(rgb)));
        const float gain = settings.amount * (settings.ceiling > settings.onset ? 1.0F - metal::smoothstep(settings.onset, settings.ceiling, contrast) : float(contrast <= settings.onset));
        return float4(center.a * metal::clamp(rgb + gain * (isotropic.x * cross.detail + isotropic.y * corners.detail), low, high), center.a);
    };
    return center.a > 0.0F && settings.amount != 0.0F && settings.radius > 0.0F ? sharpened() : center;
}

#endif
