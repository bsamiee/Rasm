#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_iris_most_blades = 256, imaging_iris_stop_limit = 12 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(form) imaging_iris {
    int32_t blades PARAMETER(parameter_unit_one, 3, imaging_iris_most_blades, "Blades of the lens, each of them an edge of the opening") USUAL(5, 15);
    float rotation PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of the whole opening") USUAL(-3.1415927F, 3.1415927F);
    float roundness PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Bend of each edge, 1 for a round opening, 0 for straight blades and below 0 for blades that curve inward");
    float obstruction PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the radius a mirror hides in the middle");
    float squeeze PARAMETER(parameter_unit_one, 0.125F, 8.0F, "Height of the opening over its width");
    float circumradius SUPPLIED("Distance from the middle to a corner, as imaging_iris_circumradius gives it. 1 is the radius of a blur");
    float skew PARAMETER(parameter_unit_radian, 0.0F, 0.2F, "Most an edge is turned from its even place, which turns its spikes and parts those of two opposite edges") USUAL(0.0F, 0.03F);
    float play PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Most an edge stands in or out as a share of the opening, which makes one spike brighter than the next") USUAL(0.0F, 0.08F);
    uint32_t seed SEED("Which edges stray and how far. It stays with the lens, so every lamp shows the same uneven star");
} imaging_iris;

typedef struct SUBJECT(form) imaging_iris_stop {
    float f_number PARAMETER(parameter_unit_one, 0.0F, 128.0F, "Stop the opening was seen at") USUAL(1.2F, 22.0F);
    float roundness PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Bend of each edge there");
    float turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn the blades have made by then, which turns the spikes of a star as the lens closes") USUAL(-3.1415927F, 3.1415927F);
} imaging_iris_stop;

typedef struct imaging_iris_closing {
    imaging_iris_stop stops MEANING("The opening at some stops, by rising f-number")[imaging_iris_stop_limit];
    uint32_t count COUNTS("stops");
} imaging_iris_closing;

static_assert(sizeof(imaging_iris) == 36U && alignof(imaging_iris) == 4U && __builtin_offsetof(imaging_iris, skew) == 24U);
static_assert(sizeof(imaging_iris_stop) == 12U && sizeof(imaging_iris_closing) == 148U && alignof(imaging_iris_closing) == 4U);

#if __STDC_HOSTED__ || defined(__METAL_VERSION__)

typedef struct imaging_iris_boundary {
    imaging_iris iris;
    float sector MEANING("Turn from one blade to the next, 0 for a round opening");
    float phase MEANING("Angle of the first corner");
    float curvature;
    float scale;
    int32_t nearby MEANING("Blades on each side of a direction that can bound it there, 0 where all of them stand evenly");

#ifdef __METAL_VERSION__
    auto apothem() const -> float { return scale / (1.0F + curvature); }

    auto area() const -> float;
    auto operator()(float angle) const -> float;
    auto outline(float2 point) const -> float2;
#endif
} imaging_iris_boundary;

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STOPS]

#ifndef __METAL_VERSION__

MEANING("Distance from the middle to a corner of an opening as large as a circle of radius 1") static inline float imaging_iris_circumradius(const int32_t blades, const float roundness) {
    const float count = STATIC_CAST(float, blades > 3 ? blades : 3);
    const float half_turn = 3.14159265F / count;
    const float half_chord = __builtin_sinf(half_turn);
    const float bend = half_chord * roundness;
    const float squared = bend * bend;
    const float segment = squared < 4.0e-3F ? 2.0F / 3.0F * bend * (1.0F + 0.3F * squared) : (__builtin_asinf(bend) - bend * __builtin_sqrtf(1.0F - squared)) / squared;
    return __builtin_sqrtf(half_turn / (half_chord * (__builtin_cosf(half_turn) + half_chord * segment)));
}

