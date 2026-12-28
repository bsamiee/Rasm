#pragma once

#include "parameter.h"
#include "primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { shading_camera_most_trials = 64 };

#ifdef __METAL_VERSION__
#define UNSEEN NAN
constexpr constant float depth_background_limit = 1e9F;
constexpr constant float2 image_to_view_axis(1.0F, -1.0F);
#else
#define UNSEEN (0.0F / 0.0F)
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef enum __attribute__((enum_extensibility(closed))) shading_camera_projection : uint32_t {
    shading_camera_projection_rectilinear MEANING("Straight lines stay straight"),
    shading_camera_projection_orthographic MEANING("Rays are parallel, and the image plane is measured in meters"),
    shading_camera_projection_fisheye MEANING("Distance from the axis follows the angle by the factor of the lens"),
    shading_camera_projection_equirectangular MEANING("Longitude across and latitude up, in radians"),
    shading_camera_projection_cylindrical MEANING("Longitude across in radians, and height on a cylinder of radius 1"),
    shading_camera_projection_panini MEANING("A cylinder seen from behind its axis, so a wide view keeps upright lines straight")
} shading_camera_projection;

typedef struct SUBJECT(form) shading_camera_distortion {
    float k1 PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Share of its radius by which a point moves outward, for each squared radius on the image plane");
    float k2 PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "The same for the fourth power");
    float p1 PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Shift down from a lens that stands aslant to the sensor, for each squared radius");
    float p2 PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Shift to the right");
    float k3 PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "The same as k1 for the sixth power");
    float k4 PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "The same for the eighth power, which a fisheye needs");
    float fold PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Squared radius from which the picture would turn back over itself, as shading_camera_folding finds it. 0 for a lens that never does");
} shading_camera_distortion;

typedef struct SUBJECT(form) shading_camera_lens {
    shading_camera_projection kind;
    uint32_t width MEANING("Pixels across the picture");
    uint32_t height;
    packed_float2 center PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Point of the image plane at the middle of the picture, to the right and up. The plane lies one focal length ahead");
    packed_float2 size PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Width and height of the picture on the image plane");
    float factor PARAMETER(parameter_unit_one,
        -1.0F,
        1.0F,
        "Fisheye factor k. The radius at angle a is tan(k a) / k above 0, a at 0 and sin(k a) / k below: 0.5 stereographic, 0 equidistant, -0.5 equisolid, -1 orthographic");
    float sweep PARAMETER(parameter_unit_radian, 0.0F, 6.2831855F, "Angle across which the lens sees, 0 for all its projection allows");
    packed_float2 panini PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Distance of a Panini view's eye behind the axis in radii, and the share by which level lines are straightened");
    shading_camera_distortion distortion MEANING("Bend of the image plane, zeros for none");
} shading_camera_lens;

typedef struct shading_camera_pose {
    metal_packed_float4x4 view_to_world MEANING("Directions to the right, up and backward, and the eye");
    shading_camera_lens lens;
} shading_camera_pose;

typedef struct SUBJECT(form) shading_camera_depth {
    float scale PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Meters for each unit stored, or units of one over a meter");
    float offset PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Meters where 0 is stored, or one over them");
    float empty PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Stored number that marks a pixel without a surface");
    uint32_t reciprocal MEANING("1 where scale and offset give one over the meters, as a perspective depth buffer stores");

#ifdef __METAL_VERSION__
    auto operator()(const float value) const -> float {
#pragma METAL fp math_mode(safe)
        const float line = metal::fma(scale, value, offset);
        const float meters = reciprocal != 0U ? 1.0F / line : line;
        return value != empty && meters > 0.0F && meters < depth_background_limit ? meters : INFINITY;
    }

    auto stored(const float meters) const -> float { return metal::isfinite(meters) ? ((reciprocal != 0U ? 1.0F / meters : meters) - offset) / scale : empty; }

    auto octaves(const float value) const -> float {
#pragma METAL fp math_mode(safe)
        const float line = metal::fma(scale, value, offset);
        const float level = metal::copysign(1.0F, 0.5F - float(reciprocal)) * metal::fast::log2(line);
        return value != empty && line > 0.0F && level < metal::log2(depth_background_limit) ? level : INFINITY;
    }
#endif
} shading_camera_depth;

typedef struct SUBJECT(form) shading_camera_view {
    shading_camera_pose camera;
    shading_camera_depth depth;
    packed_float2 jitter PARAMETER(parameter_unit_pixel, -INFINITY, INFINITY, "Pixels the whole picture is moved right and down in this frame");
} shading_camera_view;

