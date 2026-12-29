#pragma once

#ifdef __METAL_VERSION__

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Surface_location {
    float3 point;
    float3 dx;
    float3 dy;
    float outward MEANING("1 where right crossed with down points out of the body, as on a flat tile, and -1 where it points in, as on an object in right-handed coordinates") = 1.0F;
    metal::array<metal::packed_float3, 2> sides MEANING("The two sides of the tile in the coordinates of the point, 0 for a side that does not repeat") = {};
    metal::float3x3 curvature MEANING("Change of dx to the right, of dx down and of dy down, 0 where the place is flat") = metal::float3x3(0.0F);

    static auto of(const Dual_vector<3, 2>& at, const float outward = 1.0F, const metal::array<metal::packed_float3, 2> sides = {}) -> Surface_location {
        const auto lanes = [&](const auto lane) { return float3(lane(at[0]), lane(at[1]), lane(at[2])); };
        return {
            at.value(),
            lanes([](const Dual<2> axis) { return axis.slope.x; }),
            lanes([](const Dual<2> axis) { return axis.slope.y; }),
            outward,
            sides,
            metal::float3x3(lanes([](const Dual<2> axis) { return axis.curvature[0].x; }), lanes([](const Dual<2> axis) { return axis.curvature[0].y; }), lanes([](const Dual<2> axis) {
                return axis.curvature[1].y;
            }))
        };
    }

    template <typename Map>
    MEANING("The same place through a linear map, whose volume is below 0 where it mirrors") auto mapped(const Map& map, const float volume) const -> Surface_location {
        return {
            map(point), map(dx), map(dy), volume < 0.0F ? -outward : outward, {{map(float3(sides[0])), map(float3(sides[1]))}}, metal::float3x3(map(curvature[0]), map(curvature[1]), map(curvature[2]))
        };
    }

    auto operator*(const float3 scale) const -> Surface_location {
        return mapped([=](const float3 step) { return step * scale; }, scale.x * scale.y * scale.z);
    }

    auto bent(const float3 direction) const -> metal::float2x2 {
        const float3 change = direction * curvature;
        return metal::float2x2(float2(change.x, change.y), float2(change.y, change.z));
    }

    auto along(const float3 direction) const -> Dual<2> { return {metal::dot(point, direction), differential(direction), bent(direction)}; }

    [[gnu::always_inline]] auto coordinates() const -> Dual_vector<3, 2> {
        const auto lane = [&](const int at) -> Dual<2> {
            return {point[at], float2(dx[at], dy[at]), metal::float2x2(float2(curvature[0][at], curvature[1][at]), float2(curvature[1][at], curvature[2][at]))};
        };
        return {{{lane(0), lane(1), lane(2)}}};
    }

    auto moved(const float3 direction, const Dual<2> distance) const -> Surface_location {
        const metal::float3x3 change(direction * distance.curvature[0].x, direction * distance.curvature[0].y, direction * distance.curvature[1].y);
        return with<&Surface_location::point, &Surface_location::dx, &Surface_location::dy, &Surface_location::curvature>(
            *this, point + direction * distance.value, dx + direction * distance.slope.x, dy + direction * distance.slope.y, curvature + change);
    }

    auto shifted(const float3 step) const -> Surface_location { return with<&Surface_location::point>(*this, point + step); }

    auto widened(const float scale) const -> Surface_location {
        return with<&Surface_location::dx, &Surface_location::dy, &Surface_location::curvature>(*this, dx * scale, dy * scale, curvature * (scale * scale));
    }

    auto differential(const float3 direction) const -> float2 { return float2(metal::dot(dx, direction), metal::dot(dy, direction)); }

    auto plane_jacobian() const -> metal::float2x2 { return {dx.xy, dy.xy}; }

    MEANING("Way out of the body") auto normal() const -> float3 { return safe_normalize(metal::cross(dx, dy)) * outward; }

    MEANING("The two sides of the tile in its plane") auto tile() const -> metal::float2x2 { return metal::float2x2(float3(sides[0]).xy, float3(sides[1]).xy); }

    MEANING("Length after which it repeats along each of its own axes, 0 where no side of the tile runs along one") auto period() const -> float3 {
        const auto alone = [](const float3 side) {
            constexpr float straight = 0x1p-12F;
            const float3 size = metal::abs(side);
            const float whole = metal::max3(size.x, size.y, size.z);
            const bool along = size.x + size.y + size.z - whole <= straight * whole;
            return metal::select(float3(0.0F), size, size == whole && bool3(along));
        };
        return metal::max(alone(sides[0]), alone(sides[1]));
    }

    auto span() const -> float3 { return metal::abs(dx) + metal::abs(dy); }

    auto footprint() const -> float { return footprint_width(metal::float2x3(dx, dy)); }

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

    auto unresolved_slopes(const float power, const float seen = 0.0F) const -> Dual<2> {
        const metal::float2x3 tangent_jacobian(dx, dy);
        return {0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, (metal::transpose(tangent_jacobian) * tangent_jacobian) * (0.5F * power * (1.0F - seen * seen))};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto unresolved_slopes(const Dual<2> across, const float power, const float seen = 0.0F) -> Dual<2> {
    return {0.0F, 0.0F, metal::float2x2(0.0F), 0.0F, (across.slope_covariance + Dual<2>::outer(across.slope, across.slope)) * (power * (1.0F - seen * seen))};
}

static inline auto along(const Dual<3>& field, const Surface_location& at) -> Dual<2> {
    const Dual<2> flat = along(field, at.dx, at.dy);
    return with<&Dual<2>::curvature>(flat, flat.curvature + at.bent(field.slope));
}

static inline auto plane_axis(const Surface_location& at, const float2 heading) -> Dual<2> { return at.along(float3(heading, 0.0F)); }

static inline auto in_plane(const Surface_location& at) -> Dual_vector<2, 2> {
    const auto all = at.coordinates();
    return {{{all[0], all[1]}}};
}

static inline auto operator*(const metal::float2x2 frame, const Surface_location& at) -> Surface_location {
    return at.mapped([=](const float3 step) { return float3(frame * step.xy, step.z); }, metal::determinant(frame));
}

static inline auto operator*(const metal::float3x3 frame, const Surface_location& at) -> Surface_location {
    return at.mapped([=](const float3 step) { return frame * step; }, metal::determinant(frame));
}

static inline auto rotated(const float4 turn, const Surface_location& at) -> Surface_location {
    return at.mapped([=](const float3 step) { return rotated(turn, step); }, 1.0F);
}

MEANING("Right and down as they lie on the raster, at right angles, and the way out of the body. A turn between places of different handedness mirrors") static inline auto surface_axes(
    const Surface_location& at) -> metal::float3x3 {
    const float3 along = safe_normalize(at.dx);
    const float3 cross = metal::cross(along, safe_normalize(at.dy));
    const float3 normal = safe_normalize(cross);
    return metal::length_squared(cross) > FLT_EPSILON ? metal::float3x3(along, metal::cross(normal, along), normal * at.outward) : metal::float3x3(0.0F);
}

MEANING("Right and down of the raster in the plane of a place. A vector of that plane times it lies along them") static inline auto raster_plane(const Surface_location& at) -> metal::float2x2 {
    const metal::float3x3 axes = surface_axes(at);
    return {axes[0].xy, axes[1].xy};
}

MEANING("A direction in the plane of a place as it lies on the raster, both as the cosine and the sine of twice their angle") static inline auto raster_moment(
    const Surface_location& at, const float2 moment) -> float2 {
    const metal::float2x2 plane = raster_plane(at);
    const metal::float2x2 seen = metal::transpose(plane) * metal::float2x2(moment, float2(moment.y, -moment.x)) * plane;
    return float2(0.5F * (seen[0].x - seen[1].y), seen[0].y);
}

static inline auto planar_normal(const Surface_location& at, const Dual<2> edge) -> float2 {
    const float2 across(edge.slope.x * at.dy.y - edge.slope.y * at.dx.y, edge.slope.y * at.dx.x - edge.slope.x * at.dy.x);
    const float determinant = at.dx.x * at.dy.y - at.dx.y * at.dy.x;
    return safe_normalize(across * metal::sign(determinant));
}

namespace graphics::shading {

static inline auto placed(const metal::texture2d<float, metal::access::read> positions, const int2 at) -> float4 {
    return metal::all(at >= 0 && at < int2(texture_extent(positions))) ? positions.read(uint2(at)) : float4(0.0F);
}

static inline auto surface_delta(const float4 next, const float4 previous, const float3 center) -> float3 {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float3 forward = next.xyz - center;
    const float3 backward = center - previous.xyz;
    const float2 squared(metal::length_squared(forward), metal::length_squared(backward));
    const float2 span = metal::select(float2(INFINITY), squared, float2(next.w, previous.w) > 0.0F && squared > 0.0F);
    return metal::isfinite(metal::min(span.x, span.y)) ? (span.x <= span.y ? forward : backward) : float3(0.0F);
}

template <typename Place>
static inline auto surface_delta(const Place& place, const uint2 position, const float3 center, const int2 offset) -> float3 {
    return surface_delta(place(int2(position) + offset), place(int2(position) - offset), center);
}

static inline auto surface_delta(const metal::texture2d<float, metal::access::read> positions, const uint2 position, const float3 center, const int2 offset) -> float3 {
    return surface_delta([&](const int2 at) { return placed(positions, at); }, position, center, offset);
}

}

static inline auto chart_mirrored(const uint chart) -> bool { return chart >> 31U != 0U; }

static inline auto surface_steps(const metal::texture2d<float, metal::access::read> positions, const metal::texture2d<uint, metal::access::read> charts, const uint2 pixel) -> Surface_location {
    const float4 point = positions.read(pixel);
    const uint chart = read_or(charts, pixel, uint4(0U)).x;
    const auto joined = [&](const int2 at) {
        const float4 next = graphics::shading::placed(positions, at);
        return float4(next.xyz, float(next.w != 0.0F && read_or(charts, uint2(at), uint4(chart)).x == chart));
    };
    const auto step = [&](const int2 way) { return graphics::shading::surface_delta(joined, pixel, point.xyz, way); };
    const auto stated = [&]() -> Surface_location { return {point.xyz, step(int2(1, 0)), step(int2(0, 1)), chart_mirrored(chart) ? 1.0F : -1.0F}; };
    return point.w != 0.0F && present(point) ? stated() : Surface_location{};
}

#endif