MEANING("The opening of a lens closed to this f-number. Its shape and turn pass evenly from stop to stop, and hold beyond the first and the last") static inline imaging_iris imaging_iris_closed(
    imaging_iris iris, const imaging_iris_closing closing, const float f_number) {
    const imaging_iris_stop open = {.f_number = 0.0F, .roundness = iris.roundness, .turn = 0.0F};
    imaging_iris_stop from = closing.count > 0U ? closing.stops[0] : open;
    imaging_iris_stop to = from;
    for (uint32_t at = 1U; at < imaging_iris_stop_limit && at < closing.count && to.f_number <= f_number; ++at) {
        to = closing.stops[at % imaging_iris_stop_limit];
        from = to.f_number <= f_number ? to : from;
    }
    const float share =
        from.f_number > 0.0F && to.f_number > from.f_number && f_number > from.f_number ? __builtin_log2f(f_number / from.f_number) / __builtin_log2f(to.f_number / from.f_number) : 0.0F;
    iris.roundness = from.roundness + share * (to.roundness - from.roundness);
    iris.rotation += from.turn + share * (to.turn - from.turn);
    iris.circumradius = imaging_iris_circumradius(iris.blades, iris.roundness);
    return iris;
}

#endif

#if __STDC_HOSTED__ || defined(__METAL_VERSION__)

// --- [BOUNDARIES]

static inline int32_t imaging_iris_blades(const imaging_iris iris) { return iris.blades > 3 ? iris.blades : 3; }

MEANING("Turn of a blade away from its even place, and the share of the opening it stands out by") static inline packed_float2 imaging_iris_strayed(const imaging_iris iris, const int32_t blade) {
    const int32_t count = imaging_iris_blades(iris);
    const uint32_t word = shading_mixed_word(iris.seed ^ shading_mixed_word(STATIC_CAST(uint32_t, (blade % count + count) % count) + 1U));
    const packed_float2 strayed = {iris.skew * (STATIC_CAST(float, word & 0xFFFFU) / 32767.5F - 1.0F), iris.play * (STATIC_CAST(float, word >> 16U) / 32767.5F - 1.0F)};
    return strayed;
}

MEANING("Angle an edge faces, along which its light bends the farthest") static inline float imaging_iris_facing(const imaging_iris_boundary boundary, const int32_t blade) {
    const float even = boundary.sector * (STATIC_CAST(float, blade) + 0.5F) + boundary.phase;
    return boundary.nearby > 0 ? even + imaging_iris_strayed(boundary.iris, blade).x : even;
}

MEANING("Distance from the middle to the edge of one blade in a direction, the largest number where it never meets it") static inline float imaging_iris_reach(
    const imaging_iris_boundary boundary, const float angle, const int32_t blade) {
    const packed_float2 even = {0.0F, 0.0F};
    const packed_float2 strayed = boundary.nearby > 0 ? imaging_iris_strayed(boundary.iris, blade) : even;
    const float turned = angle - (boundary.sector * (STATIC_CAST(float, blade) + 0.5F) + boundary.phase + strayed.x);
    const float sine = boundary.curvature * SCALAR(sin)(turned);
    const float inside = 1.0F - sine * sine;
    const float met = boundary.curvature * SCALAR(cos)(turned) + SCALAR(sqrt)(inside > 0.0F ? inside : 0.0F);
    return inside >= 0.0F && met > __FLT_EPSILON__ ? (1.0F + strayed.y) * boundary.scale / met : __FLT_MAX__;
}

MEANING("Distance from the middle to the rim in a direction") static inline float imaging_iris_rim(const imaging_iris_boundary boundary, const float angle) {
    const int32_t own = boundary.sector > 0.0F ? STATIC_CAST(int32_t, SCALAR(floor)((angle - boundary.phase) / boundary.sector)) : 0;
    float nearest = boundary.sector > 0.0F ? imaging_iris_reach(boundary, angle, own) : boundary.scale;
    for (int32_t away = 1; away <= imaging_iris_most_blades / 2 && away <= boundary.nearby; ++away) {
        nearest = SCALAR(fmin)(nearest, SCALAR(fmin)(imaging_iris_reach(boundary, angle, own - away), imaging_iris_reach(boundary, angle, own + away)));
    }
    return nearest;
}

MEANING("Angle at which one blade takes the rim over from the one before it") static inline float imaging_iris_meeting(const imaging_iris_boundary boundary, const int32_t blade) {
    const float even = boundary.sector * STATIC_CAST(float, blade) + boundary.phase;
    float low = even - 0.35F * boundary.sector;
    float high = even + 0.35F * boundary.sector;
    for (uint32_t step = 0U; step < 16U && boundary.nearby > 0; ++step) {
        const float middle = 0.5F * (low + high);
        const bool passed = imaging_iris_reach(boundary, middle, blade - 1) > imaging_iris_reach(boundary, middle, blade);
        low = passed ? low : middle;
        high = passed ? middle : high;
    }
    return 0.5F * (low + high);
}

