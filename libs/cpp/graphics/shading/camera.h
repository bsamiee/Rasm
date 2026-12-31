#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#include "primitives.h"

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __METAL_VERSION__
#define UNSEEN NAN
constexpr constant float depth_background_limit = 1e9F;
constexpr constant float2 image_to_view_axis(1.0F, -1.0F);
#else
#define UNSEEN (0.0F / 0.0F)
#endif

// --- [TYPES] ---------------------------------------------------------------------------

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
    packed_float4x4 view_to_world MEANING("Directions to the right, up and backward, and the eye");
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
    packed_float4x4 world_to_view MEANING("Columns");
    packed_float4x4 view_to_clip
        MEANING("Columns, without the jitter. Depth as the view stores it where a matrix can state that, else one over the meters of a perspective view and the meters of a parallel one");
    uint32_t exact MEANING("0 for a lens no matrix can state, whose matrices are zeros");
    uint32_t stores_depth MEANING("1 where view_to_clip gives depth as the view stores it");
} shading_camera_matrices;

typedef struct shading_camera_bend {
    packed_float2 point MEANING("Where a point lands");
    packed_float2 rates MEANING("How far it moves across for each step across, and down for each step down");
    float mixed MEANING("How far it moves across for each step down, and down for each step across");
} shading_camera_bend;

static_assert(sizeof(shading_camera_distortion) == 28U && alignof(shading_camera_distortion) == 4U);
static_assert(sizeof(shading_camera_lens) == 72U && alignof(shading_camera_lens) == 4U);
static_assert(__builtin_offsetof(shading_camera_lens, factor) == 28U && __builtin_offsetof(shading_camera_lens, distortion) == 44U);
static_assert(sizeof(shading_camera_pose) == 136U && alignof(shading_camera_pose) == 4U);
static_assert(sizeof(shading_camera_depth) == 16U && alignof(shading_camera_depth) == 4U);
static_assert(sizeof(shading_camera_view) == 160U && alignof(shading_camera_view) == 4U);
static_assert(__builtin_offsetof(shading_camera_view, depth) == 136U && __builtin_offsetof(shading_camera_view, jitter) == 152U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DISTORTION]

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

MEANING("Point of a perfect image plane that lands here, with y down. No number where none does") static inline packed_float2 shading_camera_undistorted(
    const shading_camera_distortion lens, const packed_float2 sought) {
#ifdef __METAL_VERSION__
#pragma METAL fp math_mode(safe)
#endif
    const float reach = PRECISE(sqrt)(sought.x * sought.x + sought.y * sought.y);
    const float tolerance = 2.3841858e-7F * (reach > 1.0F ? reach : 1.0F);
    packed_float2 point = {0.0F, 0.0F};
    packed_float2 step = {-sought.x, -sought.y};
    float error = reach;
    float share = 1.0F;
    for (int32_t trial = 0; trial < 64 && error > tolerance && share > 1.1920929e-7F && (step.x != 0.0F || step.y != 0.0F); trial++) {
        const packed_float2 next = {point.x - share * step.x, point.y - share * step.y};
        const shading_camera_bend bend = shading_camera_bent(lens, next);
        const packed_float2 missed = {bend.point.x - sought.x, bend.point.y - sought.y};
        const float left = PRECISE(sqrt)(missed.x * missed.x + missed.y * missed.y);
        const float area = bend.rates.x * bend.rates.y - bend.mixed * bend.mixed;
        const bool nearer = shading_camera_holds(lens, next) && bend.rates.x > 0.0F && area > 0.0F && left < error;
        point = nearer ? next : point;
        step.x = nearer ? (bend.rates.y * missed.x - bend.mixed * missed.y) / area : step.x;
        step.y = nearer ? (bend.rates.x * missed.y - bend.mixed * missed.x) / area : step.y;
        error = nearer ? left : error;
        share = nearer ? 1.0F : 0.5F * share;
    }
    const packed_float2 none = {UNSEEN, UNSEEN};
    return !shading_camera_bends(lens) ? sought : error <= 16.0F * tolerance ? point : none;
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
    const packed_float2 point = {lens.center.x + (pixel.x / STATIC_CAST(float, lens.width) - 0.5F) * lens.size.x, lens.center.y + (0.5F - pixel.y / STATIC_CAST(float, lens.height)) * lens.size.y};
    return point;
}

