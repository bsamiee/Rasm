#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/drift.h"
#include "graphics/shading/random/hash.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(motion) imaging_warp_shake {
    packed_float2 amplitude MEANING("Deviation of the place of the picture right and down, in short sides. It rarely strays past three of them");
    float rotation PARAMETER(parameter_unit_radian, 0.0F, 6.2831853F, "Deviation of its turn about its middle") USUAL(0.0F, 0.03F);
    float zoom PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Deviation of its size, in doublings") USUAL(0.0F, 0.07F);
    float sway PARAMETER(parameter_unit_hertz, 0.0F, 1000.0F, "Slow changes of direction a second") USUAL(0.1F, 2.0F);
    float tremor PARAMETER(parameter_unit_hertz, 0.0F, 1000.0F, "Fast changes of direction a second") USUAL(3.0F, 15.0F);
    float tremble PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the motion at the fast rate");
    float coupling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the turn that follows the slow motion to the side, as a body leaning");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of an octave over the one below it") USUAL(0.3F, 0.7F);
    float lacunarity PARAMETER(parameter_unit_one, 1.0F, 8.0F, "Rate of an octave over the one below it, rounded to 2^-16. 2 trembles evenly, more in bursts") USUAL(1.5F, 4.0F);
    uint32_t octaves PARAMETER(parameter_unit_one, 1, shading_drift_most_layers, "Layers of motion");
    uint32_t seed;
} imaging_warp_shake;

typedef struct imaging_warp_corners {
    packed_float2 places MEANING("Top left, top right, bottom right and bottom left, in pixels")[4];
} imaging_warp_corners;

typedef struct imaging_warp_pinned {
    packed_float4x4 matrix MEANING("Takes a point among the first corners to its place among the second, for row vectors");
    uint32_t fits MEANING("1 where both outlines are convex, and 0 where no such view exists. Outlines that go round opposite ways show the picture from behind");
} imaging_warp_pinned;

#ifndef __METAL_VERSION__

typedef struct imaging_warp_row {
    double x;
    double y;
    double w;
} imaging_warp_row;

typedef struct imaging_warp_outline {
    double first MEANING("Turn at each corner, above 0 to the right. Together they are the shape of the outline as any lens sees it");
    double second;
    double third;
    double fourth;
} imaging_warp_outline;

#endif

static_assert(sizeof(imaging_warp_shake) == 48U && alignof(imaging_warp_shake) == 4U);
static_assert(sizeof(imaging_warp_corners) == 32U && sizeof(imaging_warp_pinned) == 68U && alignof(imaging_warp_pinned) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET(imaging_warp_shake, handheld) = {
    .amplitude = {0.001F, 0.001F}, .rotation = 0.00087266463F, .sway = 0.8F, .tremor = 5.0F, .tremble = 0.25F, .coupling = 0.5F, .roughness = 0.5F, .lacunarity = 2.0F, .octaves = 3U
};

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SHAKE]

static inline float imaging_warp_blended(const float first, const float second, const float share) {
    return ((1.0F - share) * first + share * second) / __builtin_sqrtf((1.0F - share) * (1.0F - share) + share * share);
}

static inline float imaging_warp_shaken(const imaging_warp_shake shake, const uint32_t lane, const float rate, const double seconds) {
    return shading_drift_layered(shading_mixed_word(shading_mixed_word(shake.seed) ^ lane), shading_drift_place(seconds, rate), shake.octaves, shake.roughness, shake.lacunarity);
}

static inline float imaging_warp_trembled(const imaging_warp_shake shake, const uint32_t lane, const double seconds) {
    return imaging_warp_blended(imaging_warp_shaken(shake, lane, shake.sway, seconds), imaging_warp_shaken(shake, lane + 4U, shake.tremor, seconds), shake.tremble);
}

MEANING("Takes a pixel of the shaken picture to the still one, so many seconds in") static inline packed_float4x4 imaging_warp_shake_at(
    const imaging_warp_shake shake, const double seconds, const packed_float2 extent) {
    const float side = __builtin_fminf(extent.x, extent.y);
    const float right = 0.5F * extent.x + side * shake.amplitude.x * imaging_warp_trembled(shake, 0U, seconds);
    const float down = 0.5F * extent.y + side * shake.amplitude.y * imaging_warp_trembled(shake, 1U, seconds);
    const float angle = shake.rotation * imaging_warp_blended(imaging_warp_trembled(shake, 2U, seconds), imaging_warp_shaken(shake, 0U, shake.sway, seconds), shake.coupling);
    const float scale = __builtin_exp2f(-shake.zoom * imaging_warp_trembled(shake, 3U, seconds));
    const float cosine = scale * __builtin_cosf(angle);
    const float sine = scale * __builtin_sinf(angle);
    const packed_float4x4 matrix = {
        .rows = {
            {cosine, sine, 0.0F, 0.0F},
            {-sine, cosine, 0.0F, 0.0F},
            {0.0F, 0.0F, 1.0F, 0.0F},
            {0.5F * extent.x - cosine * right + sine * down, 0.5F * extent.y - sine * right - cosine * down, 0.0F, 1.0F}
        }
    };
    return matrix;
}