MEANING("Straight parts that follow the rim closely enough for waves that turn so many radians on their way across it, the same number for each blade") static inline uint32_t imaging_iris_parts(
    const imaging_iris_boundary boundary, const float turned) {
    const uint32_t stated = STATIC_CAST(uint32_t, imaging_iris_blades(boundary.iris));
    const uint32_t blades = stated < STATIC_CAST(uint32_t, imaging_iris_most_blades) ? stated : STATIC_CAST(uint32_t, imaging_iris_most_blades);
    const uint32_t most = STATIC_CAST(uint32_t, imaging_iris_most_blades) / blades;
    const float needed = SCALAR(ceil)(0.5F * math_tau * SCALAR(sqrt)(turned) / STATIC_CAST(float, blades));
    const uint32_t curved = needed < STATIC_CAST(float, most) ? STATIC_CAST(uint32_t, needed > 1.0F ? needed : 1.0F) : most;
    return boundary.sector == 0.0F ? STATIC_CAST(uint32_t, imaging_iris_most_blades) : blades * (boundary.iris.roundness != 0.0F ? curved : 1U);
}

MEANING("Corner of the rim as so many straight parts follow it, counted around from the first blade") static inline packed_float2 imaging_iris_corner(
    const imaging_iris_boundary boundary, const uint32_t at, const uint32_t count) {
    const uint32_t each = boundary.nearby > 0 ? count / STATIC_CAST(uint32_t, imaging_iris_blades(boundary.iris)) : 1U;
    const uint32_t parts = each > 1U ? each : 1U;
    const int32_t blade = STATIC_CAST(int32_t, at / parts);
    const uint32_t step = at % parts;
    const float first = boundary.nearby > 0 ? imaging_iris_meeting(boundary, blade) : 0.0F;
    const float angle = boundary.nearby > 0 ? (step > 0U ? first + STATIC_CAST(float, step) / STATIC_CAST(float, parts) * (imaging_iris_meeting(boundary, blade + 1) - first) : first)
                                            : boundary.phase + math_tau * STATIC_CAST(float, at) / STATIC_CAST(float, count);
    const float rim = boundary.nearby > 0 ? imaging_iris_reach(boundary, angle, blade) : imaging_iris_rim(boundary, angle);
    const packed_float2 corner = {rim * SCALAR(cos)(angle) / boundary.iris.squeeze, rim * SCALAR(sin)(angle)};
    return corner;
}

MEANING("Segment along the rim in xy, and its midpoint in zw") static inline packed_float4 imaging_iris_edge(const imaging_iris_boundary boundary, const uint32_t at, const uint32_t count) {
    const packed_float2 from = imaging_iris_corner(boundary, at, count);
    const packed_float2 to = imaging_iris_corner(boundary, at + 1U, count);
    const packed_float4 edge = {to.x - from.x, to.y - from.y, 0.5F * (to.x + from.x), 0.5F * (to.y + from.y)};
    return edge;
}

MEANING("Blades on each side of a direction whose edges can still lie nearer than its own once they stray") static inline int32_t imaging_iris_nearby(
    const imaging_iris iris, const float curvature, const float sector) {
    const float play = iris.play < 0.5F ? iris.play : 0.5F;
    const float nearest = (1.0F - play) * (1.0F + curvature) / (1.0F + play);
    const float cosine = (nearest * nearest + curvature * curvature - 1.0F) / (2.0F * nearest * curvature);
    const float met = SCALAR(acos)(cosine > 1.0F ? 1.0F : cosine < -1.0F ? -1.0F : cosine);
    const int32_t wanted = STATIC_CAST(int32_t, SCALAR(ceil)((met + iris.skew) / sector + 0.5F));
    const int32_t opposite = imaging_iris_blades(iris) / 2;
    return wanted < opposite ? wanted : opposite;
}

