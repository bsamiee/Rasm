#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Surface_location {
    float3 point;
    float3 dx;
    float3 dy;
    metal::float3x3 curvature MEANING("Change of dx to the right, of dx down and of dy down, 0 where the place is flat") = metal::float3x3(0.0F);
    metal::float2x3 sides MEANING("The two sides of the tile in the coordinates of the point, 0 for a side that does not repeat") = metal::float2x3(0.0F);

    static auto of(const Dual_vector<3, 2> at, const metal::float2x3 sides = metal::float2x3(0.0F)) -> Surface_location {
        const auto lanes = [&](const auto lane) { return float3(lane(at[0]), lane(at[1]), lane(at[2])); };
        return {
            at.value(),
            lanes([](const Dual<2> axis) { return axis.slope.x; }),
            lanes([](const Dual<2> axis) { return axis.slope.y; }),
            metal::float3x3(lanes([](const Dual<2> axis) { return axis.curvature[0].x; }), lanes([](const Dual<2> axis) { return axis.curvature[0].y; }), lanes([](const Dual<2> axis) {
                return axis.curvature[1].y;
            })),
            sides
        };
    }

    auto operator*(const float3 scale) const -> Surface_location { return {point * scale, dx * scale, dy * scale, metal::float3x3(curvature[0] * scale, curvature[1] * scale, curvature[2] * scale), metal::float2x3(sides[0] * scale, sides[1] * scale)}; }

    auto bent(const float3 direction) const -> metal::float2x2 {
        const float3 change = direction * curvature;
        return metal::float2x2(float2(change.x, change.y), float2(change.y, change.z));
    }

    auto along(const float3 direction) const -> Dual<2> { return {metal::dot(point, direction), differential(direction), bent(direction)}; }

    auto coordinates() const -> Dual_vector<3, 2> { return {{{along(float3(1.0F, 0.0F, 0.0F)), along(float3(0.0F, 1.0F, 0.0F)), along(float3(0.0F, 0.0F, 1.0F))}}}; }

    auto moved(const float3 direction, const Dual<2> distance) const -> Surface_location {
        const metal::float3x3 change(direction * distance.curvature[0].x, direction * distance.curvature[0].y, direction * distance.curvature[1].y);
        return {point + direction * distance.value, dx + direction * distance.slope.x, dy + direction * distance.slope.y, curvature + change, sides};
    }

    auto shifted(const float3 step) const -> Surface_location { return with<&Surface_location::point>(*this, point + step); }

    auto widened(const float scale) const -> Surface_location {
        return with<&Surface_location::dx, &Surface_location::dy, &Surface_location::curvature>(*this, dx * scale, dy * scale, curvature * (scale * scale));
    }

    auto differential(const float3 direction) const -> float2 { return float2(metal::dot(dx, direction), metal::dot(dy, direction)); }

    auto normal() const -> float3 { return safe_normalize(metal::cross(dx, dy)); }

    auto span() const -> float3 { return metal::abs(dx) + metal::abs(dy); }

    auto footprint() const -> float {
        const float3 bounds = metal::max(metal::abs(dx), metal::abs(dy));
        const float width = metal::max3(bounds.x, bounds.y, bounds.z);
        const float3 x = safe_div(dx, float3(width));
        const float3 y = safe_div(dy, float3(width));
        const float a = metal::length_squared(x);
        const float c = metal::length_squared(y);
        return width * metal::sqrt(0.5F * (a + c + metal::length(float2(a - c, 2.0F * metal::dot(x, y)))));
    }

    auto pixel() const -> Dual<2> {
        const float width = footprint();
        const float scale = safe_div(1.0F, width);
        const float3 x = dx * scale;
        const float3 y = dy * scale;
        const float2 axis = safe_normalize(float2(metal::length_squared(x) - metal::length_squared(y), 2.0F * metal::dot(x, y)));
        const float3 across = (1.0F + axis.x) * x + axis.y * y;
        const float3 down = (1.0F - axis.x) * y + axis.y * x;
        const auto rate = [&](const int i) { return metal::dot(across, curvature[i]) + metal::dot(down, curvature[i + 1]); };
        return {width, 0.5F * float2(rate(0), rate(1))};
    }

    auto hidden(const float power, const float seen = 0.0F) const -> Dual<2> {
        const metal::float2x3 tangent_jacobian(dx, dy);
        return {0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, (metal::transpose(tangent_jacobian) * tangent_jacobian) * (0.5F * power * (1.0F - seen * seen))};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto hidden(const Dual<2> across, const float power, const float seen = 0.0F) -> Dual<2> {
    return {0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, (across.slope_covariance + Dual<2>::outer(across.slope, across.slope)) * (power * (1.0F - seen * seen))};
}

static inline auto along(const Dual<3> field, const Surface_location at) -> Dual<2> {
    const Dual<2> flat = along(field, at.dx, at.dy);
    return with<&Dual<2>::curvature>(flat, flat.curvature + at.bent(field.slope));
}

static inline auto plane_axis(const Surface_location at, const float2 heading) -> Dual<2> { return at.along(float3(heading, 0.0F)); }

static inline auto in_plane(const Surface_location at) -> Dual_vector<2, 2> { return {{{plane_axis(at, float2(1.0F, 0.0F)), plane_axis(at, float2(0.0F, 1.0F))}}}; }

static inline auto operator*(const metal::float3x3 frame, const Surface_location at) -> Surface_location { return {frame * at.point, frame * at.dx, frame * at.dy, frame * at.curvature, frame * at.sides}; }

static inline auto surface_axes(const Surface_location at) -> metal::float3x3 {
    const float3 along = safe_normalize(at.dx);
    const float3 cross = metal::cross(along, safe_normalize(at.dy));
    const float3 normal = safe_normalize(cross);
    return metal::length_squared(cross) > FLT_EPSILON ? metal::float3x3(along, metal::cross(normal, along), normal) : metal::float3x3(0.0F);
}

static inline auto planar_normal(const Surface_location at, const Dual<2> edge) -> float2 {
    const float2 across(edge.slope.x * at.dy.y - edge.slope.y * at.dx.y, edge.slope.y * at.dx.x - edge.slope.x * at.dy.x);
    const float determinant = at.dx.x * at.dy.y - at.dx.y * at.dy.x;
    return safe_normalize(across * metal::sign(determinant));
}

template <typename Connected>
static inline auto surface_steps(const metal::texture2d<float, metal::access::read> positions, const uint2 pixel, const float4 point, const Connected connected) -> Surface_location {
    const auto sampled = [&]() -> Surface_location {
        const uint2 extent = texture_extent(positions);
        const auto step = [&](const uint2 axis) {
            const auto delta = [&](const uint2 neighbor, const float sign) {
                const float4 sample = positions.read(neighbor);
                const float3 offset = sample.xyz - point.xyz;
                const bool joined = metal::any(offset != 0.0F) && sample.w != 0.0F && present(sample) && connected(neighbor);
                return joined ? float4(sign * offset, sign) : float4(0.0F);
            };
            const uint2 next = pixel + axis;
            const float4 forward = metal::all(next < extent) ? delta(next, 1.0F) : float4(0.0F);
            return forward.w > 0.0F ? forward : metal::all(pixel >= axis) ? delta(pixel - axis, -1.0F) : float4(0.0F);
        };
        return {point.xyz, step(uint2(1U, 0U)).xyz, step(uint2(0U, 1U)).xyz};
    };
    return point.w != 0.0F && present(point) ? sampled() : Surface_location{};
}

namespace shading {

static inline auto placed(const metal::texture2d<float, metal::access::read> positions, const int2 at) -> float4 {
    return metal::all(at >= 0 && at < int2(texture_extent(positions))) ? positions.read(uint2(at)) : float4(0.0F);
}

template <typename Place>
[[gnu::always_inline]] static inline auto surface_delta(const Place place, const uint2 position, const float3 center, const int2 offset) -> float3 {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float4 next = place(int2(position) + offset);
    const float4 previous = place(int2(position) - offset);
    const float3 forward = next.xyz - center;
    const float3 backward = center - previous.xyz;
    const float2 squared(metal::length_squared(forward), metal::length_squared(backward));
    const float2 span = metal::select(float2(INFINITY), squared, float2(next.w, previous.w) > 0.0F && squared > 0.0F);
    return metal::isfinite(metal::min(span.x, span.y)) ? (span.x <= span.y ? forward : backward) : float3(0.0F);
}

static inline auto surface_delta(const metal::texture2d<float, metal::access::read> positions, const uint2 position, const float3 center, const int2 offset) -> float3 {
    return surface_delta([&](const int2 at) { return placed(positions, at); }, position, center, offset);
}

}

#endif
