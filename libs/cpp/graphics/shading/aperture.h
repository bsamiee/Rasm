#pragma once

#include "primitives.h"

// --- [MODELS] --------------------------------------------------------------------------

typedef struct metal_iris_parameters {
    int32_t blades;
    float rotation;
    float roundness;
    float obstruction;
    float squeeze;
    float circumradius;
} metal_iris_parameters;

static_assert(sizeof(metal_iris_parameters) == 24U && alignof(metal_iris_parameters) == 4U);

#ifdef __METAL_VERSION__

struct Iris_boundary {
    float radius;
    float sector;
    float phase;
    float curvature;
    float scale;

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
        return sector > 0.0F ? polygon() : radius;
    }

    auto apothem() const -> float { return radius * metal::cos(sector * 0.5F); }
};

static inline auto iris_radius(const metal_iris_parameters iris) -> Iris_boundary {
    const float half_turn = 1.0F / float(metal::max(3, iris.blades));
    const float roundness = metal::saturate(iris.roundness);
    const float apothem = metal::cospi(half_turn);
    const float chord = roundness * metal::sinpi(half_turn);
    const float root = metal::sqrt(metal::fma(-chord, chord, 1.0F));
    const float curvature = (1.0F - roundness) * (1.0F + roundness) / (root + roundness * apothem);
    const float scale = iris.circumradius * metal::fma(2.0F * apothem, curvature, roundness);
    const float sector = math_tau * half_turn;
    const bool circular = roundness == 1.0F || apothem == 1.0F;
    return {iris.circumradius, circular ? 0.0F : sector, circular ? 0.0F : coordinate_remainder(-iris.rotation, sector), circular ? 0.0F : curvature, circular ? iris.circumradius : scale};
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto iris_outline(const metal_iris_parameters iris) {
    return [axes = float2(iris.squeeze, 1.0F), boundary = iris_radius(iris)](const float2 point) __attribute__((always_inline)) {
        const float2 placed = point * axes;
        const float angle = boundary.sector > 0.0F && metal::any(placed != 0.0F) ? metal::precise::atan2(placed.y, placed.x) : 0.0F;
        const float edge = boundary(angle);
        return float2(safe_div(metal::length(placed), edge), edge);
    };
}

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
        return metal::select(metal::saturate(edge + 0.5F - distance), float4(1.0F), radii == 0.0F);
    };
}

static inline auto iris_channels(const float3 rgb) -> float4 { return float4(rgb, (rgb.x + rgb.y + rgb.z) * (1.0F / 3.0F)); }

[[gnu::always_inline]] static inline auto iris_weights(const metal_iris_parameters iris, const float fringe) {
    return [obstruction = iris.obstruction, spread = iris_radii(1.0F, fringe)](const float2 outline, const float radius, const float ramp) __attribute__((always_inline)) {
        const float3 outer = (radius * outline.y) * spread;
        const float3 inner = obstruction * outer;
        const float distance = outline.x * outline.y;
        const float3 profile = ramp > 0.0F ? metal::saturate(metal::min(distance - inner + ramp, outer + ramp * 0.5F - distance) / ramp)
                                          : float3(distance >= inner && distance <= outer);
        return iris_channels(metal::select(float3(0.0F), profile, outer > 0.0F && obstruction < 1.0F));
    };
}

template <typename T>
static inline auto iris_radial_mass(const float near, const T far, const T edge, const float obstruction, const float ramp) -> T {
    const T inner = obstruction * edge;
    const T low = inner - ramp;
    const T high = edge + ramp * 0.5F;
    const T crossing = low + (high - low) * 0.5F;
    const T rise = metal::min(inner, crossing);
    const T fall = metal::max(high - ramp, crossing);
    const T a = metal::clamp(T(near), rise, fall);
    const T b = metal::clamp(far, rise, fall);
    const T flat = 3.0F * (b - a) * (b + a);
    const auto piece = [&](const T from, const T to, const T zero) {
        const T start = metal::clamp(T(near), from, to);
        const T end = metal::clamp(far, from, to);
        const T start_weight = metal::abs(start - zero) / ramp;
        const T end_weight = metal::abs(end - zero) / ramp;
        return (end - start) * ((2.0F * start + end) * start_weight + (start + 2.0F * end) * end_weight);
    };
    return ramp > 0.0F ? piece(low, rise, low) + flat + piece(fall, high, high) : flat;
}