MEANING("Point on the ideal image plane, to the right and up, before lens distortion") static inline packed_float2 shading_camera_unprojected(
    const shading_camera_lens lens, const packed_float2 pixel) {
    const packed_float2 plane = shading_camera_plane(lens, pixel);
    const packed_float2 bent = {plane.x, -plane.y};
    const packed_float2 bare = shading_camera_undistorted(lens.distortion, bent);
    const packed_float2 point = {bare.x, -bare.y};
    return point;
}

static inline bool shading_camera_sees(const shading_camera_lens lens, const float ahead) { return lens.sweep <= 0.0F || lens.sweep >= math_tau || ahead >= PRECISE(cos)(0.5F * lens.sweep); }

static inline float shading_camera_panini_rise(const shading_camera_lens lens, const float cosine) {
    const float straightened = lens.panini.y == 0.0F ? 1.0F : cosine > 0.0F ? (cosine + lens.panini.y * (1.0F - cosine)) / cosine : 0.0F;
    return lens.panini.x + cosine > 0.0F && lens.panini.x * cosine + 1.0F > 0.0F ? straightened : 0.0F;
}

static inline packed_float3 shading_camera_heading(const shading_camera_lens lens, const packed_float2 point) {
    const packed_float3 none = {UNSEEN, UNSEEN, UNSEEN};
    switch (lens.kind) {
    case shading_camera_projection_fisheye: {
        const float radius = PRECISE(sqrt)(point.x * point.x + point.y * point.y);
        const float turned = lens.factor * radius;
        const float angle = lens.factor > 0.0F ? PRECISE(atan)(turned) / lens.factor : lens.factor < 0.0F ? PRECISE(asin)(turned) / lens.factor : radius;
        const float share = radius > 0.0F ? PRECISE(sin)(angle) / radius : 0.0F;
        const packed_float3 fisheye = {point.x * share, point.y * share, -PRECISE(cos)(angle)};
        return turned >= -1.0F && angle <= 0.5F * math_tau ? fisheye : none;
    }
    case shading_camera_projection_equirectangular: {
        const float level = PRECISE(cos)(point.y);
        const packed_float3 globe = {PRECISE(sin)(point.x) * level, PRECISE(sin)(point.y), -PRECISE(cos)(point.x) * level};
        return point.y >= -1.5707964F && point.y <= 1.5707964F ? globe : none;
    }
    case shading_camera_projection_cylindrical: {
        const packed_float3 cylinder = {PRECISE(sin)(point.x), point.y, -PRECISE(cos)(point.x)};
        return cylinder;
    }
    case shading_camera_projection_panini: {
        const float nearer = 1.0F / (1.0F + lens.panini.x);
        const float tilt = point.x * nearer;
        const float slant = PRECISE(sqrt)(1.0F + tilt * tilt);
        const float part = point.x * (1.0F - nearer) / slant;
        const float root = PRECISE(sqrt)((1.0F - part) * (1.0F + part));
        const float cosine = (root - tilt * part) / slant;
        const float rise = shading_camera_panini_rise(lens, cosine);
        const packed_float3 panini = {(tilt * root + part) / slant, point.y * (1.0F - nearer + nearer * cosine) / rise, -cosine};
        return part >= -1.0F && part <= 1.0F && rise > 0.0F ? panini : none;
    }
    case shading_camera_projection_rectilinear:
    case shading_camera_projection_orthographic:
        break;
    }
    const float spread = lens.kind == shading_camera_projection_orthographic ? 0.0F : 1.0F;
    const packed_float3 flat = {spread * point.x, spread * point.y, -1.0F};
    return flat;
}

