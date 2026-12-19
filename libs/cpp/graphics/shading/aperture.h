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

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
static inline auto iris_circular(const float half_sector) -> bool { return half_sector * half_sector <= FLT_EPSILON / 2.0F; }

[[gnu::always_inline]] static inline auto iris_boundary(const metal_iris_parameters iris) {
    const float half_chord = metal::sinpi(1.0F / float(iris.blades));
    const float apothem = metal::cospi(1.0F / float(iris.blades));
    const float root = metal::sqrt(1.0F - iris.roundness * iris.roundness * half_chord * half_chord);
    const float delta = root - iris.roundness * apothem;
    const float scale = iris.circumradius * (2.0F * apothem * root - iris.roundness * (1.0F - 2.0F * half_chord * half_chord));
    const bool round = iris.roundness == 1.0F || iris_circular(M_PI_F / float(iris.blades));
    return [=, squared = delta * delta](const float folded) __attribute__((always_inline)) {
        const float2 turn = round ? float2(1.0F, 0.0F) : bearing(folded);
        return [=](const float2 direction) __attribute__((always_inline)) {
            const float2 local = float2(metal::dot(turn, direction), turn.y * direction.x - turn.x * direction.y);
            return round ? iris.circumradius : scale / (delta * local.x + metal::sqrt(1.0F - squared * local.y * local.y));
        };
    };
}

[[gnu::always_inline]] static inline auto iris_outline(const metal_iris_parameters iris) {
    const float half_sector = M_PI_F / float(iris.blades);
    const bool round = iris.roundness == 1.0F || iris_circular(half_sector);
    return [=, boundary = iris_boundary(iris), sector = 2.0F * half_sector](const float2 point) __attribute__((always_inline)) {
        const float2 squeezed = float2(iris.squeeze * point.x, point.y);
        const auto bladed = [&] {
            const float angle = metal::any(squeezed != 0.0F) ? metal::precise::atan2(-squeezed.y, squeezed.x) : 0.0F;
            const float turned = angle - iris.rotation - half_sector;
            return boundary(turned - sector * metal::rint(turned / sector))(float2(1.0F, 0.0F));
        };
        const float edge = round ? iris.circumradius : bladed();
        return float2(metal::length(squeezed) / edge, edge);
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
        const float4 distance = metal::sqrt(metal::length_squared(point) + shift * (shift + 2.0F * metal::abs(metal::dot(point, direction))));
        return metal::select(metal::saturate(edge + 0.5F - distance), float4(1.0F), radii == 0.0F);
    };
}

[[gnu::always_inline]] static inline auto iris_weights(const metal_iris_parameters iris, const float fringe) {
    return [=, spread = iris_radii(1.0F, fringe)](const float2 outline, const float radius, const float ramp) __attribute__((always_inline)) -> float4 {
        const float3 edges = radius * spread * outline.y;
        const float3 inners = iris.obstruction * edges;
        const float distance = outline.x * outline.y;
        const float3 profile =
            ramp == 0.0F ? float3(distance >= inners && distance <= edges) : metal::clamp(metal::min(distance - inners + ramp, edges + ramp / 2.0F - distance) * (1.0F / ramp), 0.0F, 1.0F);
        const float3 weights = metal::select(float3(0.0F), profile, edges > 0.0F && iris.obstruction < 1.0F);
        return float4(weights, (weights.x + weights.y + weights.z) * (1.0F / 3.0F));
    };
}