template <typename T, typename Quadrature>
static inline auto iris_integral(const metal_iris_parameters iris, const T radius, const float ramp, const float4 box, const Quadrature& integrate) -> T {
#pragma METAL fp math_mode(safe)
    const Iris_boundary boundary = iris_radius(iris);
    const float4 squeezed = box * float4(iris.squeeze, 1.0F, iris.squeeze, 1.0F);
    const float2 center = (squeezed.xy + squeezed.zw) * 0.5F;
    const float angle = boundary.sector > 0.0F && metal::any(center != 0.0F) ? metal::precise::atan2(center.y, center.x) : 0.0F;
    const float reach = safe_div(metal::length(center), boundary(angle));
    const float slack = (metal::length(squeezed.zw - squeezed.xy) * 0.5F + ramp) / boundary.apothem();
    const T obstructed = iris.obstruction * radius;
    const auto empty = radius <= 0.0F || T(iris.obstruction) >= 1.0F || reach - slack >= radius || reach + slack <= obstructed;
    const auto full = reach + slack <= radius && reach - slack >= obstructed;
    const float area = (box.z - box.x) * (box.w - box.y);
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
                    const T rim = radius * boundary.edge(direction, axis);
                    const T far = metal::min(T(clip.y), rim + ramp * 0.5F);
                    return node.y * metal::select(T(0.0F), iris_radial_mass(clip.x, far, rim, iris.obstruction, ramp), far > clip.x);
                });
            };
            return range.y > range.x ? Sweep{end, held.mass + sector_mass()} : Sweep{mark, held.mass};
        };
        const uint intervals = 8U + (split ? 2U * (uint(metal::max(3, iris.blades)) + 1U) : 0U);
        return fold(0U, intervals, 1U, Sweep{0.0F, T(0.0F)}, sweep, [](const Sweep held) { return held.start < math_tau; }).mass / (6.0F * iris.squeeze);
    };
    const T partial = metal::any(!(empty || full)) ? metal::clamp(integral(), T(0.0F), T(area)) : T(0.0F);
    return metal::select(metal::select(partial, T(area), full), T(0.0F), empty);
}

template <typename T>
static inline auto iris_mass(const metal_iris_parameters iris, const T radius, const float ramp, const float4 box, const metal_table_texture rule) -> T {
    return iris_integral(iris, radius, ramp, box, [&](const auto& term) __attribute__((always_inline)) {
        return fold(0U, rule.get_width(), 1U, T(0.0F), [&](const uint node, const T sum) { return sum + term(rule.read(uint2(node, 0U)).xy); });
    });
}

[[gnu::always_inline]] static inline auto iris_tap(const metal_iris_parameters iris, const float fringe) {
    const Iris_boundary boundary = iris_radius(iris);
    return [=, weights = iris_weights(iris, fringe), spread = iris_radii(1.0F, fringe)](const float2 outline, const float radius) __attribute__((always_inline)) {
        const auto center = [&] {
            const float3 radii = radius * spread;
            const float corner = 0.5F * metal::length(float2(iris.squeeze, 1.0F));
            const auto circle = [&] {
                const float3 diameter = (2.0F * boundary.radius) * radii;
                return disc_coverage(diameter, iris.squeeze) - disc_coverage(iris.obstruction * diameter, iris.squeeze);
            };
            const auto polygon = [&] {
                return iris_integral(iris, radii, 0.0F, float4(-0.5F, -0.5F, 0.5F, 0.5F), [](const auto& term) __attribute__((always_inline)) {
                    const float offset = 0.5F * metal::rsqrt(3.0F);
                    const auto pair = [&](const float mid) { return term(float2(mid - offset, 0.5F)) + term(float2(mid + offset, 0.5F)); };
                    return pair(-0.5F) + pair(0.5F);
                });
            };
            const float3 inset = radii * boundary.apothem();
            const float3 area = iris.obstruction >= 1.0F || metal::all(iris.obstruction * inset >= corner) ? float3(0.0F)
                                : iris.obstruction <= 0.0F && metal::all(inset >= corner)                   ? float3(1.0F)
                                : boundary.sector == 0.0F                                                  ? circle()
                                                                                                          : polygon();
            return iris_channels(metal::select(area, float3(1.0F), radii == 0.0F));
        };
        return radius == 0.0F ? float4(1.0F) : outline.x != 0.0F ? weights(outline, radius, 1.0F) : center();
    };
}
#endif
