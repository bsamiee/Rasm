#pragma once

#include "primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct metal_iris_parameters {
    int32_t blades;
    float rotation;
    float roundness;
    float obstruction;
    float squeeze;
    float circumradius;
} metal_iris_parameters;

enum { iris_most_blades = 256 };

static_assert(sizeof(metal_iris_parameters) == 24U && alignof(metal_iris_parameters) == 4U);

#ifdef __METAL_VERSION__

struct Iris_boundary {
    float sector;
    float phase;
    float curvature;
    float scale;

    auto apothem() const -> float { return scale / (1.0F + curvature); }

    auto edge(const float2 direction, const float2 axis) const -> float {
        const float2 local = direction * rotation(axis);
        const float sine = curvature * local.y;
        return scale / (curvature * local.x + metal::sqrt(metal::fma(-sine, sine, 1.0F)));
    }

    auto operator()(const float angle) const -> float {
        const auto polygon = [&] {
            const float relative = angle - phase + sector * 0.5F;
            const float folded = metal::fma(-sector, metal::rint(relative / sector), relative);
            return edge(bearing(folded), float2(1.0F, 0.0F));
        };
        return sector > 0.0F ? polygon() : scale;
    }

    auto outline(const float2 point) const -> float2 {
        const float angle = sector > 0.0F && metal::any(point != 0.0F) ? metal::precise::atan2(point.y, point.x) : 0.0F;
        const float rim = (*this)(angle);
        return float2(safe_div(metal::length(point), rim), rim);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BOUNDARIES]

static inline auto iris_circular(const metal_iris_parameters iris) -> bool { return iris.roundness >= 1.0F || metal::cospi(1.0F / float(metal::max(3, iris.blades))) == 1.0F; }

static inline auto iris_radius(const metal_iris_parameters iris) -> Iris_boundary {
    const auto polygon = [&] {
        const float half_turn = 1.0F / float(metal::max(3, iris.blades));
        const float roundness = metal::saturate(iris.roundness);
        const float apothem = metal::cospi(half_turn);
        const float chord = roundness * metal::sinpi(half_turn);
        const float root = metal::sqrt(metal::fma(-chord, chord, 1.0F));
        const float curvature = (1.0F - roundness) * (1.0F + roundness) / (root + roundness * apothem);
        const float scale = iris.circumradius * metal::fma(2.0F * apothem, curvature, roundness);
        const float sector = math_tau * half_turn;
        return Iris_boundary{sector, coordinate_remainder(-iris.rotation, sector), curvature, scale};
    };
    return iris_circular(iris) ? Iris_boundary{0.0F, 0.0F, 0.0F, iris.circumradius} : polygon();
}

static inline auto iris_area(const metal_iris_parameters iris) -> float {
    const auto blades = [&] {
        const float count = float(metal::max(3, iris.blades));
        const float half_chord = metal::sinpi(1.0F / count);
        const float chord = half_chord * metal::saturate(iris.roundness);
        const float squared = chord * chord;
        const float segment = chord > metal::sqrt(metal::sqrt(FLT_EPSILON)) ? metal::asin(chord) - chord * metal::sqrt(1.0F - squared) : (2.0F / 3.0F) * chord * squared * (1.0F + 0.3F * squared);
        return count * half_chord * (metal::cospi(1.0F / count) + half_chord * safe_div(segment, squared));
    };
    const float outer = iris_circular(iris) ? M_PI_F : blades();
    const float obstruction = metal::saturate(iris.obstruction);
    return outer * iris.circumradius * iris.circumradius * ((1.0F - obstruction) * (1.0F + obstruction)) / iris.squeeze;
}

static inline auto iris_point(const metal_iris_parameters iris, const float2 square) -> float2 {
    const Iris_boundary boundary = iris_radius({iris.blades, iris.rotation, iris.roundness, iris.obstruction, iris.squeeze, 1.0F});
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
    return (boundary.sector > 0.0F ? blade() : bearing(math_tau * square.x)) * reach * float2(1.0F / iris.squeeze, 1.0F);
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
static inline auto iris_radial_mass(const float near, const T far, const T edge, const float obstruction, const float ramp) -> T {
    const auto disk = [&](const T rim) {
        const T half_band = metal::clamp(T(ramp * 0.5F), T(0.0F), rim);
        const T full = rim - half_band;
        const T zero = rim + half_band;
        const T start = metal::min(T(near), full);
        const T end = metal::min(far, full);
        const T a = metal::clamp(T(near), full, zero);
        const T b = metal::clamp(far, full, zero);
        const T mass = (b - a) * safe_div((2.0F * a + b) * (zero - a) + (a + 2.0F * b) * (zero - b), 2.0F * half_band);
        return 3.0F * (end - start) * (end + start) + mass;
    };
    return disk(edge) - disk(obstruction * edge);
}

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

template <typename T, typename Quadrature>
static inline auto iris_integral(const metal_iris_parameters iris, const T radius, const float ramp, const float4 box, const Quadrature& integrate) -> T {
#pragma METAL fp math_mode(safe)
    const Iris_boundary boundary = iris_radius(iris);
    const float4 squeezed = box * float4(iris.squeeze, 1.0F, iris.squeeze, 1.0F);
    const float2 center = (squeezed.xy + squeezed.zw) * 0.5F;
    const float reach = boundary.outline(center).x;
    const float slack = (metal::length(squeezed.zw - squeezed.xy) * 0.5F + ramp) / boundary.apothem();
    const float obstruction = metal::saturate(iris.obstruction);
    const T radii = metal::max(radius, T(0.0F));
    const T obstructed = obstruction * radii;
    const auto empty = radii <= 0.0F || T(obstruction) >= 1.0F || reach - slack >= radii || reach + slack <= obstructed;
    const auto full = reach + slack <= radii && (T(obstruction) == 0.0F || reach - slack >= obstructed);
    const float area = (box.z - box.x) * (box.w - box.y);
    const auto circle = [&] {
        const T outer = boundary.scale * radii;
        return (iris_disc_mass(outer, squeezed) - (obstruction > 0.0F ? iris_disc_mass(obstruction * outer, squeezed) : T(0.0F))) / iris.squeeze;
    };
    const auto integral = [&]() __attribute__((always_inline)) {
        const bool split = boundary.sector > 0.0F;
        const float4 x = squeezed.xxzz;
        const float4 y = squeezed.ywyw;
        const bool4 origin = x == 0.0F && y == 0.0F;
        const float4 angles = metal::precise::atan2(y, metal::select(x, float4(1.0F), origin));
        const float4 corners = metal::select(angles, angles + math_tau, angles < 0.0F);
        const float4 axes = M_PI_2_F * float4(1.0F, 2.0F, 3.0F, 4.0F);
        const bool2 inside = squeezed.xy <= 0.0F && squeezed.zw >= 0.0F;
        const float2 parallel = metal::select(float2(INFINITY), float2(-INFINITY), inside);
        const auto crossing = [&](const float2 direction) __attribute__((always_inline)) {
            const float4 bounds = squeezed * safe_div(float2(1.0F), direction).xyxy;
            const float2 enter = metal::select(metal::min(bounds.xy, bounds.zw), parallel, direction == 0.0F);
            const float2 leave = metal::select(metal::max(bounds.xy, bounds.zw), -parallel, direction == 0.0F);
            return float2(metal::max3(0.0F, enter.x, enter.y), metal::min(leave.x, leave.y));
        };

        struct Sweep {
            float start;
            T mass;
        };

        const auto sweep = [&](const uint, const Sweep held) {
            const float start = held.start;
            const float4 later = metal::min(metal::select(float4(INFINITY), corners, corners > start), metal::select(float4(INFINITY), axes, axes > start));
            const float mark = metal::min(metal::min(later.x, later.y), metal::min(later.z, later.w));
            const float count = split ? metal::floor((start - boundary.phase) / boundary.sector) + 1.0F : 0.0F;
            const float edge = metal::fma(boundary.sector, count, boundary.phase);
            const float blade = split ? (edge > start ? edge : edge + boundary.sector) : INFINITY;
            const float end = metal::min(mark, blade);
            const float middle = start + (end - start) * 0.5F;
            const float half_width = (end - start) * 0.5F;
            const float2 range = crossing(bearing(middle));
            const auto sector_mass = [&] {
                const float2 axis = split ? bearing(blade - boundary.sector * 0.5F) : float2(1.0F, 0.0F);
                return half_width * integrate([&](const float2 node) __attribute__((always_inline)) -> T {
                    const float2 direction = bearing(metal::fma(half_width, node.x, middle));
                    const float2 clip = crossing(direction);
                    const T rim = radii * boundary.edge(direction, axis);
                    const T far = metal::min(T(clip.y), rim + ramp * 0.5F);
                    return node.y * metal::select(T(0.0F), iris_radial_mass(clip.x, far, rim, obstruction, ramp), far > clip.x);
                });
            };
            return range.y > range.x ? Sweep{end, held.mass + sector_mass()} : Sweep{mark, held.mass};
        };
        const uint intervals = 8U + (split ? 2U * (uint(metal::max(3, iris.blades)) + 1U) : 0U);
        return fold(Steps<8U + 2U * (iris_most_blades + 1U)>(intervals), Sweep{0.0F, T(0.0F)}, sweep, [](const Sweep held) { return held.start < math_tau; }).mass / (6.0F * iris.squeeze);
    };
    const auto partial_mass = [&] { return ramp == 0.0F && boundary.sector == 0.0F ? circle() : integral(); };
    const T partial = area > 0.0F && metal::any(!(empty || full)) ? metal::clamp(partial_mass(), T(0.0F), T(area)) : T(0.0F);
    return metal::select(metal::select(partial, T(area), full), T(0.0F), empty);
}

template <typename T>
static inline auto iris_mass(const metal_iris_parameters iris, const T radius, const float ramp, const float4 box, const metal_table_texture rule) -> T {
    return iris_integral(iris, radius, ramp, box, [&](const auto& term) __attribute__((always_inline)) {
        return fold(Steps<64U>(rule.get_width()), T(0.0F), [&](const uint node, const T sum) { return sum + term(rule.read(uint2(node, 0U)).xy); });
    });
}

template <typename T>
static inline auto iris_mass(const metal_iris_parameters iris, const T radius, const float4 box) -> T {
    return iris_integral(iris, radius, 0.0F, box, [](const auto& term) __attribute__((always_inline)) {
        const float offset = 0.5F * metal::rsqrt(3.0F);
        const auto pair = [&](const float mid) { return term(float2(mid - offset, 0.5F)) + term(float2(mid + offset, 0.5F)); };
        return pair(-0.5F) + pair(0.5F);
    });
}

static inline auto iris_pixel(const metal_iris_parameters iris, const float3 chromatic, const float4 radii, const float2 offset) -> float4 {
    const float4 box(offset - 0.5F, offset + 0.5F);
    const auto integrated = [&](const float3 radius) {
        const float3 spread = radius * chromatic;
        return metal::select(iris_mass(iris, spread, box), float3(metal::all(offset == 0.0F)), spread == 0.0F);
    };
    const float3 rgb = integrated(radii.rgb);
    const float3 opacity = metal::all(radii.rgb == radii.a) ? rgb : integrated(float3(radii.a));
    return float4(rgb, iris_channels(opacity).a);
}

[[gnu::always_inline]] static inline auto iris_tap(const metal_iris_parameters iris, const float fringe) {
    return [=, weights = iris_weights(iris, fringe), spread = iris_radii(1.0F, fringe)](const float2 outline, const float radius)
               __attribute__((always_inline)) { return outline.x != 0.0F ? weights(outline, radius, 1.0F) : iris_pixel(iris, spread, float4(radius), float2(0.0F)); };
}
#endif