static inline packed_float2 shading_camera_point(const shading_camera_lens lens, const packed_float3 view) {
    const packed_float2 none = {UNSEEN, UNSEEN};
    const float level = PRECISE(sqrt)(view.x * view.x + view.z * view.z);
    switch (lens.kind) {
    case shading_camera_projection_fisheye: {
        const float side = PRECISE(sqrt)(view.x * view.x + view.y * view.y);
        const float angle = PRECISE(atan2)(side, -view.z);
        const float turned = lens.factor * angle;
        const float radius = lens.factor > 0.0F ? PRECISE(tan)(turned) / lens.factor : lens.factor < 0.0F ? PRECISE(sin)(turned) / lens.factor : angle;
        const packed_float2 fisheye = {side > 0.0F ? radius * (view.x / side) : radius, side > 0.0F ? radius * (view.y / side) : 0.0F};
        return turned >= -1.5707964F && turned < 1.5707963F ? fisheye : none;
    }
    case shading_camera_projection_equirectangular:
    case shading_camera_projection_cylindrical: {
        const float turn = PRECISE(atan2)(view.x, -view.z);
        const float aside = turn - lens.center.x;
        const float whole = math_tau * __builtin_rintf(aside / math_tau);
        const packed_float2 round = {turn - whole, lens.kind == shading_camera_projection_equirectangular ? PRECISE(atan2)(view.y, level) : view.y / level};
        return round;
    }
    case shading_camera_projection_panini: {
        const float cosine = -view.z / level;
        const float rise = shading_camera_panini_rise(lens, cosine);
        const float scale = (1.0F + lens.panini.x) / (lens.panini.x + cosine) / level;
        const packed_float2 panini = {scale * view.x, scale * view.y * rise};
        return rise > 0.0F ? panini : none;
    }
    case shading_camera_projection_rectilinear:
    case shading_camera_projection_orthographic:
        break;
    }
    const float depth = lens.kind == shading_camera_projection_orthographic ? 1.0F : -view.z;
    const packed_float2 flat = {view.x / depth, view.y / depth};
    return view.z < 0.0F ? flat : none;
}

static inline packed_float3 shading_camera_unit_heading(const shading_camera_lens lens, const packed_float2 point) {
#ifdef __METAL_VERSION__
#pragma METAL fp math_mode(safe)
#endif
    const packed_float3 heading = shading_camera_heading(lens, point);
    const float length = PRECISE(sqrt)(heading.x * heading.x + heading.y * heading.y + heading.z * heading.z);
    const packed_float3 direction = {heading.x / length, heading.y / length, heading.z / length};
    const packed_float3 none = {UNSEEN, UNSEEN, UNSEEN};
    return point.x - point.x == 0.0F && point.y - point.y == 0.0F && length > 0.0F && shading_camera_sees(lens, -direction.z) ? direction : none;
}

MEANING("Unit direction in view space, right, up and backward, in which the lens sees a pixel. No number for a pixel it does not see") static inline packed_float3 shading_camera_direction(
    const shading_camera_lens lens, const packed_float2 pixel) {
    return shading_camera_unit_heading(lens, shading_camera_unprojected(lens, pixel));
}

MEANING("Pixel in which the lens shows a point of view space, or a direction of any length. No number for one it does not see") static inline packed_float2 shading_camera_image_point(
    const shading_camera_lens lens, const packed_float3 view) {
#ifdef __METAL_VERSION__
#pragma METAL fp math_mode(safe)
#endif
    const packed_float2 plane = shading_camera_point(lens, view);
    const packed_float2 bare = {plane.x, -plane.y};
    const packed_float2 bent = shading_camera_distorted(lens.distortion, bare);
    const packed_float2 pixel = {((bent.x - lens.center.x) / lens.size.x + 0.5F) * STATIC_CAST(float, lens.width), (0.5F + (bent.y + lens.center.y) / lens.size.y) * STATIC_CAST(float, lens.height)};
    const float length = PRECISE(sqrt)(view.x * view.x + view.y * view.y + view.z * view.z);
    const bool parallel = lens.kind == shading_camera_projection_orthographic;
    const packed_float2 none = {UNSEEN, UNSEEN};
    return pixel.x - pixel.x == 0.0F && pixel.y - pixel.y == 0.0F && length > 0.0F && (parallel || shading_camera_sees(lens, -view.z / length)) ? pixel : none;
}

#ifndef __METAL_VERSION__

