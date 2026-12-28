#pragma once

#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { iris_most_blades = 256, imaging_iris_stop_limit = 12 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(form) metal_iris_parameters {
    int32_t blades PARAMETER(parameter_unit_one, 3, iris_most_blades, "Blades of the lens, each of them an edge of the opening") USUAL(5, 15);
    float rotation PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of the whole opening") USUAL(-3.1415927F, 3.1415927F);
    float roundness PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Bend of each edge, 1 for a round opening, 0 for straight blades and below 0 for blades that curve inward");
    float obstruction PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the radius a mirror hides in the middle");
    float squeeze PARAMETER(parameter_unit_one, 0.125F, 8.0F, "Height of the opening over its width");
    float circumradius SUPPLIED("Distance from the middle to a corner, as blades and roundness give it. 1 is the radius of a blur");
    float skew PARAMETER(parameter_unit_radian, 0.0F, 0.2F, "Most an edge is turned from its even place, which turns its spikes and parts those of two opposite edges") USUAL(0.0F, 0.03F);
    float play PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Most an edge stands in or out as a share of the opening, which makes one spike brighter than the next") USUAL(0.0F, 0.08F);
    uint32_t seed SEED("Which edges stray and how far. It stays with the lens, so every lamp shows the same uneven star");
} metal_iris_parameters;

typedef struct SUBJECT(form) imaging_iris_stop {
    float f_number PARAMETER(parameter_unit_one, 0.5F, 128.0F, "Stop the opening was seen at") USUAL(1.2F, 22.0F);
    float roundness PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Bend of each edge there");
    float turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn the blades have made by then, which turns the spikes of a star as the lens closes") USUAL(-3.1415927F, 3.1415927F);
} imaging_iris_stop;

typedef struct imaging_iris_closing {
    imaging_iris_stop stops MEANING("The opening at some stops, by rising f-number")[imaging_iris_stop_limit];
    uint32_t count COUNTS("stops");
} imaging_iris_closing;

static_assert(sizeof(metal_iris_parameters) == 36U && alignof(metal_iris_parameters) == 4U && __builtin_offsetof(metal_iris_parameters, skew) == 24U);
static_assert(sizeof(imaging_iris_stop) == 12U && sizeof(imaging_iris_closing) == 148U && alignof(imaging_iris_closing) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STOPS]

#ifndef __METAL_VERSION__
MEANING("Distance from the middle to a corner of an opening as large as a circle of radius 1") static inline float imaging_iris_circumradius(const int32_t blades, const float roundness) {
    const float count = blades > 3 ? blades & 0xFFFF : 3;
    const float half_turn = 3.14159265F / count;
    const float half_chord = __builtin_sinf(half_turn);
    const float bend = half_chord * roundness;
    const float squared = bend * bend;
    const float segment = squared < 4.0e-3F ? 2.0F / 3.0F * bend * (1.0F + 0.3F * squared) : (__builtin_asinf(bend) - bend * __builtin_sqrtf(1.0F - squared)) / squared;
    return __builtin_sqrtf(half_turn / (half_chord * (__builtin_cosf(half_turn) + half_chord * segment)));
}

MEANING("The opening of a lens closed to this f-number. Its shape and turn pass evenly from stop to stop, and hold beyond the first and the last") static inline metal_iris_parameters
imaging_iris_closed(metal_iris_parameters iris, const imaging_iris_closing closing, const float f_number) {
    imaging_iris_stop from = closing.stops[0];
    imaging_iris_stop to = closing.stops[0];
    for (uint32_t at = 1U; at < closing.count; at++) {
        const imaging_iris_stop next = closing.stops[at % imaging_iris_stop_limit];
        to = to.f_number <= f_number ? next : to;
        from = next.f_number <= f_number ? next : from;
    }
    const float share = to.f_number > from.f_number && f_number > from.f_number ? __builtin_log2f(f_number / from.f_number) / __builtin_log2f(to.f_number / from.f_number) : 0.0F;
    iris.roundness = closing.count > 0U ? from.roundness + share * (to.roundness - from.roundness) : iris.roundness;
    iris.rotation += from.turn + share * (to.turn - from.turn);
    iris.circumradius = imaging_iris_circumradius(iris.blades, iris.roundness);
    return iris;
}
#endif

#ifdef __METAL_VERSION__

struct Iris_boundary {
    float sector;
    float phase;
    float curvature;
    float scale;
    metal_iris_parameters iris;
    int nearby;