typedef struct shading_camera_matrices {
    metal_packed_float4x4 world_to_view MEANING("Columns");
    metal_packed_float4x4 view_to_clip
        MEANING("Columns, without the jitter. Depth as the view stores it where a matrix can state that, else one over the meters of a perspective view and the meters of a parallel one");
    uint32_t exact MEANING("0 for a lens no matrix can state, whose matrices are zeros");
} shading_camera_matrices;

static_assert(sizeof(shading_camera_distortion) == 28U && alignof(shading_camera_distortion) == 4U);
static_assert(sizeof(shading_camera_lens) == 72U && alignof(shading_camera_lens) == 4U);
static_assert(__builtin_offsetof(shading_camera_lens, factor) == 28U && __builtin_offsetof(shading_camera_lens, distortion) == 44U);
static_assert(sizeof(shading_camera_pose) == 136U && alignof(shading_camera_pose) == 4U);
static_assert(sizeof(shading_camera_depth) == 16U && alignof(shading_camera_depth) == 4U);
static_assert(sizeof(shading_camera_view) == 160U && alignof(shading_camera_view) == 4U);
static_assert(__builtin_offsetof(shading_camera_view, depth) == 136U && __builtin_offsetof(shading_camera_view, jitter) == 152U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wfloat-equal"
#pragma clang diagnostic ignored "-Wold-style-cast"

// --- [DISTORTION]

typedef struct shading_camera_bend {
    packed_float2 point MEANING("Where a point lands");
    packed_float2 rates MEANING("How far it moves across for each step across, and down for each step down");
    float mixed MEANING("How far it moves across for each step down, and down for each step across");
} shading_camera_bend;

typedef struct shading_camera_trial {
    packed_float2 point;
    packed_float2 step;
    float error;
    float share;
} shading_camera_trial;

static inline float shading_camera_length(const float x, const float y) { return PRECISE(sqrt)(x * x + y * y); }

static inline bool shading_camera_bends(const shading_camera_distortion lens) { return lens.k1 != 0.0F || lens.k2 != 0.0F || lens.k3 != 0.0F || lens.k4 != 0.0F || lens.p1 != 0.0F || lens.p2 != 0.0F; }

static inline bool shading_camera_holds(const shading_camera_distortion lens, const packed_float2 point) { return lens.fold == 0.0F || point.x * point.x + point.y * point.y <= lens.fold; }

static inline shading_camera_bend shading_camera_bent(const shading_camera_distortion lens, const packed_float2 point) {
    const float squared = point.x * point.x + point.y * point.y;
    const float radial = 1.0F + squared * (lens.k1 + squared * (lens.k2 + squared * (lens.k3 + squared * lens.k4)));
    const float rise = 2.0F * (lens.k1 + squared * (2.0F * lens.k2 + squared * (3.0F * lens.k3 + squared * 4.0F * lens.k4)));
    const float crossed = 2.0F * point.x * point.y;
    const shading_camera_bend bend = {
        {point.x * radial + lens.p1 * crossed + lens.p2 * (squared + 2.0F * point.x * point.x), point.y * radial + lens.p2 * crossed + lens.p1 * (squared + 2.0F * point.y * point.y)},
        {radial + rise * point.x * point.x + 2.0F * lens.p1 * point.y + 6.0F * lens.p2 * point.x, radial + rise * point.y * point.y + 6.0F * lens.p1 * point.y + 2.0F * lens.p2 * point.x},
        0.5F * rise * crossed + 2.0F * (lens.p1 * point.x + lens.p2 * point.y)
    };
    return bend;
}

MEANING("Where a point of a perfect image plane lands, with y down. No number past the fold") static inline packed_float2 shading_camera_distorted(
    const shading_camera_distortion lens, const packed_float2 point) {
    const packed_float2 none = {UNSEEN, UNSEEN};
    return shading_camera_holds(lens, point) ? shading_camera_bent(lens, point).point : none;
}

static inline shading_camera_trial shading_camera_tried(const shading_camera_distortion lens, const packed_float2 sought, const shading_camera_trial held) {
#ifdef __METAL_VERSION__
#pragma METAL fp math_mode(safe)
#endif
    const packed_float2 point = {held.point.x - held.share * held.step.x, held.point.y - held.share * held.step.y};
    const shading_camera_bend bend = shading_camera_bent(lens, point);
    const packed_float2 missed = {bend.point.x - sought.x, bend.point.y - sought.y};
    const float area = bend.rates.x * bend.rates.y - bend.mixed * bend.mixed;
    const float error = shading_camera_length(missed.x, missed.y);
    const shading_camera_trial nearer = {point, {(bend.rates.y * missed.x - bend.mixed * missed.y) / area, (bend.rates.x * missed.y - bend.mixed * missed.x) / area}, error, 1.0F};
    const shading_camera_trial halved = {held.point, held.step, held.error, 0.5F * held.share};
    return shading_camera_holds(lens, point) && bend.rates.x > 0.0F && area > 0.0F && error < held.error ? nearer : halved;
}

static inline float shading_camera_tolerance(const packed_float2 sought) {
    const float reach = shading_camera_length(sought.x, sought.y);
    return reach > 1.0F ? 2.3841858e-7F * reach : 2.3841858e-7F;
}

static inline bool shading_camera_seeks(const packed_float2 sought, const shading_camera_trial held) {
    return held.error > shading_camera_tolerance(sought) && held.share > 1.1920929e-7F && (held.step.x != 0.0F || held.step.y != 0.0F);
}

#ifndef __METAL_VERSION__
static inline shading_camera_trial shading_camera_settled(const shading_camera_distortion lens, const packed_float2 sought, const shading_camera_trial held, const int32_t left) {
    return left > 0 && shading_camera_seeks(sought, held) ? shading_camera_settled(lens, sought, shading_camera_tried(lens, sought, held), left - 1) : held;
}
#endif

MEANING("Point of a perfect image plane that lands here, with y down. No number where none does") static inline packed_float2 shading_camera_undistorted(
    const shading_camera_distortion lens, const packed_float2 sought) {
#ifdef __METAL_VERSION__
#pragma METAL fp math_mode(safe)
#endif
    const shading_camera_trial start = {{0.0F, 0.0F}, {-sought.x, -sought.y}, shading_camera_length(sought.x, sought.y), 1.0F};
#ifdef __METAL_VERSION__
    const shading_camera_trial found = fold(
        Steps<shading_camera_most_trials>(),
        start,
        [&](const uint, const shading_camera_trial held) { return shading_camera_tried(lens, sought, held); },
        [&](const shading_camera_trial held) { return shading_camera_bends(lens) && shading_camera_seeks(sought, held); });
#else
    const shading_camera_trial found = shading_camera_settled(lens, sought, start, shading_camera_bends(lens) ? shading_camera_most_trials : 0);
#endif
    const packed_float2 none = {UNSEEN, UNSEEN};
    return !shading_camera_bends(lens) ? sought : found.error <= 16.0F * shading_camera_tolerance(sought) ? found.point : none;
}

#ifndef __METAL_VERSION__
static inline float shading_camera_fold_step(const float term, const float exponent) { return term < 0.0F ? __builtin_powf(-4.0F * term, exponent) : 0.0F; }

static inline float shading_camera_fold_after(const shading_camera_distortion lens, const float squared, const int32_t left) {
    const float k1 = 3.0F * lens.k1;
    const float k2 = 5.0F * lens.k2;
    const float k3 = 7.0F * lens.k3;
    const float k4 = 9.0F * lens.k4;
    const float rate = 1.0F + squared * (k1 + squared * (k2 + squared * (k3 + squared * k4)));
    const float first = shading_camera_fold_step((k1 + squared * (2.0F * k2 + squared * (3.0F * k3 + squared * 4.0F * k4))) / rate, 1.0F);
    const float second = shading_camera_fold_step((k2 + squared * (3.0F * k3 + squared * 6.0F * k4)) / rate, 0.5F);
    const float third = shading_camera_fold_step((k3 + squared * 4.0F * k4) / rate, 1.0F / 3.0F);
    const float fourth = shading_camera_fold_step(k4 / rate, 0.25F);
    const float lower = first > second ? first : second;
    const float upper = third > fourth ? third : fourth;
    const float nearest = lower > upper ? lower : upper;
    const bool reached = rate <= 0.0F || nearest * squared * 2.3841858e-7F >= 1.0F || left == 0;
    return reached ? squared : nearest > 0.0F ? shading_camera_fold_after(lens, squared + 1.0F / nearest, left - 1) : 0.0F;
}

MEANING("The same bend with the radius where it folds") static inline shading_camera_distortion shading_camera_folding(const shading_camera_distortion lens) {
    const shading_camera_distortion folding = {lens.k1, lens.k2, lens.p1, lens.p2, lens.k3, lens.k4, shading_camera_fold_after(lens, 0.0F, 128)};
    return folding;
}
#endif

// --- [LENS]

static inline packed_float2 shading_camera_plane(const shading_camera_lens lens, const packed_float2 pixel) {
    const packed_float2 point = {lens.center.x + (pixel.x / (float)lens.width - 0.5F) * lens.size.x, lens.center.y + (0.5F - pixel.y / (float)lens.height) * lens.size.y};
    return point;
}

static inline packed_float2 shading_camera_pixel(const shading_camera_lens lens, const packed_float2 plane) {
    const packed_float2 pixel = {((plane.x - lens.center.x) / lens.size.x + 0.5F) * (float)lens.width, (0.5F - (plane.y - lens.center.y) / lens.size.y) * (float)lens.height};
    return pixel;
}

static inline bool shading_camera_sees(const shading_camera_lens lens, const float ahead) { return lens.sweep <= 0.0F || lens.sweep >= 6.2831855F || ahead >= PRECISE(cos)(0.5F * lens.sweep); }

static inline float shading_camera_panini_bend(const shading_camera_lens lens, const float cosine) { return cosine + lens.panini.y * (1.0F - cosine); }

static inline bool shading_camera_panini_sees(const shading_camera_lens lens, const float cosine) {
    return lens.panini.x + cosine > 0.0F && lens.panini.x * cosine + 1.0F > 0.0F && (lens.panini.y == 0.0F || (cosine > 0.0F && shading_camera_panini_bend(lens, cosine) > 0.0F));
}

static inline packed_float3 shading_camera_fisheye_heading(const shading_camera_lens lens, const packed_float2 point) {
    const float radius = shading_camera_length(point.x, point.y);
    const float turned = lens.factor * radius;
    const float angle = lens.factor > 0.0F ? PRECISE(atan)(turned) / lens.factor : lens.factor < 0.0F ? PRECISE(asin)(turned) / lens.factor : radius;
    const float share = radius > 0.0F ? PRECISE(sin)(angle) / radius : 0.0F;
    const packed_float3 heading = {point.x * share, point.y * share, -PRECISE(cos)(angle)};
    const packed_float3 none = {UNSEEN, UNSEEN, UNSEEN};
    return turned >= -1.0F && angle <= 3.1415927F ? heading : none;
}

static inline packed_float3 shading_camera_panini_heading(const shading_camera_lens lens, const packed_float2 point) {
    const float nearer = 1.0F / (1.0F + lens.panini.x);
    const float tilt = point.x * nearer;
    const float length = shading_camera_length(1.0F, tilt);
    const float part = point.x * (1.0F - nearer) / length;
    const float root = PRECISE(sqrt)((1.0F - part) * (1.0F + part));
    const float cosine = (root - tilt * part) / length;
    const float rise = point.y * (1.0F - nearer + nearer * cosine) * (lens.panini.y == 0.0F ? 1.0F : cosine / shading_camera_panini_bend(lens, cosine));
    const packed_float3 heading = {(tilt * root + part) / length, rise, -cosine};
    const packed_float3 none = {UNSEEN, UNSEEN, UNSEEN};
    return part >= -1.0F && part <= 1.0F && shading_camera_panini_sees(lens, cosine) ? heading : none;
}

static inline packed_float3 shading_camera_round_heading(const float turn, const float rise, const float level) {
    const packed_float3 heading = {PRECISE(sin)(turn) * level, rise, -PRECISE(cos)(turn) * level};
    return heading;
}

static inline packed_float3 shading_camera_flat_heading(const packed_float2 point, const float spread) {
    const packed_float3 heading = {spread * point.x, spread * point.y, -1.0F};
    return heading;
}

static inline packed_float3 shading_camera_heading(const shading_camera_lens lens, const packed_float2 point) {
    const packed_float3 none = {UNSEEN, UNSEEN, UNSEEN};
    switch (lens.kind) {
    case shading_camera_projection_rectilinear:
        return shading_camera_flat_heading(point, 1.0F);
    case shading_camera_projection_orthographic:
        return shading_camera_flat_heading(point, 0.0F);
    case shading_camera_projection_fisheye:
        return shading_camera_fisheye_heading(lens, point);
    case shading_camera_projection_equirectangular:
        return point.y >= -1.5707964F && point.y <= 1.5707964F ? shading_camera_round_heading(point.x, PRECISE(sin)(point.y), PRECISE(cos)(point.y)) : none;
    case shading_camera_projection_cylindrical:
        return shading_camera_round_heading(point.x, point.y, 1.0F);
    case shading_camera_projection_panini:
        return shading_camera_panini_heading(lens, point);
    }
    return shading_camera_flat_heading(point, 1.0F);
}

MEANING("Unit direction in view space, right, up and backward, in which the lens sees a pixel. No number for a pixel it does not see") static inline packed_float3 shading_camera_direction(
    const shading_camera_lens lens, const packed_float2 pixel) {
#ifdef __METAL_VERSION__
#pragma METAL fp math_mode(safe)
#endif
    const packed_float2 plane = shading_camera_plane(lens, pixel);
    const packed_float2 bent = {plane.x, -plane.y};
    const packed_float2 bare = shading_camera_undistorted(lens.distortion, bent);
    const packed_float2 point = {bare.x, -bare.y};
    const packed_float3 heading = shading_camera_heading(lens, point);
    const float length = PRECISE(sqrt)(heading.x * heading.x + heading.y * heading.y + heading.z * heading.z);
    const packed_float3 direction = {heading.x / length, heading.y / length, heading.z / length};
    const packed_float3 none = {UNSEEN, UNSEEN, UNSEEN};
    return point.x - point.x == 0.0F && point.y - point.y == 0.0F && length > 0.0F && shading_camera_sees(lens, -direction.z) ? direction : none;
}

static inline float shading_camera_fisheye_radius(const float factor, const float angle) {
    const float turned = factor * angle;
    const float radius = factor > 0.0F ? PRECISE(tan)(turned) / factor : factor < 0.0F ? PRECISE(sin)(turned) / factor : angle;
    return turned < 1.5707963F && turned >= -1.5707964F ? radius : UNSEEN;
}

static inline packed_float2 shading_camera_fisheye_point(const shading_camera_lens lens, const packed_float3 heading) {
    const float side = shading_camera_length(heading.x, heading.y);
    const float radius = shading_camera_fisheye_radius(lens.factor, PRECISE(atan2)(side, -heading.z));
    const packed_float2 point = {side > 0.0F ? radius * (heading.x / side) : radius, side > 0.0F ? radius * (heading.y / side) : 0.0F};
    return point;
}

static inline packed_float2 shading_camera_round_point(const shading_camera_lens lens, const packed_float3 heading) {
    const float level = shading_camera_length(heading.x, heading.z);
    const float turn = PRECISE(atan2)(heading.x, -heading.z);
    const float aside = turn - lens.center.x;
    const packed_float2 point = {
        turn
            - (aside > 3.1415927F     ? 6.2831855F
                : aside < -3.1415927F ? -6.2831855F
                                      : 0.0F),
        lens.kind == shading_camera_projection_equirectangular ? PRECISE(atan2)(heading.y, level) : heading.y / level
    };
    return point;
}

static inline packed_float2 shading_camera_panini_point(const shading_camera_lens lens, const packed_float3 heading) {
    const float level = shading_camera_length(heading.x, heading.z);
    const float cosine = -heading.z / level;
    const float scale = (1.0F + lens.panini.x) / (lens.panini.x + cosine) / level;
    const packed_float2 point = {scale * heading.x, scale * heading.y * (lens.panini.y == 0.0F ? 1.0F : shading_camera_panini_bend(lens, cosine) / cosine)};
    const packed_float2 none = {UNSEEN, UNSEEN};
    return shading_camera_panini_sees(lens, cosine) ? point : none;
}

static inline packed_float2 shading_camera_flat_point(const packed_float3 view, const float depth) {
    const packed_float2 point = {view.x / depth, view.y / depth};
    const packed_float2 none = {UNSEEN, UNSEEN};
    return view.z < 0.0F ? point : none;
}

static inline packed_float2 shading_camera_point(const shading_camera_lens lens, const packed_float3 view) {
    switch (lens.kind) {
    case shading_camera_projection_rectilinear:
        return shading_camera_flat_point(view, -view.z);
    case shading_camera_projection_orthographic:
        return shading_camera_flat_point(view, 1.0F);
    case shading_camera_projection_fisheye:
        return shading_camera_fisheye_point(lens, view);
    case shading_camera_projection_equirectangular:
    case shading_camera_projection_cylindrical:
        return shading_camera_round_point(lens, view);
    case shading_camera_projection_panini:
        return shading_camera_panini_point(lens, view);
    }
    return shading_camera_flat_point(view, -view.z);
}

MEANING("Pixel in which the lens shows a point of view space, or a direction of any length. No number for one it does not see") static inline packed_float2 shading_camera_image_point(
    const shading_camera_lens lens, const packed_float3 view) {
#ifdef __METAL_VERSION__
#pragma METAL fp math_mode(safe)
#endif
    const packed_float2 plane = shading_camera_point(lens, view);
    const packed_float2 bare = {plane.x, -plane.y};
    const packed_float2 bent = shading_camera_bends(lens.distortion) ? shading_camera_distorted(lens.distortion, bare) : bare;
    const packed_float2 landed = {bent.x, -bent.y};
    const packed_float2 pixel = shading_camera_pixel(lens, landed);
    const float length = PRECISE(sqrt)(view.x * view.x + view.y * view.y + view.z * view.z);
    const bool parallel = lens.kind == shading_camera_projection_orthographic;
    const packed_float2 none = {UNSEEN, UNSEEN};
    return pixel.x - pixel.x == 0.0F && pixel.y - pixel.y == 0.0F && length > 0.0F && (parallel || shading_camera_sees(lens, -view.z / length)) ? pixel : none;
}

#ifndef __METAL_VERSION__

MEANING("The view of a part of a picture, drawn this many pixels wide and high. The part is its first pixel and its size in pixels of the view, all 0 for the whole. Every pixel keeps its ray, so "
        "parts drawn apart meet") static inline shading_camera_view shading_camera_part(const shading_camera_view view, const packed_float4 part, const uint32_t width, const uint32_t height) {
    const shading_camera_lens lens = view.camera.lens;
    const float across = part.z > 0.0F && part.w > 0.0F ? part.z : (float)lens.width;
    const float down = part.z > 0.0F && part.w > 0.0F ? part.w : (float)lens.height;
    const packed_float2 middle = {part.x + 0.5F * across, part.y + 0.5F * down};
    shading_camera_view seen = view;
    seen.camera.lens.width = width;
    seen.camera.lens.height = height;
    seen.camera.lens.center = shading_camera_plane(lens, middle);
    seen.camera.lens.size.x = lens.size.x * (across / (float)lens.width);
    seen.camera.lens.size.y = lens.size.y * (down / (float)lens.height);
    seen.jitter.x = view.jitter.x * ((float)width / across);
    seen.jitter.y = view.jitter.y * ((float)height / down);
    return seen;
}

MEANING("Whether a lens can exist: it has pixels and a window, and its projection reaches the edge of its sweep") static inline bool shading_camera_exists(const shading_camera_lens lens) {
    const float half = 0.5F * lens.sweep;
    const bool window = lens.width > 0U && lens.height > 0U && lens.size.x > 0.0F && lens.size.y > 0.0F && lens.size.x - lens.size.x == 0.0F && lens.size.y - lens.size.y == 0.0F;
    const bool centered = lens.center.x - lens.center.x == 0.0F && lens.center.y - lens.center.y == 0.0F && lens.sweep >= 0.0F;
    const bool round = (lens.factor > 0.0F && lens.factor * half < 1.5707963F) || (lens.factor <= 0.0F && lens.factor * half >= -1.5707964F);
    const bool wide = lens.panini.x >= 0.0F && shading_camera_panini_sees(lens, __builtin_cosf(half));
    return window && centered && (lens.kind != shading_camera_projection_fisheye || round) && (lens.kind != shading_camera_projection_panini || wide);
}

MEANING("The same lens with a window in which this many pixels span an angle, centered on the axis") static inline shading_camera_lens shading_camera_spanning(
    const shading_camera_lens lens, const float angle, const float pixels) {
    const float half = 0.5F * angle;
    const packed_float3 edge = {__builtin_sinf(half), 0.0F, -__builtin_cosf(half)};
    const bool round = lens.kind == shading_camera_projection_equirectangular || lens.kind == shading_camera_projection_cylindrical;
    const float reach = lens.kind == shading_camera_projection_fisheye ? shading_camera_fisheye_radius(lens.factor, half) : round ? half : shading_camera_point(lens, edge).x;
    const float share = 2.0F * reach / pixels;
    shading_camera_lens centered = lens;
    centered.center.x = 0.0F;
    centered.center.y = 0.0F;
    centered.size.x = share * (float)lens.width;
    centered.size.y = share * (float)lens.height;
    return centered;
}

typedef struct shading_camera_border {
    packed_float2 low MEANING("Farthest the left and the top edge reach inward");
    packed_float2 high MEANING("Farthest the right and the bottom edge reach inward");
    packed_float2 lowest;
    packed_float2 highest;
} shading_camera_border;

static inline float shading_camera_least(const float a, const float b) { return a < b || b != b ? a : b; }

static inline shading_camera_border shading_camera_border_within(const shading_camera_lens lens, const uint32_t first, const uint32_t count) {
    const float along = (float)(first % 65U) / 64.0F;
    const uint32_t side = first / 65U;
    const packed_float2 pixel = {(side == 0U ? 0.0F : side == 1U ? 1.0F : along) * (float)lens.width, (side < 2U ? along : side == 2U ? 0.0F : 1.0F) * (float)lens.height};
    const packed_float2 plane = shading_camera_plane(lens, pixel);
    const packed_float2 bent = {plane.x, -plane.y};
    const packed_float2 at = shading_camera_undistorted(lens.distortion, bent);
    const float endless = __FLT_MAX__;
    const shading_camera_border one = {{side == 0U ? at.x : -endless, side == 2U ? at.y : -endless}, {side == 1U ? at.x : endless, side == 3U ? at.y : endless}, at, at};
    const shading_camera_border before = count > 1U ? shading_camera_border_within(lens, first, count / 2U) : one;
    const shading_camera_border after = count > 1U ? shading_camera_border_within(lens, first + count / 2U, count - count / 2U) : one;
    const shading_camera_border border = {
        {-shading_camera_least(-before.low.x, -after.low.x), -shading_camera_least(-before.low.y, -after.low.y)},
        {shading_camera_least(before.high.x, after.high.x), shading_camera_least(before.high.y, after.high.y)},
        {shading_camera_least(before.lowest.x, after.lowest.x), shading_camera_least(before.lowest.y, after.lowest.y)},
        {-shading_camera_least(-before.highest.x, -after.highest.x), -shading_camera_least(-before.highest.y, -after.highest.y)}
    };
    return border;
}

MEANING("The perfect lens that shows what a bent one saw: at 0 the largest upright window without an empty pixel, at 1 the smallest that holds the whole picture") static inline shading_camera_lens
shading_camera_straightened(const shading_camera_lens lens, const float whole) {
    const shading_camera_border border = shading_camera_border_within(lens, 0U, 260U);
    const packed_float2 low = {border.low.x + whole * (border.lowest.x - border.low.x), border.low.y + whole * (border.lowest.y - border.low.y)};
    const packed_float2 high = {border.high.x + whole * (border.highest.x - border.high.x), border.high.y + whole * (border.highest.y - border.high.y)};
    const shading_camera_distortion none = {};
    shading_camera_lens straight = lens;
    straight.distortion = none;
    straight.center.x = 0.5F * (low.x + high.x);
    straight.center.y = -0.5F * (low.y + high.y);
    straight.size.x = high.x - low.x;
    straight.size.y = high.y - low.y;
    return straight;
}

#if __STDC_HOSTED__
// --- [POSE]

static inline packed_float3 shading_camera_unit(const float x, const float y, const float z) {
    const float length = __builtin_sqrtf(x * x + y * y + z * z);
    const packed_float3 unit = {x / length, y / length, z / length};
    return unit;
}

MEANING("Camera at an eye that looks at a target, upright along a third direction. Another axis takes its place where the camera looks along it") static inline shading_camera_pose
shading_camera_look_at(const packed_float3 eye, const packed_float3 target, const packed_float3 up, const shading_camera_lens lens) {
    const packed_float3 back = shading_camera_unit(eye.x - target.x, eye.y - target.y, eye.z - target.z);
    const packed_float3 level = shading_camera_unit(up.x, up.y, up.z);
    const float along = back.x * level.x + back.y * level.y + back.z * level.z;
    const packed_float3 east = {1.0F, 0.0F, 0.0F};
    const packed_float3 north = {0.0F, 1.0F, 0.0F};
    const packed_float3 other = back.x * back.x < 0.5F ? east : north;
    const packed_float3 held = along * along < 0.999999F ? level : other;
    const packed_float3 right = shading_camera_unit(held.y * back.z - held.z * back.y, held.z * back.x - held.x * back.z, held.x * back.y - held.y * back.x);
    const shading_camera_pose pose = {
        {{{right.x, right.y, right.z, 0.0F},
            {back.y * right.z - back.z * right.y, back.z * right.x - back.x * right.z, back.x * right.y - back.y * right.x, 0.0F},
            {back.x, back.y, back.z, 0.0F},
            {eye.x, eye.y, eye.z, 1.0F}}},
        lens
    };
    return pose;
}

MEANING("Matrices of a view for a system that takes no other camera") static inline shading_camera_matrices shading_camera_matrices_of(const shading_camera_view view) {
    const shading_camera_lens lens = view.camera.lens;
    const packed_float4 right = view.camera.view_to_world.rows[0];
    const packed_float4 up = view.camera.view_to_world.rows[1];
    const packed_float4 back = view.camera.view_to_world.rows[2];
    const packed_float4 eye = view.camera.view_to_world.rows[3];
    const bool perspective = lens.kind == shading_camera_projection_rectilinear;
    const bool states = perspective == (view.depth.reciprocal != 0U);
    const float scale = states ? 1.0F / view.depth.scale : 1.0F;
    const float offset = states ? view.depth.offset * scale : 0.0F;
    const float across = 2.0F / lens.size.x;
    const float over = 2.0F / lens.size.y;
    const shading_camera_matrices none = {};
    const shading_camera_matrices matrices = {
        {{{right.x, up.x, back.x, 0.0F},
            {right.y, up.y, back.y, 0.0F},
            {right.z, up.z, back.z, 0.0F},
            {-(right.x * eye.x + right.y * eye.y + right.z * eye.z), -(up.x * eye.x + up.y * eye.y + up.z * eye.z), -(back.x * eye.x + back.y * eye.y + back.z * eye.z), 1.0F}}},
        {{{across, 0.0F, 0.0F, 0.0F},
            {0.0F, over, 0.0F, 0.0F},
            {perspective ? across * lens.center.x : 0.0F, perspective ? over * lens.center.y : 0.0F, perspective ? offset : -scale, perspective ? -1.0F : 0.0F},
            {perspective ? 0.0F : -across * lens.center.x, perspective ? 0.0F : -over * lens.center.y, perspective ? scale : -offset, perspective ? 0.0F : 1.0F}}},
        1U
    };
    return (perspective || lens.kind == shading_camera_projection_orthographic) && !shading_camera_bends(lens.distortion) ? matrices : none;
}
#endif
#endif

#pragma clang diagnostic pop

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

// --- [SHADER_OPERATIONS] ---------------------------------------------------------------

#ifdef __METAL_VERSION__
struct Projected {
    float2 point;
    float depth;
};

namespace shading {

static inline auto clip_to_ndc(const float2 pixel, const float2 size) -> float2 { return pixel / size * float2(2.0F, -2.0F) + float2(-1.0F, 1.0F); }

static inline auto ndc_to_pixel(const float2 ndc, const float2 size) -> float2 { return (ndc * float2(0.5F, -0.5F) + 0.5F) * size; }

static inline auto on_screen(const float4 clip, const uint2 size) -> float4 { return float4(ndc_to_pixel(clip.xy / clip.w, float2(size)), clip.z / clip.w, clip.w); }

}

// --- [VIEW_SPACE]

static inline auto extent_of(const shading_camera_lens lens) -> float2 { return float2(float(lens.width), float(lens.height)); }

static inline auto direction(const shading_camera_lens lens, const float2 pixel) -> float3 { return float3(shading_camera_direction(lens, packed_float2(pixel))); }

static inline auto image_point(const shading_camera_lens lens, const float3 view) -> float2 { return float2(shading_camera_image_point(lens, packed_float3(view))); }

static inline auto view_depth(const shading_camera_lens lens, const float3 view) -> float {
    return lens.kind == shading_camera_projection_rectilinear || lens.kind == shading_camera_projection_orthographic ? -view.z : metal::length(view);
}

static inline auto view_ray(const shading_camera_lens lens, const float2 pixel) -> Ray {
    const float2 plane = float2(shading_camera_plane(lens, packed_float2(pixel)));
    return {lens.kind == shading_camera_projection_orthographic ? float3(plane, 0.0F) : float3(0.0F), direction(lens, pixel)};
}

static inline auto view_point(const shading_camera_lens lens, const float2 pixel, const float depth) -> float3 {
    const Ray sight = view_ray(lens, pixel);
    return sight.origin + sight.direction * (depth / view_depth(lens, sight.direction));
}

// --- [WORLD_SPACE]

static inline auto is_surface(const float distance) -> bool { return distance > 0.0F && distance < depth_background_limit; }

[[gnu::always_inline]] static inline auto world_ray(const shading_camera_pose camera, const float2 pixel) -> Ray {
    const metal::float4x4 placed = transform(camera.view_to_world);
    const Ray sight = view_ray(camera.lens, pixel);
    return {(placed * float4(sight.origin, 1.0F)).xyz, safe_normalize((placed * float4(sight.direction, 0.0F)).xyz)};
}

[[gnu::always_inline]] static inline auto world_point(const shading_camera_pose camera, const float2 pixel, const float depth) -> float3 {
    return (transform(camera.view_to_world) * float4(view_point(camera.lens, pixel, depth), 1.0F)).xyz;
}

[[gnu::always_inline]] static inline auto camera_pixel(const shading_camera_pose camera, const float4 world) -> Projected {
    const metal::float4x4 placed = transform(camera.view_to_world);
    const float3 view = (world.xyz - world.w * placed[3].xyz) * metal::float3x3(placed[0].xyz, placed[1].xyz, placed[2].xyz);
    const bool distant = world.w == 0.0F;
    return {present(image_point(camera.lens, view), !distant || camera.lens.kind != shading_camera_projection_orthographic), distant ? INFINITY : view_depth(camera.lens, view)};
}

[[gnu::always_inline]] static inline auto world_ray(const shading_camera_view view, const float2 pixel) -> Ray { return world_ray(view.camera, pixel - float2(view.jitter)); }

static inline auto pixel_footprint(const shading_camera_pose camera, const Ray sight, const float2 pixel) -> float2 {
    const auto span = [&](const float2 offset) {
        const Ray beside = world_ray(camera, pixel + offset);
        return float2(metal::length_squared(beside.origin - sight.origin), metal::length_squared(beside.direction - sight.direction));
    };
    return metal::sqrt(metal::max(span(float2(1.0F, 0.0F)), span(float2(0.0F, 1.0F))));
}

[[gnu::always_inline]] static inline auto world_point(const shading_camera_view view, const float2 pixel, const float depth) -> float3 {
    return world_point(view.camera, pixel - float2(view.jitter), depth);
}

[[gnu::always_inline]] static inline auto camera_pixel(const shading_camera_view view, const float4 world) -> Projected {
    const Projected steady = camera_pixel(view.camera, world);
    return {steady.point + float2(view.jitter), steady.depth};
}
#endif