MEANING("The view of a part of a picture, drawn this many pixels wide and high. The part is its first pixel and its size in pixels of the view, all 0 for the whole. Every pixel keeps its ray, so "
        "parts drawn apart meet") static inline shading_camera_view shading_camera_part(const shading_camera_view view, const packed_float4 part, const uint32_t width, const uint32_t height) {
    const shading_camera_lens lens = view.camera.lens;
    const float across = part.z > 0.0F && part.w > 0.0F ? part.z : STATIC_CAST(float, lens.width);
    const float down = part.z > 0.0F && part.w > 0.0F ? part.w : STATIC_CAST(float, lens.height);
    const packed_float2 middle = {part.x + 0.5F * across, part.y + 0.5F * down};
    shading_camera_view seen = view;
    seen.camera.lens.width = width;
    seen.camera.lens.height = height;
    seen.camera.lens.center = shading_camera_plane(lens, middle);
    seen.camera.lens.size.x = lens.size.x * (across / STATIC_CAST(float, lens.width));
    seen.camera.lens.size.y = lens.size.y * (down / STATIC_CAST(float, lens.height));
    seen.jitter.x = view.jitter.x * (STATIC_CAST(float, width) / across);
    seen.jitter.y = view.jitter.y * (STATIC_CAST(float, height) / down);
    return seen;
}

MEANING("Whether a lens can exist: it has pixels and a window, and its projection reaches the edge of its sweep") static inline bool shading_camera_exists(const shading_camera_lens lens) {
    const float half = 0.5F * lens.sweep;
    const bool window = lens.width > 0U && lens.height > 0U && lens.size.x > 0.0F && lens.size.y > 0.0F && __builtin_isfinite(lens.size.x) && __builtin_isfinite(lens.size.y);
    const bool centered = __builtin_isfinite(lens.center.x) && __builtin_isfinite(lens.center.y) && lens.sweep >= 0.0F && __builtin_isfinite(lens.sweep);
    const bool round = (lens.factor > 0.0F && lens.factor * half < 1.5707963F) || (lens.factor <= 0.0F && lens.factor * half >= -1.5707964F);
    const bool wide =
        lens.panini.x >= 0.0F && __builtin_isfinite(lens.panini.x) && lens.panini.y >= 0.0F && __builtin_isfinite(lens.panini.y) && shading_camera_panini_rise(lens, __builtin_cosf(half)) > 0.0F;
    return STATIC_CAST(uint32_t, lens.kind) <= shading_camera_projection_panini && window && centered && (lens.kind != shading_camera_projection_fisheye || round)
           && (lens.kind != shading_camera_projection_panini || wide);
}

MEANING("The same lens with a window in which this many pixels span an angle, centered on the axis") static inline shading_camera_lens shading_camera_spanning(
    const shading_camera_lens lens, const float angle, const float pixels) {
    const float half = 0.5F * angle;
    const packed_float3 edge = {__builtin_sinf(half), 0.0F, -__builtin_cosf(half)};
    shading_camera_lens centered = lens;
    centered.center.x = 0.0F;
    centered.center.y = 0.0F;
    const float share = 2.0F * __builtin_fabsf(shading_camera_point(centered, edge).x) / pixels;
    centered.size.x = share * STATIC_CAST(float, lens.width);
    centered.size.y = share * STATIC_CAST(float, lens.height);
    return centered;
}

