#pragma once

#include "graphics/imaging/color/luminance.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "measurement.h"
#ifndef __METAL_VERSION__
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_scope_planes = 4, imaging_scope_most_marks = 256, imaging_scope_most_overlap = 8, imaging_scope_most_bins = 65536 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_scope_role : uint32_t {
    imaging_scope_role_picture,
    imaging_scope_role_selection MEANING("Share of the pixels at each place that count, in red, from a picture of any size"),
    imaging_scope_role_tallies MEANING("Buffer of whole counts, plane by plane, row by row"),
    imaging_scope_role_drawing
} imaging_scope_role;

typedef enum __attribute__((enum_extensibility(closed))) imaging_scope_kind : uint32_t {
    imaging_scope_kind_histogram MEANING("Levels across in one row of bins, a plane for each measure"),
    imaging_scope_kind_waveform MEANING("Place in the picture across and levels up, a plane for each measure"),
    imaging_scope_kind_plane MEANING("Colors where a map puts them, as in a vectorscope or a chromaticity diagram, all in one plane")
} imaging_scope_kind;

typedef struct imaging_scope_levels {
    uint32_t stops MEANING("1 to lay a measure out by its stops above the start, 0 by its value above it, as for a picture held in a code");
    float start MEANING("Value at the low end, above 0 where levels are stops");
    float bins MEANING("Bins for each stop, or for each unit of a value");
    float toe MEANING("Stops given to what lies from 0 up to the start, laid out evenly");
} imaging_scope_levels;

typedef struct imaging_scope {
    imaging_scope_kind kind;
    metal_pixel_alpha alpha MEANING("How the picture holds color. Levels are read from straight light");
    uint32_t columns MEANING("Bins across");
    uint32_t rows MEANING("Bins up, 1 for a histogram");
    uint32_t planes MEANING("Measures counted, from the first on, at most 4. 1 for a map");
    imaging_measures measures MEANING("Measure each plane counts");
    Light_weights light;
    imaging_scope_levels levels;
    metal_packed_float4x4 to_plane MEANING("Red, green, blue and 1 to a place on the plane, across and up from 0 to 1 after division by the last component");
    uint32_t seed MEANING("Draw that decides which pixels of a soft selection count");
} imaging_scope;

typedef struct imaging_scope_mark {
    packed_float3 from MEANING("Color at one end, in the numbers the picture holds");
    packed_float3 to;
    packed_float2 from_place MEANING("Place in the picture of that color, in shares across and down");
    packed_float2 to_place;
    float width MEANING("Pixels across the line, or across the dot where both ends are one color");
    packed_float4 ink MEANING("Light it lays over the plot, premultiplied");
} imaging_scope_mark;

typedef struct imaging_scope_drawing {
    imaging_scope scope;
    float pixels MEANING("Pixels the picture was counted over");
    float gain MEANING("Height of a histogram bar or strength of a trace where the pixels spread evenly over the bins");
    float fill PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ink laid under the curve of a histogram");
    float width MEANING("Pixels across the curve of a histogram");
    uint32_t apart MEANING("1 for a panel to each inked plane side by side, 0 to lay the planes over each other");
    uint32_t marks MEANING("Marks to draw, at most 256");
    packed_float4 inks MEANING("Light a full trace of each plane adds, premultiplied. One with no coverage leaves its plane out")[4];
    packed_float4 ground MEANING("Light behind the plot, premultiplied");
} imaging_scope_drawing;

#ifndef __METAL_VERSION__
typedef struct imaging_scope_view {
    imaging_scope_drawing drawing MEANING("Its pixels and marks follow from the region and the list below");
    const imaging_scope_mark* _Nullable marks MEANING("Graticule, skin line and gamut edges, drawn in order");
    size_t mark_count;
    Sample_region region MEANING("Pixels of the picture that are counted");
} imaging_scope_view;
#endif

typedef struct Histogram_accumulate {
    packed_float3 luminance;
    float bins_per_stop;
    uint32_t bins;
    float floor;
    float reference;
    float origin;
    float linear_span;
    metal_pixel_alpha alpha;
} Histogram_accumulate;

typedef struct Waveform_parameters {
    int32_t width;
    int32_t height;
    packed_float3 luminance;
} Waveform_parameters;

typedef struct Plane_scope {
    int32_t width;
    int32_t height;
    metal_packed_float4x4 to_plane MEANING("Red, green, blue and 1 to a place on the plot, right and down from 0 to 1 after division by the last component");
} Plane_scope;

static_assert(sizeof(Histogram_accumulate) == 40U && alignof(Histogram_accumulate) == 4U);
static_assert(sizeof(Waveform_parameters) == 20U && alignof(Waveform_parameters) == 4U);
static_assert(sizeof(Plane_scope) == 72U && alignof(Plane_scope) == 4U);
static_assert(sizeof(imaging_scope_levels) == 16U && alignof(imaging_scope_levels) == 4U);
static_assert(sizeof(imaging_scope) == 132U && alignof(imaging_scope) == 4U);
static_assert(sizeof(imaging_scope_mark) == 60U && alignof(imaging_scope_mark) == 4U);
static_assert(sizeof(imaging_scope_drawing) == 236U && alignof(imaging_scope_drawing) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
[[gnu::nothrow]] MEANING("Passes that count a picture into a histogram, a waveform or a map of colors and draw it with its marks") size_t
    imaging_scope_plan(const imaging_scope_view* _Nonnull view, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

static inline uint32_t imaging_scope_bytes(const imaging_scope scope) { return scope.columns * scope.rows * scope.planes * 4U; }

static inline imaging_scope_mark imaging_scope_level(const float level, const float width, const packed_float4 ink) {
    const imaging_scope_mark mark = {
        .from = {level, level, level},
        .to = {level, level, level},
        .from_place = {0.0F, 0.0F},
        .to_place = {1.0F, 1.0F},
        .width = width,
        .ink = ink,
    };
    return mark;
}

static inline packed_float3 imaging_scope_corner(const uint32_t corner, const float level) {
    const uint32_t turn = corner % 6U;
    const packed_float3 color = {turn < 2U || turn == 5U ? level : 0.0F, turn >= 1U && turn <= 3U ? level : 0.0F, turn >= 3U ? level : 0.0F};
    return color;
}

static inline imaging_scope_mark imaging_scope_edge(const uint32_t side, const float level, const float width, const packed_float4 ink) {
    const imaging_scope_mark mark = {
        .from = imaging_scope_corner(side, level),
        .to = imaging_scope_corner(side + 1U, level),
        .from_place = {0.5F, 0.5F},
        .to_place = {0.5F, 0.5F},
        .width = width,
        .ink = ink,
    };
    return mark;
}

static inline imaging_scope_mark imaging_scope_skin(const float gray, const float width, const packed_float4 ink) {
    const float reach = 0.4F * gray / 0.5F;
    const imaging_scope_mark mark = {
        .from = {gray, gray, gray},
        .to = {gray + 0.956F * reach, gray - 0.272F * reach, gray - 1.106F * reach},
        .from_place = {0.5F, 0.5F},
        .to_place = {0.5F, 0.5F},
        .width = width,
        .ink = ink,
    };
    return mark;
}

#ifdef __cplusplus
}
#endif
#endif