template <typename T, typename Quadrature>
static inline auto iris_integral(const metal_iris_parameters iris, const T radius, const float ramp, const float4 box, const Quadrature& integrate) -> T {
    const float half_sector = M_PI_F / float(iris.blades);
    const bool split = iris.roundness != 1.0F && !iris_circular(half_sector);
    const float4 squeezed = box * float4(iris.squeeze, 1.0F, iris.squeeze, 1.0F);
    const float reach = iris_outline(iris)((box.xy + box.zw) / 2.0F).x;
    const float apothem = split ? iris.circumradius * metal::cospi(1.0F / float(iris.blades)) : iris.circumradius;
    const float slack = (metal::length(squeezed.zw - squeezed.xy) / 2.0F + ramp) / apothem;
    const T obstructed = iris.obstruction * radius;
    const auto empty = radius <= 0.0F || T(iris.obstruction) >= 1.0F || reach - slack >= radius || reach + slack <= obstructed;
    const auto full = reach + slack <= radius && reach - slack >= obstructed;
    const auto integral = [&]() __attribute__((always_inline)) {
        const float sector = 2.0F * half_sector;
        const float turned = -iris.rotation - math_tau * metal::floor(-iris.rotation / math_tau);
        const float phase = turned - sector * metal::floor(turned / sector);
        const float4 angles = metal::precise::atan2(squeezed.ywyw, squeezed.xxzz);
        const float4 corners = metal::select(angles, angles + math_tau, angles < 0.0F);
        const float4 axes = float4(M_PI_F / 2.0F, M_PI_F, 3.0F * M_PI_F / 2.0F, math_tau);
        const bool2 inside = squeezed.xy <= 0.0F && squeezed.zw >= 0.0F;
        const float4 parallel = float4(metal::select(float2(INFINITY), float2(0.0F), inside), metal::select(float2(-INFINITY), float2(INFINITY), inside));
        const float slope = ramp != 0.0F ? 1.0F / ramp : 0.0F;
        const auto boundary = iris_boundary(iris);
        const auto crossing = [&](const float2 direction) __attribute__((always_inline)) {
            const float4 bounds = squeezed * safe_div(float2(1.0F), direction).xyxy;
            const float2 enter = metal::select(metal::min(bounds.xy, bounds.zw), parallel.xy, direction == 0.0F);
            const float2 leave = metal::select(metal::max(bounds.xy, bounds.zw), parallel.zw, direction == 0.0F);
            return float2(metal::max(0.0F, metal::max(enter.x, enter.y)), metal::min(leave.x, leave.y));
        };
        const auto swept = [&](const float near, const T far, const T edge) __attribute__((always_inline)) {
            const T inner = iris.obstruction * edge;
            const T low = inner - ramp;
            const T high = edge + ramp / 2.0F;
            const T middle = (low + high) / 2.0F;
            const T rise = metal::min(inner, middle);
            const T fall = metal::max(high - ramp, middle);
            const auto piece = [&](const T from, const T to, const auto weight) __attribute__((always_inline)) {
                const T start = metal::clamp(T(near), from, to);
                const T end = metal::clamp(far, from, to);
                return (end - start) * ((2.0F * start + end) * weight(start) + (start + 2.0F * end) * weight(end));
            };
            return piece(low, rise, [&](const T at) { return metal::saturate((at - low) * slope); }) + piece(rise, fall, [](const T) { return T(1.0F); })
                   + piece(fall, high, [&](const T at) { return metal::saturate((high - at) * slope); });
        };
        const auto quadrature = [&](const float middle, const float half_width, const auto rim) __attribute__((always_inline)) {
            const auto term = [&](const float2 point) __attribute__((always_inline)) -> T {
                const float angle = middle + half_width * point.x;
                const float2 direction = bearing(angle);
                const float2 range = crossing(direction);
                const T edge = radius * rim(direction);
                const T far = metal::min(edge + ramp, T(range.y));
                return point.y * metal::select(T(0.0F), swept(range.x, far, edge), far > range.x);
            };
            return half_width * integrate(term);
        };
        struct Sweep {
            float start;
            T sum;
        };
        const auto sweep = [&](const uint, const Sweep held) {
            const float start = held.start;
            const float4 later = metal::min(metal::select(float4(INFINITY), corners, corners > start), metal::select(float4(INFINITY), axes, axes > start));
            const float mark = metal::min(metal::min(later.x, later.y), metal::min(later.z, later.w));
            const float count = metal::ceil((start - phase) / sector);
            const float edge = metal::fma(sector, count, phase);
            const float blade = split ? (edge > start ? edge : edge + sector) : INFINITY;
            const float end = metal::min(mark, blade);
            const float middle = (start + end) / 2.0F;
            const float2 range = crossing(bearing(middle));
            const bool hit = !(range.y <= range.x);
            const float next = metal::select(mark, end, hit);
            const T total = hit ? held.sum + quadrature(middle, (end - start) / 2.0F, boundary(split ? blade - half_sector : 0.0F)) : held.sum;
            return Sweep{next, total};
        };
        const uint intervals = 8U + (split ? 2U * (uint(iris.blades) + 1U) : 0U);
        const T sum = fold(0U, intervals, 1U, Sweep{0.0F, T(0.0F)}, sweep, [](const Sweep held) { return held.start < math_tau; }).sum;
        return metal::select(sum / (6.0F * iris.squeeze), T(NAN), metal::any(metal::isnan(corners)));
    };
    return metal::select(metal::select(metal::any(!(empty || full)) ? integral() : T(0.0F), T((box.z - box.x) * (box.w - box.y)), full), T(0.0F), empty);
}

