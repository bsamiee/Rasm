#pragma once

#include "convolution.h"
#include "graphics/imaging/color/luminance.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/imaging/masks/keying.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/random/hash.h"
#else
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { line_profile_taps = 64, line_trace_taps = 32, edge_trace_tile = 16, edge_trace_reach = 192 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct imaging_edge_source {
    imaging_measure measure MEANING("Quantity whose changes count as edges. A hue is a point on a circle as wide as the color is strong, so a gray lies in its middle and red stays beside magenta");
    Light_weights light MEANING("Shares of the channels in light, for the measures that read it");
} imaging_edge_source;

typedef enum __attribute__((enum_extensibility(closed))) imaging_edge_trace_role : uint32_t {
    imaging_edge_trace_role_scene,
    imaging_edge_trace_role_edges MEANING("White along every edge, one pixel wide, and black elsewhere")
} imaging_edge_trace_role;

typedef struct imaging_edge_trace {
    imaging_edge_source source MEANING("Quantity whose steps are edges, any but a hue");
    float deviation PARAMETER(parameter_unit_pixel, 0.5F, 64.0F, "Standard deviation of the softening under which finer detail shows no edge") USUAL(1.0F, 3.0F);
    float low PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Height of a step, in the unit of the measure, that carries on an edge already begun") USUAL(0.02F, 0.2F);
    float high PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Height of a step that begins an edge") USUAL(0.05F, 0.4F);
    uint32_t rounds PARAMETER(parameter_unit_one, 0U, 64U, "Times faint edges are followed on from those that began one, each time across a tile of 16 pixels. 0 for the latter alone") USUAL(1U, 8U);
} imaging_edge_trace;

typedef struct imaging_edge_filters {
    Convolution window MEANING("Window all the filters share. A smaller filter lies in it with taps of 0 around its own");
    uint32_t count MEANING("Filters, whose taps together stay within the limit of one convolution");
    uint32_t strongest MEANING("1 for the strongest answer of the filters, 0 for the root of the sum of their squares");
    float gain;
} imaging_edge_filters;

typedef struct imaging_outline_marks {
    float crease MEANING("Cosine of the angle between two normals below which their surfaces meet in a crease");
    float step MEANING("Bend in depth, as a share of the depth itself, from which a surface ends in front of another");
    uint32_t orthographic MEANING("1 where depth is seen without perspective");
} imaging_outline_marks;

typedef struct imaging_outlines {
    metal_varying_parameters pixels MEANING("Width of the line in pixels, and the most a width in meters may take");
    float alignment MEANING("Side of the edge the line lies on, -1 for the nearer surface, 0 for half on each, 1 for the farther one");
    float near MEANING("Meters within which a line takes the end of its taper. A deeper one reads the taper at near / depth");
    float meters MEANING("Width in the scene, 0 for a width in pixels alone");
    shading_camera_pose camera MEANING("View the scene is seen from, for a width in meters");
    float wobble MEANING("Pixels a line strays from its edge");
    float breaks MEANING("Share of a line left as gaps");
    float spacing MEANING("Pixels from one stray or gap to the next");
    int32_t seed;
    float narrowing MEANING("Share by which a line narrows where its mark is faint");
    float faded MEANING("Share of the picture under the lines taken away");
    uint32_t reserved;
} imaging_outlines;

typedef struct Coherent_lines {
    packed_float4 ink;
    packed_float4 paper;
    Light_weights light MEANING("Shares of the channels in the light a line stands out by");
    float width MEANING("Width of a line in texels");
    float threshold MEANING("Least difference in light between a line of that width and its surroundings, as a share of white");
    float softness MEANING("Rise in that difference from paper to full ink");
    float coherence MEANING("Reach of the smoothing each way along a line in line widths, 0 to keep every break");
    float fill PARAMETER(parameter_unit_one, 0.0F, 65504.0F, "Light below which the paper fills with ink, 0 for lines alone") USUAL(0.0F, 0.5F);
} Coherent_lines;

typedef struct Edge_matte {
    Threshold_matte matte MEANING("Slope of light at which a texel counts as an edge, where 1 is black to white within the reach, and its two colors");
    float reach MEANING("Width each way over which the slope is measured, 0 for none");
} Edge_matte;

static_assert(sizeof(imaging_edge_source) == 16U && alignof(imaging_edge_source) == 4U);
static_assert(sizeof(imaging_edge_trace) == 32U && alignof(imaging_edge_trace) == 4U);
static_assert(sizeof(imaging_edge_filters) == 36U && alignof(imaging_edge_filters) == 4U);
static_assert(sizeof(imaging_outline_marks) == 12U && alignof(imaging_outline_marks) == 4U);
static_assert(sizeof(imaging_outlines) == 192U && alignof(imaging_outlines) == 8U);
static_assert(__builtin_offsetof(imaging_outlines, alignment) == 16U && __builtin_offsetof(imaging_outlines, camera) == 28U);
static_assert(sizeof(Coherent_lines) == 64U && alignof(Coherent_lines) == 4U);
static_assert(sizeof(Edge_matte) == 56U && alignof(Edge_matte) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
[[gnu::nothrow]] MEANING("Passes that trace the edges of a picture one pixel wide, and carry the sure ones on along the faint") size_t imaging_edge_trace_plan(
    const imaging_edge_trace* _Nonnull trace, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif

#ifdef __METAL_VERSION__
template <typename Read>
[[gnu::always_inline]] inline auto edge_matted(const Read read, const float2 at, const Edge_matte edge) -> float4 {
    const auto slope = [&]() __attribute__((always_inline)) {
        const auto level = [&](const float2 point) __attribute__((always_inline)) { return luminance(read(point), float3(edge.matte.luminance)); };
        const auto across = [&](const float2 axis) __attribute__((always_inline)) { return level(at + edge.reach * axis) - level(at - edge.reach * axis); };
        const float down = across(float2(1.0F, 1.0F));
        const float up = across(float2(1.0F, -1.0F));
        return metal::length(10.0F * float2(across(float2(1.0F, 0.0F)), across(float2(0.0F, 1.0F))) + 3.0F * float2(down + up, down - up)) / 16.0F;
    };
    return matted(edge.matte, edge.reach > 0.0F ? slope() : 0.0F, read(at).a);
}
#endif
