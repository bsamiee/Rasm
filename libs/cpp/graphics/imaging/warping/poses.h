#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/drift.h"
#include "graphics/shading/random/hash.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { warp_most_octaves = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Warp_shake {
    packed_float2 amplitude MEANING("Farthest the picture moves right and down, in short sides");
    float rotation PARAMETER(parameter_unit_radian, 0.0F, 6.2831853F, "Farthest it turns about its middle") USUAL(0.0F, 0.1F);
    float zoom PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Doublings of size it gains or loses at most") USUAL(0.0F, 0.2F);
    float sway PARAMETER(parameter_unit_hertz, 0.0F, 1000.0F, "Slow changes of direction a second") USUAL(0.1F, 2.0F);
    float tremor PARAMETER(parameter_unit_hertz, 0.0F, 1000.0F, "Fast changes of direction a second") USUAL(3.0F, 15.0F);
    float tremble PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the motion at the fast rate");
    float coupling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the turn that follows the slow motion to the side, as a body leaning");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of an octave over the one below it") USUAL(0.3F, 0.7F);
    uint32_t octaves PARAMETER(parameter_unit_one, 1, warp_most_octaves, "Layers of motion, each twice as fast as the one before");
    uint32_t seed;
} Warp_shake;

typedef struct Warp_corners {
    packed_float2 places MEANING("Top left, top right, bottom right and bottom left, in pixels")[4];
} Warp_corners;

typedef struct Warp_pinned {
    metal_packed_float4x4 matrix MEANING("Takes a point among the first corners to its place among the second, for row vectors");
    uint32_t fits MEANING("1 where both outlines are convex and go around the same way, 0 where no such view exists");
} Warp_pinned;