template <typename T>
static inline auto iris_mass(const metal_iris_parameters iris, const T radius, const float ramp, const float4 box, const metal_table_texture rule) -> T {
    const uint nodes = rule.get_width();
    const auto integrate = [&](const auto& term)
                               __attribute__((always_inline)) { return fold(0U, nodes, 1U, T(0.0F), [&](const uint node, const T sum) { return sum + term(rule.read(uint2(node, 0U)).xy); }); };
    return iris_integral(iris, radius, ramp, box, integrate);
}

[[gnu::always_inline]] static inline auto iris_tap(const metal_iris_parameters iris, const float fringe) {
    const float sector = 1.0F / float(iris.blades);
    const bool round = iris.roundness == 1.0F || iris_circular(M_PI_F * sector);
    const float corner = 0.5F * metal::length(float2(iris.squeeze, 1.0F));
    const float apothem = iris.circumradius * (round ? 1.0F : metal::cospi(sector));
    return [=, weights = iris_weights(iris, fringe), spread = iris_radii(1.0F, fringe)](const float2 outline, const float radius) __attribute__((always_inline)) {
        const auto center = [&]() __attribute__((always_inline)) {
            const float3 radii = radius * spread;
            const auto ellipse = [&]() __attribute__((always_inline)) {
                const float3 diameter = 2.0F * iris.circumradius * radii;
                const float3 hole = iris.obstruction > 0.0F ? disc_coverage(iris.obstruction * diameter, iris.squeeze) : float3(0.0F);
                return disc_coverage(diameter, iris.squeeze) - hole;
            };
            const auto blades = [&]() __attribute__((always_inline)) {
                const auto integrate = [](const auto& term) __attribute__((always_inline)) {
                    const float offset = 0.5F * metal::rsqrt(3.0F);
                    const auto pair = [&](const float mid) __attribute__((always_inline)) { return term(float2(mid - offset, 0.5F)) + term(float2(mid + offset, 0.5F)); };
                    return pair(-0.5F) + pair(0.5F);
                };
                return iris_integral(iris, radii, 0.0F, float4(-0.5F, -0.5F, 0.5F, 0.5F), integrate);
            };
            const float3 area = iris.obstruction <= 0.0F && metal::all(radii * apothem >= corner)                        ? float3(1.0F)
                                : iris.obstruction >= 1.0F || metal::all(radii * (iris.obstruction * apothem) >= corner) ? float3(0.0F)
                                : round                                                                                  ? ellipse()
                                                                                                                         : blades();
            const float3 covered = metal::select(metal::saturate(area), float3(1.0F), radii == 0.0F);
            return float4(covered, metal::dot(covered, float3(1.0F / 3.0F)));
        };
        return outline.x != 0.0F ? weights(outline, radius, 1.0F) : radius == 0.0F ? float4(1.0F) : center();
    };
}
#endif