MEANING("The perfect lens that shows what a bent one saw: at 0 the largest upright window without an empty pixel, at 1 the smallest that holds the whole picture") static inline shading_camera_lens
shading_camera_straightened(const shading_camera_lens lens, const float whole) {
    const uint32_t samples = 65U;
    packed_float2 low = {-__FLT_MAX__, -__FLT_MAX__};
    packed_float2 high = {__FLT_MAX__, __FLT_MAX__};
    packed_float2 lowest = high;
    packed_float2 highest = low;
    for (uint32_t sample = 0U; sample < 4U * samples; sample++) {
        const uint32_t side = sample / samples;
        const float along = STATIC_CAST(float, sample % samples) / STATIC_CAST(float, samples - 1U);
        const packed_float2 pixel = {
            (side == 0U      ? 0.0F
                : side == 1U ? 1.0F
                             : along)
                * STATIC_CAST(float, lens.width),
            (side < 2U       ? along
                : side == 2U ? 0.0F
                             : 1.0F)
                * STATIC_CAST(float, lens.height)
        };
        const packed_float2 plane = shading_camera_unprojected(lens, pixel);
        const packed_float2 at = {plane.x, -plane.y};
        low.x = side == 0U && at.x > low.x ? at.x : low.x;
        high.x = side == 1U && at.x < high.x ? at.x : high.x;
        low.y = side == 2U && at.y > low.y ? at.y : low.y;
        high.y = side == 3U && at.y < high.y ? at.y : high.y;
        lowest.x = at.x < lowest.x ? at.x : lowest.x;
        lowest.y = at.y < lowest.y ? at.y : lowest.y;
        highest.x = at.x > highest.x ? at.x : highest.x;
        highest.y = at.y > highest.y ? at.y : highest.y;
    }
    const packed_float2 first = {low.x + whole * (lowest.x - low.x), low.y + whole * (lowest.y - low.y)};
    const packed_float2 last = {high.x + whole * (highest.x - high.x), high.y + whole * (highest.y - high.y)};
    const shading_camera_distortion none = {};
    shading_camera_lens straight = lens;
    straight.distortion = none;
    straight.center.x = 0.5F * (first.x + last.x);
    straight.center.y = -0.5F * (first.y + last.y);
    straight.size.x = last.x - first.x;
    straight.size.y = last.y - first.y;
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
    const packed_float3 other = back.y * back.y < 0.5F ? north : east;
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

static inline bool shading_camera_codes_depth(const shading_camera_depth depth) { return depth.scale != 0.0F && __builtin_isfinite(depth.scale) && __builtin_isfinite(depth.offset); }

MEANING("Matrices of a view for a system that takes no other camera") static inline shading_camera_matrices shading_camera_matrices_of(const shading_camera_view view) {
    const shading_camera_lens lens = view.camera.lens;
    const packed_float4 right = view.camera.view_to_world.rows[0];
    const packed_float4 up = view.camera.view_to_world.rows[1];
    const packed_float4 back = view.camera.view_to_world.rows[2];
    const packed_float4 eye = view.camera.view_to_world.rows[3];
    const bool perspective = lens.kind == shading_camera_projection_rectilinear;
    const bool states = (perspective ? view.depth.reciprocal != 0U : view.depth.reciprocal == 0U) && shading_camera_codes_depth(view.depth);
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
        1U,
        states ? 1U : 0U
    };
    return (perspective || lens.kind == shading_camera_projection_orthographic) && !shading_camera_bends(lens.distortion) ? matrices : none;
}

MEANING("View of a system that states its camera by two matrices of columns, the first a rotation and a shift. Its lens has no size in pixels") static inline shading_camera_view
shading_camera_view_of(const packed_float4x4 world_to_view, const packed_float4x4 view_to_clip) {
    const packed_float4 first = world_to_view.rows[0];
    const packed_float4 second = world_to_view.rows[1];
    const packed_float4 third = world_to_view.rows[2];
    const packed_float4 moved = world_to_view.rows[3];
    const packed_float4 slant = view_to_clip.rows[2];
    const packed_float4 shift = view_to_clip.rows[3];
    const bool perspective = slant.w != 0.0F;
    const float wide = view_to_clip.rows[0].x;
    const float high = view_to_clip.rows[1].y;
    const float scale = perspective ? shift.z : -slant.z;
    const float offset = perspective ? slant.z : -shift.z;
    const shading_camera_view view = {
        .camera =
            {.view_to_world =
                    {{{first.x, second.x, third.x, 0.0F},
                        {first.y, second.y, third.y, 0.0F},
                        {first.z, second.z, third.z, 0.0F},
                        {-(first.x * moved.x + first.y * moved.y + first.z * moved.z),
                            -(second.x * moved.x + second.y * moved.y + second.z * moved.z),
                            -(third.x * moved.x + third.y * moved.y + third.z * moved.z),
                            1.0F}}},
                .lens =
                    {.kind = perspective ? shading_camera_projection_rectilinear : shading_camera_projection_orthographic,
                        .center = {(perspective ? slant.x : -shift.x) / wide, (perspective ? slant.y : -shift.y) / high},
                        .size = {2.0F / wide, 2.0F / high}}},
        .depth = {.scale = 1.0F / scale, .offset = offset / scale, .empty = (perspective ? scale > 0.0F : !(scale > 0.0F)) ? 0.0F : 1.0F, .reciprocal = perspective ? 1U : 0U}
    };
    return view;
}