static_assert(sizeof(Warp_shake) == 44U && alignof(Warp_shake) == 4U);
static_assert(sizeof(Warp_corners) == 32U && sizeof(Warp_pinned) == 68U && alignof(Warp_pinned) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wold-style-cast"

// --- [SHAKE]

static inline packed_float2 warp_layered(const uint32_t field, const uint32_t octaves, const float roughness, const float place) {
    const float knot = __builtin_floorf(place);
    const float past = place - knot;
    const float share = past * past * (3.0F - 2.0F * past);
    const float level = (1.0F - share) * drift_draw(field, (uint32_t)knot) + share * drift_draw(field, (uint32_t)knot + 1U);
    const packed_float2 none = {0.0F, 0.0F};
    const packed_float2 finer = octaves > 1U ? warp_layered(mixed_word(field ^ octaves), octaves - 1U, roughness, 2.0F * place) : none;
    const packed_float2 sum = {__builtin_fmaxf(-1.0F, __builtin_fminf(level / 3.0F, 1.0F)) + roughness * finer.x, 1.0F + roughness * finer.y};
    return sum;
}

static inline float warp_drift(const uint32_t field, const Warp_shake shake, const float rate, const float seconds) {
    const packed_float2 sum = warp_layered(field, shake.octaves < warp_most_octaves ? shake.octaves : warp_most_octaves, shake.roughness, rate * seconds + 16384.0F);
    return sum.x / sum.y;
}

static inline float warp_shaken(const Warp_shake shake, const uint32_t lane, const float seconds) {
    const uint32_t field = mixed_word(mixed_word(shake.seed) ^ lane);
    const float slow = warp_drift(field, shake, shake.sway, seconds);
    const float fast = warp_drift(mixed_word(field), shake, shake.tremor, seconds);
    return slow + shake.tremble * (fast - slow);
}

static inline metal_packed_float4x4 warp_shake_at(const Warp_shake shake, const float seconds, const packed_float2 extent) {
    const float side = __builtin_fminf(extent.x, extent.y);
    const float leaning = warp_drift(mixed_word(mixed_word(shake.seed)), shake, shake.sway, seconds);
    const float free = warp_shaken(shake, 2U, seconds);
    const float angle = shake.rotation * (free + shake.coupling * (leaning - free));
    const float scale = __builtin_exp2f(-shake.zoom * warp_shaken(shake, 3U, seconds));
    const float cosine = scale * __builtin_cosf(angle);
    const float sine = scale * __builtin_sinf(angle);
    const packed_float2 middle = {0.5F * extent.x, 0.5F * extent.y};
    const packed_float2 moved = {middle.x + side * shake.amplitude.x * warp_shaken(shake, 0U, seconds), middle.y + side * shake.amplitude.y * warp_shaken(shake, 1U, seconds)};
    const metal_packed_float4x4 pose = {
        .rows = {
            {cosine, sine, 0.0F, 0.0F}, {-sine, cosine, 0.0F, 0.0F}, {0.0F, 0.0F, 1.0F, 0.0F}, {middle.x - cosine * moved.x + sine * moved.y, middle.y - sine * moved.x - cosine * moved.y, 0.0F, 1.0F}
        }
    };
    return pose;
}

// --- [CORNERS]

typedef struct Warp_row {
    double x;
    double y;
    double w;
} Warp_row;

typedef struct Warp_outline {
    Warp_row across MEANING("Images of the unit square's axes and origin, for row vectors");
    Warp_row down;
    Warp_row origin;
    double turn MEANING("1 where the corners go around to the right, -1 to the left, 0 where they fold or meet");
} Warp_outline;

static inline Warp_row warp_crossed(const Warp_row first, const Warp_row second) {
    const Warp_row crossed = {first.y * second.w - first.w * second.y, first.w * second.x - first.x * second.w, first.x * second.y - first.y * second.x};
    return crossed;
}

static inline double warp_corner_turn(const packed_float2 before, const packed_float2 at, const packed_float2 after) {
    return ((double)at.x - (double)before.x) * ((double)after.y - (double)at.y) - ((double)at.y - (double)before.y) * ((double)after.x - (double)at.x);
}

static inline Warp_outline warp_outline(const Warp_corners corners) {
    const packed_float2 first = corners.places[0];
    const packed_float2 second = corners.places[1];
    const packed_float2 third = corners.places[2];
    const packed_float2 fourth = corners.places[3];
    const double top = warp_corner_turn(fourth, first, second);
    const double right = warp_corner_turn(first, second, third);
    const double bottom = warp_corner_turn(second, third, fourth);
    const double left = warp_corner_turn(third, fourth, first);
    const double across_x = (double)second.x - (double)third.x;
    const double across_y = (double)second.y - (double)third.y;
    const double down_x = (double)fourth.x - (double)third.x;
    const double down_y = (double)fourth.y - (double)third.y;
    const double rest_x = (double)first.x - (double)fourth.x - across_x;
    const double rest_y = (double)first.y - (double)fourth.y - across_y;
    const double area = across_x * down_y - down_x * across_y;
    const double near_across = (rest_x * down_y - down_x * rest_y) / area;
    const double near_down = (across_x * rest_y - rest_x * across_y) / area;
    const Warp_outline outline = {
        .across = {(double)second.x * (1.0 + near_across) - (double)first.x, (double)second.y * (1.0 + near_across) - (double)first.y, near_across},
        .down = {(double)fourth.x * (1.0 + near_down) - (double)first.x, (double)fourth.y * (1.0 + near_down) - (double)first.y, near_down},
        .origin = {(double)first.x, (double)first.y, 1.0},
        .turn = top > 0.0 && right > 0.0 && bottom > 0.0 && left > 0.0   ? 1.0
                : top < 0.0 && right < 0.0 && bottom < 0.0 && left < 0.0 ? -1.0
                                                                         : 0.0
    };
    return outline;
}

static inline Warp_row warp_joined(const Warp_outline outline, const double across, const double down, const double origin) {
    const Warp_row joined = {
        across * outline.across.x + down * outline.down.x + origin * outline.origin.x,
        across * outline.across.y + down * outline.down.y + origin * outline.origin.y,
        across * outline.across.w + down * outline.down.w + origin * outline.origin.w
    };
    return joined;
}

static inline Warp_pinned warp_pinned(const Warp_corners from, const Warp_corners to) {
    const Warp_outline first = warp_outline(from);
    const Warp_outline second = warp_outline(to);
    const Warp_row across = warp_crossed(first.down, first.origin);
    const Warp_row down = warp_crossed(first.origin, first.across);
    const Warp_row origin = warp_crossed(first.across, first.down);
    const Warp_row x = warp_joined(second, across.x, down.x, origin.x);
    const Warp_row y = warp_joined(second, across.y, down.y, origin.y);
    const Warp_row w = warp_joined(second, across.w, down.w, origin.w);
    const packed_float2 corner = from.places[0];
    const double depth = (double)corner.x * x.w + (double)corner.y * y.w + w.w;
    const double scale = depth != 0.0 ? 1.0 / depth : 0.0;
    const Warp_pinned pinned = {
        .matrix =
            {.rows =
                    {{(float)(scale * x.x), (float)(scale * x.y), 0.0F, (float)(scale * x.w)},
                        {(float)(scale * y.x), (float)(scale * y.y), 0.0F, (float)(scale * y.w)},
                        {0.0F, 0.0F, 1.0F, 0.0F},
                        {(float)(scale * w.x), (float)(scale * w.y), 0.0F, (float)(scale * w.w)}}},
        .fits = first.turn * second.turn > 0.0 ? 1U : 0U
    };
    return pinned;
}

// --- [PROJECTIONS]

static inline bool warp_panini_fits(const metal_projection_parameters lens) {
    const float half_angle = 0.5F * lens.sweep;
    const float cosine = __builtin_cosf(half_angle);
    const float sine = __builtin_sinf(half_angle);
    const float squeeze = lens.panini.y;
    const bool across = lens.panini.x >= 0.0F && lens.panini.x + cosine > 0.0F && lens.panini.x * cosine + 1.0F > 0.0F;
    const bool down = squeeze == 0.0F || (cosine > 0.0F && squeeze * sine * sine / (1.0F + cosine) + cosine > 0.0F);
    return half_angle > 0.0F && half_angle < 3.1415927F && across && down;
}

static inline bool warp_projection_fits(const metal_projection_parameters lens) {
    const float turn = 6.2831853F;
    const bool window = lens.size.x > 0.0F && lens.size.y > 0.0F;
    const bool extent = lens.width > 0U && lens.height > 0U;
    switch (lens.kind) {
    case metal_projection_code_rectilinear:
    case metal_projection_code_orthographic:
    case metal_projection_code_cylindrical:
        return extent && window;
    case metal_projection_code_fitted:
    case metal_projection_code_equirectangular:
        return extent;
    case metal_projection_code_equidistant:
        return extent && lens.sweep > 0.0F;
    case metal_projection_code_equisolid:
        return extent && lens.sweep > 0.0F && lens.sweep <= turn && lens.focal_ratio > 0.0F;
    case metal_projection_code_stereographic:
        return extent && lens.sweep > 0.0F && lens.sweep < turn;
    case metal_projection_code_panini:
        return extent && warp_panini_fits(lens);
    }
    return false;
}

#pragma clang diagnostic pop
#endif