MEANING("The rim of an opening, ready to be measured in any direction") static inline imaging_iris_boundary imaging_iris_bounds(const imaging_iris iris) {
    const float half_turn = 0.5F * math_tau / STATIC_CAST(float, imaging_iris_blades(iris));
    const bool round = iris.roundness >= 1.0F;
    const bool uneven = !round && (iris.skew > 0.0F || iris.play > 0.0F);
    const float roundness = iris.roundness > -1.0F ? iris.roundness : -1.0F;
    const float apothem = SCALAR(cos)(half_turn);
    const float chord = roundness * SCALAR(sin)(half_turn);
    const float root = SCALAR(sqrt)(1.0F - chord * chord);
    const float curvature = roundness > 0.0F ? (1.0F - roundness) * (1.0F + roundness) / (root + roundness * apothem) : root - roundness * apothem;
    const float sector = 2.0F * half_turn;
    const float period = uneven ? math_tau : sector;
    const imaging_iris_boundary boundary = {
        .iris = iris,
        .sector = round ? 0.0F : sector,
        .phase = round ? 0.0F : -iris.rotation - period * SCALAR(rint)(-iris.rotation / period),
        .curvature = round ? 0.0F : curvature,
        .scale = round ? iris.circumradius : iris.circumradius * (2.0F * apothem * curvature + roundness),
        .nearby = uneven ? imaging_iris_nearby(iris, curvature, sector) : 0
    };
    return boundary;
}

#endif

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BOUNDARIES]

inline auto imaging_iris_boundary::operator()(const float angle) const -> float { return imaging_iris_rim(*this, angle); }

inline auto imaging_iris_boundary::outline(const float2 point) const -> float2 {
    const float angle = sector > 0.0F && metal::any(point != 0.0F) ? metal::precise::atan2(point.y, point.x) : 0.0F;
    const float rim = (*this)(angle);
    return float2(safe_div(metal::length(point), rim), rim);
}

inline auto imaging_iris_boundary::area() const -> float {
    const auto uneven = [&] {
        const float half_sector = 0.5F * sector;
        const float squared = fold(Steps<2U * uint(imaging_iris_most_blades)>(2U * uint(imaging_iris_blades(iris))), 0.0F, [&](const uint part, const float held) {
            const float2 angles = phase + half_sector * (float(part) + 0.5F + 0.5F * metal::rsqrt(3.0F) * float2(-1.0F, 1.0F));
            return held + metal::length_squared(float2((*this)(angles.x), (*this)(angles.y)));
        });
        return 0.25F * half_sector * squared;
    };
    const float obstruction = metal::saturate(iris.obstruction);
    return (nearby > 0 ? uneven() : M_PI_F) * ((1.0F - obstruction) * (1.0F + obstruction)) / iris.squeeze;
}

// --- [GEOMETRY]

MEANING("Area of the opening over the square of its radius. Even blades hold as much as a circle, as their circumradius is worked out for that") static inline auto iris_area(const imaging_iris iris)
    -> float {
    return imaging_iris_bounds(iris).area();
}

static inline auto iris_point(const imaging_iris iris, const float2 square) -> float2 {
    const imaging_iris_boundary boundary = imaging_iris_bounds(with<&imaging_iris::circumradius>(iris, 1.0F));
    const float obstruction = metal::saturate(iris.obstruction);
    const float reach = iris.circumradius * metal::sqrt(metal::mix(obstruction * obstruction, 1.0F, square.y));
    const auto blade = [&] {
        const float across = square.x * math_tau / boundary.sector;
        const float index = metal::floor(across);
        const float share = metal::fma(2.0F, across - index, -1.0F);
        const float corner = metal::sin(0.5F * boundary.sector);
        const float bend = (1.0F - boundary.curvature) * (1.0F + boundary.curvature) / boundary.scale;
        const auto swept = [&](const float height) {
            const float sine = bend * height;
            const float squared = sine * sine;
            const float cosine = metal::sqrt(1.0F - squared);
            const float sag = height * sine / (1.0F + cosine);
            const float segment = squared < metal::sqrt(FLT_EPSILON) ? sine * metal::fma(squared, 0.075F, 1.0F / 6.0F) : (metal::asin(sine) - sine) / squared;
            return float3(height * metal::fma(height, segment, boundary.apothem()), boundary.apothem() + sag / cosine, boundary.apothem() - sag);
        };
        const float target = share * swept(corner).x;
        const float height = fold(Steps<2U>(), share * corner, [&](const uint, const float held) {
            const float3 reached = swept(held);
            return held - (reached.x - target) / reached.y;
        });
        return rotation(boundary.phase + boundary.sector * (index - 0.5F)) * float2(swept(height).z, height);
    };
    const float2 even = boundary.sector > 0.0F ? blade() : bearing(math_tau * square.x);
    const auto uneven = [&] { return boundary(metal::precise::atan2(even.y, even.x)) * metal::normalize(even); };
    return (boundary.nearby > 0 ? uneven() : even) * reach * float2(1.0F / iris.squeeze, 1.0F);
}