#endif
#endif

#undef UNSEEN

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Projected {
    float2 point;
    float depth;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SCREEN_SPACE]

namespace graphics::shading {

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
    const packed_float2 plane = shading_camera_unprojected(lens, packed_float2(pixel));
    return {lens.kind == shading_camera_projection_orthographic ? float3(float2(plane), 0.0F) : float3(0.0F), float3(shading_camera_unit_heading(lens, plane))};
}

static inline auto view_point(const shading_camera_lens lens, const float2 pixel, const float depth) -> float3 {
    const Ray sight = view_ray(lens, pixel);
    return sight.origin + sight.direction * (depth / view_depth(lens, sight.direction));
}

// --- [WORLD_SPACE]

static inline auto is_surface(const float distance) -> bool { return distance > 0.0F && distance < depth_background_limit; }

MEANING("Ray of a pixel through a point of the lens, in meters right and up of its middle. All meet at the depth one over sharp, 0 for far away, and part where it is below 0")
[[gnu::always_inline]] static inline auto
world_ray(const shading_camera_pose camera, const float2 pixel, const float2 opening = float2(0.0F), const float sharp = 0.0F) -> Ray {
    const metal::float4x4 placed = transform(camera.view_to_world);
    const Ray sight = view_ray(camera.lens, pixel);
    const float3 aside(opening, 0.0F);
    const float3 toward = sight.direction - aside * (sharp * view_depth(camera.lens, sight.direction));
    return {(placed * float4(sight.origin + aside, 1.0F)).xyz, safe_normalize((placed * float4(toward, 0.0F)).xyz)};
}

[[gnu::always_inline]] static inline auto world_ray(const shading_camera_view view, const float2 pixel, const float2 opening = float2(0.0F), const float sharp = 0.0F) -> Ray {
    return world_ray(view.camera, pixel - float2(view.jitter), opening, sharp);
}

[[gnu::always_inline]] static inline auto world_point(const shading_camera_pose camera, const float2 pixel, const float depth) -> float3 {
    return (transform(camera.view_to_world) * float4(view_point(camera.lens, pixel, depth), 1.0F)).xyz;
}

[[gnu::always_inline]] static inline auto world_point(const shading_camera_view view, const float2 pixel, const float depth) -> float3 {
    return world_point(view.camera, pixel - float2(view.jitter), depth);
}

static inline auto camera_space(const shading_camera_pose camera, const float4 world) -> float3 {
    const metal::float4x4 placed = transform(camera.view_to_world);
    return (world.xyz - world.w * placed[3].xyz) * metal::float3x3(placed[0].xyz, placed[1].xyz, placed[2].xyz);
}

[[gnu::always_inline]] static inline auto camera_pixel(const shading_camera_pose camera, const float4 world) -> Projected {
    const float3 view = camera_space(camera, world);
    const bool distant = world.w == 0.0F;
    return {present(image_point(camera.lens, view), !distant || camera.lens.kind != shading_camera_projection_orthographic), distant ? INFINITY : view_depth(camera.lens, view)};
}

[[gnu::always_inline]] static inline auto camera_pixel(const shading_camera_view view, const float4 world) -> Projected {
    const Projected steady = camera_pixel(view.camera, world);
    return {steady.point + float2(view.jitter), steady.depth};
}

template <typename Camera>
static inline auto pixel_footprint(const Camera& camera, const Ray sight, const float2 pixel) -> float2 {
    const auto span = [&](const float2 offset) {
        const Ray beside = world_ray(camera, pixel + offset);
        return float2(metal::length_squared(beside.origin - sight.origin), metal::length_squared(beside.direction - sight.direction));
    };
    return metal::sqrt(metal::max(span(float2(1.0F, 0.0F)), span(float2(0.0F, 1.0F))));
}

#endif
