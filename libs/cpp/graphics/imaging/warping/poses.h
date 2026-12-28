#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/drift.h"
#include "graphics/shading/random/hash.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(motion) Warp_shake {
    packed_float2 amplitude MEANING("Deviation of the place of the picture right and down, in short sides. It rarely strays past three of them");
    float rotation PARAMETER(parameter_unit_radian, 0.0F, 6.2831853F, "Deviation of its turn about its middle") USUAL(0.0F, 0.03F);
    float zoom PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Deviation of its size, in doublings") USUAL(0.0F, 0.07F);
    float sway PARAMETER(parameter_unit_hertz, 0.0F, 1000.0F, "Slow changes of direction a second") USUAL(0.1F, 2.0F);
    float tremor PARAMETER(parameter_unit_hertz, 0.0F, 1000.0F, "Fast changes of direction a second") USUAL(3.0F, 15.0F);
    float tremble PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the motion at the fast rate");
    float coupling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the turn that follows the slow motion to the side, as a body leaning");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of an octave over the one below it") USUAL(0.3F, 0.7F);
    float lacunarity PARAMETER(parameter_unit_one, 1.0F, 8.0F, "Rate of an octave over the one below it, rounded to 2^-16. 2 trembles evenly, more in bursts") USUAL(1.5F, 4.0F);
    uint32_t octaves PARAMETER(parameter_unit_one, 1, drift_most_layers, "Layers of motion");
    uint32_t seed;
} Warp_shake;

typedef struct Warp_corners {
    packed_float2 places MEANING("Top left, top right, bottom right and bottom left, in pixels")[4];
} Warp_corners;

typedef struct Warp_pinned {
    metal_packed_float4x4 matrix MEANING("Takes a point among the first corners to its place among the second, for row vectors");
    uint32_t fits MEANING("1 where both outlines are convex, and 0 where no such view exists. Outlines that go round opposite ways show the picture from behind");
} Warp_pinned;

static_assert(sizeof(Warp_shake) == 48U && alignof(Warp_shake) == 4U);
static_assert(sizeof(Warp_corners) == 32U && sizeof(Warp_pinned) == 68U && alignof(Warp_pinned) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

// --- [SHAKE]

static inline float warp_blended(const float first, const float second, const float share) {
    return ((1.0F - share) * first + share * second) / __builtin_sqrtf((1.0F - share) * (1.0F - share) + share * share);
}

static inline float warp_shaken(const Warp_shake shake, const uint32_t lane, const float rate, const double seconds) {
    return drift_layered(mixed_word(mixed_word(shake.seed) ^ lane), drift_place(seconds, rate), shake.octaves, shake.roughness, shake.lacunarity);
}

static inline float warp_trembled(const Warp_shake shake, const uint32_t lane, const double seconds) {
    return warp_blended(warp_shaken(shake, lane, shake.sway, seconds), warp_shaken(shake, lane + 4U, shake.tremor, seconds), shake.tremble);
}

MEANING("Takes a pixel of the shaken picture to the still one, so many seconds in") static inline metal_packed_float4x4 warp_shake_at(
    const Warp_shake shake, const double seconds, const packed_float2 extent) {
    const float side = __builtin_fminf(extent.x, extent.y);
    const float right = 0.5F * extent.x + side * shake.amplitude.x * warp_trembled(shake, 0U, seconds);
    const float down = 0.5F * extent.y + side * shake.amplitude.y * warp_trembled(shake, 1U, seconds);
    const float angle = shake.rotation * warp_blended(warp_trembled(shake, 2U, seconds), warp_shaken(shake, 0U, shake.sway, seconds), shake.coupling);
    const float scale = __builtin_exp2f(-shake.zoom * warp_trembled(shake, 3U, seconds));
    const float cosine = scale * __builtin_cosf(angle);
    const float sine = scale * __builtin_sinf(angle);
    const metal_packed_float4x4 matrix = {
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

typedef struct Warp_row {
    double x;
    double y;
    double w;
} Warp_row;

typedef struct Warp_outline {
    double first MEANING("Turn at each corner, above 0 to the right. Together they are the shape of the outline as any lens sees it");
    double second;
    double third;
    double fourth;
} Warp_outline;

static inline double warp_corner_turn(const packed_float2 before, const packed_float2 at, const packed_float2 after) {
    return (STATIC_CAST(double, at.x) - STATIC_CAST(double, before.x)) * (STATIC_CAST(double, after.y) - STATIC_CAST(double, at.y))
           - (STATIC_CAST(double, at.y) - STATIC_CAST(double, before.y)) * (STATIC_CAST(double, after.x) - STATIC_CAST(double, at.x));
}

static inline Warp_outline warp_outline(const Warp_corners corners) {
    const packed_float2 first = corners.places[0];
    const packed_float2 second = corners.places[1];
    const packed_float2 third = corners.places[2];
    const packed_float2 fourth = corners.places[3];
    const Warp_outline outline = {warp_corner_turn(fourth, first, second), warp_corner_turn(first, second, third), warp_corner_turn(second, third, fourth), warp_corner_turn(third, fourth, first)};
    return outline;
}

static inline bool warp_convex(const Warp_outline outline) {
    return (outline.first > 0.0 && outline.second > 0.0 && outline.third > 0.0 && outline.fourth > 0.0) || (outline.first < 0.0 && outline.second < 0.0 && outline.third < 0.0 && outline.fourth < 0.0);
}

static inline Warp_row warp_edge_line(const packed_float2 from, const packed_float2 to, const double weight) {
    const Warp_row line = {
        weight * (STATIC_CAST(double, from.y) - STATIC_CAST(double, to.y)),
        weight * (STATIC_CAST(double, to.x) - STATIC_CAST(double, from.x)),
        weight * (STATIC_CAST(double, from.x) * STATIC_CAST(double, to.y) - STATIC_CAST(double, from.y) * STATIC_CAST(double, to.x))
    };
    return line;
}

static inline packed_float4 warp_corner_sum(const double first, const double second, const double third, const Warp_corners to) {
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

static inline Warp_pinned warp_pinned(const Warp_corners from, const Warp_corners to) {
    const Warp_outline held = warp_outline(from);
    const Warp_outline shown = warp_outline(to);
    const double nearest = held.third / (shown.third * held.second);
    const packed_float2 first = from.places[0];
    const packed_float2 second = from.places[1];
    const packed_float2 third = from.places[2];
    const Warp_row right = warp_edge_line(second, third, 1.0 / held.second);
    const Warp_row slant = warp_edge_line(third, first, nearest * shown.fourth / held.fourth);
    const Warp_row top = warp_edge_line(first, second, nearest * shown.first / held.first);
    const packed_float4 across = warp_corner_sum(right.x, slant.x, top.x, to);
    const packed_float4 down = warp_corner_sum(right.y, slant.y, top.y, to);
    const packed_float4 origin = warp_corner_sum(right.w, slant.w, top.w, to);
    const Warp_pinned pinned = {
        .matrix = {.rows = {{across.x, across.y, 0.0F, across.w}, {down.x, down.y, 0.0F, down.w}, {0.0F, 0.0F, 1.0F, 0.0F}, {origin.x, origin.y, 0.0F, origin.w}}},
        .fits = warp_convex(held) && warp_convex(shown) ? 1U : 0U
    };
    return pinned;
}

#endif