[[gnu::always_inline]] static inline auto iris_outline(const imaging_iris iris) {
    return [axes = float2(iris.squeeze, 1.0F), boundary = imaging_iris_bounds(iris)](const float2 point) { return boundary.outline(point * axes); };
}

// --- [WEIGHTS]

static inline auto iris_radii(const float radius, const float fringe) -> float3 {
    return radius * float3(1.0F - metal::max(fringe, 0.0F), 1.0F - metal::abs(fringe) / 2.0F, 1.0F + metal::min(fringe, 0.0F));
}

[[gnu::always_inline]] static inline auto iris_cat_eye(const imaging_iris iris, const float2 radial, const float around) {
    const float2 axes = float2(iris.squeeze, 1.0F);
    const float2 direction = safe_normalize(radial * axes);
    const float clipping = metal::length(radial);
    return [=](const float2 offset, const float4 radii) -> float4 {
        const float2 point = offset * axes;
        const float4 edge = radii * iris.circumradius;
        const float4 shift = edge * clipping;
        const float4 distance = metal::sqrt(metal::fma(shift, shift + 2.0F * metal::abs(metal::dot(point, direction)), float4(metal::length_squared(point))));
        const float4 open = metal::saturate(edge + 0.5F - metal::length(point));
        const float4 clipped = metal::saturate(around * edge + 0.5F - distance);
        return metal::select(metal::saturate(safe_div(clipped, open, float4(1.0F))), float4(1.0F), radii == 0.0F || clipping == 0.0F);
    };
}

static inline auto iris_channels(const float3 rgb) -> float4 { return float4(rgb, (rgb.x + rgb.y + rgb.z) * (1.0F / 3.0F)); }

[[gnu::always_inline]] static inline auto iris_weights(const imaging_iris iris, const float fringe) {
    return [obstruction = metal::saturate(iris.obstruction), spread = iris_radii(1.0F, fringe)](const float2 outline, const auto radius, const float ramp) __attribute__((always_inline)) {
        const float3 outer = (radius * outline.y) * spread;
        const float distance = outline.x * outline.y;
        const auto disk = [&](const float3 edge) __attribute__((always_inline)) {
            const float3 band = metal::min(float3(ramp), 2.0F * edge);
            const float3 hard = metal::select(float3(0.0F), float3(1.0F), edge > 0.0F && distance <= edge);
            return metal::select(hard, metal::saturate(safe_div(edge - distance, band) + 0.5F), band > 0.0F);
        };
        return iris_channels(metal::max(disk(outer) - disk(obstruction * outer), 0.0F));
    };
}

// --- [INTEGRATION]

template <typename T>
static inline auto iris_disc_mass(const T radius, const float4 box) -> T {
    const auto quadrant = [&](const float4 bounds) {
        const float4 at = metal::max(bounds, 0.0F);
        const auto chord = [&](const T distance) { return metal::sqrt(metal::max(radius - distance, T(0.0F)) * (radius + distance)); };
        const T first = metal::min(radius, T(at.x));
        const T last = metal::min(radius, T(at.z));
        const T flat = metal::clamp(chord(T(at.w)), first, last);
        const T cap = metal::clamp(chord(T(at.y)), flat, last);
        const T run = cap - flat;
        const T left = chord(flat);
        const T right = chord(cap);
        const T rise = safe_div(run * (cap + flat), left + right);
        const T angle = 2.0F * metal::asin(metal::saturate(safe_div(metal::sqrt(run * run + rise * rise), 2.0F * radius)));
        const T squared = angle * angle;
        const T segment = metal::select(angle - metal::sin(angle), angle * squared * (1.0F - squared / 20.0F) / 6.0F, squared < metal::sqrt(FLT_EPSILON));
        return (flat - first) * (at.w - at.y) + run * (0.5F * (left + right) - at.y) + (0.5F * radius * radius) * segment;
    };
    return quadrant(box) + quadrant(float4(-box.z, box.y, -box.x, box.w)) + quadrant(float4(box.x, -box.w, box.z, -box.y)) + quadrant(-box.zwxy);
}

#endif