    auto apothem() const -> float { return scale / (1.0F + curvature); }

    auto strayed(const int index) const -> float2 {
        const int count = metal::max(3, iris.blades);
        const uint word = mixed_word(iris.seed ^ mixed_word(uint((index % count + count) % count) + 1U));
        return float2(iris.skew, iris.play) * (float2(word & 0xFFFFU, word >> 16U) / 32767.5F - 1.0F);
    }

    auto reach(const float angle, const int index) const -> float {
        const float2 moved = strayed(index);
        const float2 local = bearing(angle - metal::fma(sector, float(index) + 0.5F, phase + moved.x));
        const float sine = curvature * local.y;
        const float inside = metal::fma(-sine, sine, 1.0F);
        const float met = metal::fma(curvature, local.x, metal::sqrt(metal::max(inside, 0.0F)));
        return inside >= 0.0F && met > FLT_EPSILON ? (1.0F + moved.y) * scale / met : FLT_MAX;
    }

    auto corner(const int index) const -> float {
        const float even = metal::fma(sector, float(index), phase);
        const auto met = [&] {
            const float2 around = fold(Steps<16U>(), even + 0.35F * sector * float2(-1.0F, 1.0F), [&](const uint, const float2 held) {
                const float middle = 0.5F * (held.x + held.y);
                return reach(middle, index - 1) > reach(middle, index) ? float2(held.x, middle) : float2(middle, held.y);
            });
            return 0.5F * (around.x + around.y);
        };
        return nearby > 0 ? met() : even;
    }

    auto operator()(const float angle) const -> float {
        const auto polygon = [&] {
            const float relative = angle - phase + sector * 0.5F;
            const float2 local = bearing(metal::fma(-sector, metal::rint(relative / sector), relative));
            const float sine = curvature * local.y;
            return scale / (curvature * local.x + metal::sqrt(metal::fma(-sine, sine, 1.0F)));
        };
        const auto uneven = [&] {
            const int own = int(metal::floor((angle - phase) / sector));
            return fold(Steps<uint(iris_most_blades) + 1U>(uint(2 * nearby + 1)), FLT_MAX, [&](const uint step, const float held) { return metal::min(held, reach(angle, own + int(step) - nearby)); });
        };
        return nearby > 0 ? uneven() : sector > 0.0F ? polygon() : scale;
    }

    auto outline(const float2 point) const -> float2 {
        const float angle = sector > 0.0F && metal::any(point != 0.0F) ? metal::precise::atan2(point.y, point.x) : 0.0F;
        const float rim = (*this)(angle);
        return float2(safe_div(metal::length(point), rim), rim);
    }
};

// --- [BOUNDARIES]

static inline auto iris_circular(const metal_iris_parameters iris) -> bool { return iris.roundness >= 1.0F || metal::cospi(1.0F / float(metal::max(3, iris.blades))) == 1.0F; }

static inline auto iris_uneven(const metal_iris_parameters iris) -> bool { return !iris_circular(iris) && (iris.skew > 0.0F || iris.play > 0.0F); }

static inline auto iris_radius(const metal_iris_parameters iris) -> Iris_boundary {
    const auto polygon = [&] {
        const int count = metal::max(3, iris.blades);
        const float half_turn = 1.0F / float(count);
        const float roundness = metal::clamp(iris.roundness, -1.0F, 1.0F);
        const float apothem = metal::cospi(half_turn);
        const float chord = roundness * metal::sinpi(half_turn);
        const float root = metal::sqrt(metal::fma(-chord, chord, 1.0F));
        const float curvature = roundness > 0.0F ? (1.0F - roundness) * (1.0F + roundness) / (root + roundness * apothem) : root - roundness * apothem;
        const float scale = iris.circumradius * metal::fma(2.0F * apothem, curvature, roundness);
        const float sector = math_tau * half_turn;
        const auto neighbors = [&] {
            const float play = metal::clamp(iris.play, 0.0F, 0.5F);
            const float nearest = (1.0F - play) * (1.0F + curvature) / (1.0F + play);
            const float cosine = (metal::fma(nearest, nearest, curvature * curvature) - 1.0F) / (2.0F * nearest * curvature);
            return metal::min(int(metal::ceil((metal::acos(metal::clamp(cosine, -1.0F, 1.0F)) + iris.skew) / sector + 0.5F)), count / 2);
        };
        const bool uneven = iris_uneven(iris);
        return Iris_boundary{sector, coordinate_remainder(-iris.rotation, uneven ? math_tau : sector), curvature, scale, iris, uneven ? neighbors() : 0};
    };
    return iris_circular(iris) ? Iris_boundary{0.0F, 0.0F, 0.0F, iris.circumradius, iris, 0} : polygon();
}