// --- [CORNERS]

static inline double imaging_warp_corner_turn(const packed_float2 before, const packed_float2 at, const packed_float2 after) {
    return (STATIC_CAST(double, at.x) - STATIC_CAST(double, before.x)) * (STATIC_CAST(double, after.y) - STATIC_CAST(double, at.y))
           - (STATIC_CAST(double, at.y) - STATIC_CAST(double, before.y)) * (STATIC_CAST(double, after.x) - STATIC_CAST(double, at.x));
}

static inline imaging_warp_outline imaging_warp_corners_outline(const imaging_warp_corners corners) {
    const packed_float2 first = corners.places[0];
    const packed_float2 second = corners.places[1];
    const packed_float2 third = corners.places[2];
    const packed_float2 fourth = corners.places[3];
    const imaging_warp_outline outline = {
        imaging_warp_corner_turn(fourth, first, second), imaging_warp_corner_turn(first, second, third), imaging_warp_corner_turn(second, third, fourth), imaging_warp_corner_turn(third, fourth, first)
    };
    return outline;
}

static inline bool imaging_warp_convex(const imaging_warp_outline outline) {
    return (outline.first > 0.0 && outline.second > 0.0 && outline.third > 0.0 && outline.fourth > 0.0) || (outline.first < 0.0 && outline.second < 0.0 && outline.third < 0.0 && outline.fourth < 0.0);
}

static inline imaging_warp_row imaging_warp_edge_line(const packed_float2 from, const packed_float2 to, const double weight) {
    const imaging_warp_row line = {
        weight * (STATIC_CAST(double, from.y) - STATIC_CAST(double, to.y)),
        weight * (STATIC_CAST(double, to.x) - STATIC_CAST(double, from.x)),
        weight * (STATIC_CAST(double, from.x) * STATIC_CAST(double, to.y) - STATIC_CAST(double, from.y) * STATIC_CAST(double, to.x))
    };
    return line;
}

static inline packed_float4 imaging_warp_corner_sum(const double first, const double second, const double third, const imaging_warp_corners to) {
    const packed_float2 start = to.places[0];
    const packed_float2 middle = to.places[1];
    const packed_float2 end = to.places[2];
    const packed_float4 sum = {
        STATIC_CAST(float, first* STATIC_CAST(double, start.x) + second * STATIC_CAST(double, middle.x) + third * STATIC_CAST(double, end.x)),
        STATIC_CAST(float, first* STATIC_CAST(double, start.y) + second * STATIC_CAST(double, middle.y) + third * STATIC_CAST(double, end.y)),
        0.0F,
        STATIC_CAST(float, first + second + third)
    };
    return sum;
}

static inline imaging_warp_pinned imaging_warp_corners_pinned(const imaging_warp_corners from, const imaging_warp_corners to) {
    const imaging_warp_outline held = imaging_warp_corners_outline(from);
    const imaging_warp_outline shown = imaging_warp_corners_outline(to);
    const double nearest = held.third / (shown.third * held.second);
    const packed_float2 first = from.places[0];
    const packed_float2 second = from.places[1];
    const packed_float2 third = from.places[2];
    const imaging_warp_row right = imaging_warp_edge_line(second, third, 1.0 / held.second);
    const imaging_warp_row slant = imaging_warp_edge_line(third, first, nearest * shown.fourth / held.fourth);
    const imaging_warp_row top = imaging_warp_edge_line(first, second, nearest * shown.first / held.first);
    const packed_float4 across = imaging_warp_corner_sum(right.x, slant.x, top.x, to);
    const packed_float4 down = imaging_warp_corner_sum(right.y, slant.y, top.y, to);
    const packed_float4 origin = imaging_warp_corner_sum(right.w, slant.w, top.w, to);
    const imaging_warp_pinned pinned = {
        .matrix = {.rows = {{across.x, across.y, 0.0F, across.w}, {down.x, down.y, 0.0F, down.w}, {0.0F, 0.0F, 1.0F, 0.0F}, {origin.x, origin.y, 0.0F, origin.w}}},
        .fits = imaging_warp_convex(held) && imaging_warp_convex(shown) ? 1U : 0U
    };
    return pinned;
}

#endif