static inline auto iris_area(const metal_iris_parameters iris) -> float {
    const auto blades = [&] {
        const float count = float(metal::max(3, iris.blades));
        const float half_chord = metal::sinpi(1.0F / count);
        const float chord = half_chord * metal::clamp(iris.roundness, -1.0F, 1.0F);
        const float squared = chord * chord;
        const float segment =
            metal::abs(chord) > metal::sqrt(metal::sqrt(FLT_EPSILON)) ? metal::asin(chord) - chord * metal::sqrt(1.0F - squared) : (2.0F / 3.0F) * chord * squared * (1.0F + 0.3F * squared);
        return count * half_chord * (metal::cospi(1.0F / count) + half_chord * safe_div(segment, squared));
    };
    const auto uneven = [&] {
        const Iris_boundary boundary = iris_radius(iris);
        const float half_sector = 0.5F * boundary.sector;
        const float squared = fold(Steps<2U * uint(iris_most_blades)>(2U * uint(metal::max(3, iris.blades))), 0.0F, [&](const uint part, const float held) {
            const float2 angles = boundary.phase + half_sector * (float(part) + 0.5F + 0.5F * metal::rsqrt(3.0F) * float2(-1.0F, 1.0F));
            return held + metal::length_squared(float2(boundary(angles.x), boundary(angles.y)));
        });
        return 0.25F * half_sector * squared;
    };
    const auto even = [&] { return (iris_circular(iris) ? M_PI_F : blades()) * iris.circumradius * iris.circumradius; };
    const float obstruction = metal::saturate(iris.obstruction);
    return (iris_uneven(iris) ? uneven() : even()) * ((1.0F - obstruction) * (1.0F + obstruction)) / iris.squeeze;
}

static inline auto iris_point(const metal_iris_parameters iris, const float2 square) -> float2 {
    const Iris_boundary boundary = iris_radius(with<&metal_iris_parameters::circumradius>(iris, 1.0F));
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

[[gnu::always_inline]] static inline auto iris_outline(const metal_iris_parameters iris) {
    return [axes = float2(iris.squeeze, 1.0F), boundary = iris_radius(iris)](const float2 point) __attribute__((always_inline)) { return boundary.outline(point * axes); };
}

// --- [WEIGHTS]

static inline auto iris_radii(const float radius, const float fringe) -> float3 {
    return radius * float3(1.0F - metal::max(fringe, 0.0F), 1.0F - metal::abs(fringe) / 2.0F, 1.0F + metal::min(fringe, 0.0F));
}

[[gnu::always_inline]] static inline auto iris_cat_eye(const metal_iris_parameters iris, const float2 radial) {
    const float2 axes = float2(iris.squeeze, 1.0F);
    const float2 direction = safe_normalize(radial * axes);
    const float clipping = metal::length(radial);
    return [=](const float2 offset, const float4 radii) __attribute__((always_inline)) -> float4 {
        const float2 point = offset * axes;
        const float4 edge = radii * iris.circumradius;
        const float4 shift = edge * clipping;
        const float4 distance = metal::sqrt(metal::fma(shift, shift + 2.0F * metal::abs(metal::dot(point, direction)), float4(metal::length_squared(point))));
        const float4 open = metal::saturate(edge + 0.5F - metal::length(point));
        const float4 clipped = metal::saturate(edge + 0.5F - distance);
        return metal::select(metal::saturate(safe_div(clipped, open, float4(1.0F))), float4(1.0F), radii == 0.0F || clipping == 0.0F);
    };
}

static inline auto iris_channels(const float3 rgb) -> float4 { return float4(rgb, (rgb.x + rgb.y + rgb.z) * (1.0F / 3.0F)); }

[[gnu::always_inline]] static inline auto iris_weights(const metal_iris_parameters iris, const float fringe) {
    return [obstruction = metal::saturate(iris.obstruction), spread = iris_radii(1.0F, fringe)](const float2 outline, const auto radius, const float ramp) __attribute__((always_inline)) {
        const float3 outer = (radius * outline.y) * spread;
        const float distance = outline.x * outline.y;
        const auto disk = [&](const float3 edge) {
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
