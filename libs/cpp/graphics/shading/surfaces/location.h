#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Surface_location {
    float3 point;
    float3 dx;
    float3 dy;

    auto operator*(const float3 scale) const -> Surface_location { return {point * scale, dx * scale, dy * scale}; }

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

    auto footprint(const metal::float3x3 bend) const -> Dual<2> {
        const float width = footprint();
        const float scale = safe_div(1.0F, width);
        const float3 x = dx * scale;
        const float3 y = dy * scale;
        const float2 axis = safe_normalize(float2(metal::length_squared(x) - metal::length_squared(y), 2.0F * metal::dot(x, y)));
        const float3 across = (1.0F + axis.x) * x + axis.y * y;
        const float3 down = (1.0F - axis.x) * y + axis.y * x;
        const auto rate = [&](const int i) { return metal::dot(across, bend[i]) + metal::dot(down, bend[i + 1]); };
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

static inline auto along(const Dual<3> field, const Surface_location at) -> Dual<2> { return along(field, at.dx, at.dy); }

static inline auto plane_axis(const Surface_location at, const float2 heading) -> Dual<2> {
    return {metal::dot(at.point.xy, heading), float2(metal::dot(at.dx.xy, heading), metal::dot(at.dy.xy, heading))};
}

static inline auto operator*(const metal::float3x3 frame, const Surface_location at) -> Surface_location { return {frame * at.point, frame * at.dx, frame * at.dy}; }

static inline auto surface_axes(const Surface_location at) -> metal::float3x3 {
    const float3 along = safe_normalize(at.dx);
    const float3 cross = metal::cross(along, safe_normalize(at.dy));
    const float3 normal = safe_normalize(cross);
    return metal::length_squared(cross) > FLT_EPSILON ? metal::float3x3(along, metal::cross(normal, along), normal) : metal::float3x3(0.0F);
}

template <typename Connected>
static inline auto surface_steps(const metal::texture2d<float, metal::access::read> positions, const uint2 pixel, const float4 point, const Connected connected) -> Surface_location {
    const auto sampled = [&]() -> Surface_location {
        const uint2 extent = texture_extent(positions);
        const auto step = [&](const uint2 axis) {
            const auto delta = [&](const uint2 neighbor, const float sign) {
                const float4 sample = positions.read(neighbor);
                const float3 offset = sample.xyz - point.xyz;
                const bool joined = metal::any(offset != 0.0F) && sample.w > 0.0F && present(sample) && connected(neighbor);
                return joined ? float4(sign * offset, sign) : float4(0.0F);
            };
            const uint2 next = pixel + axis;
            const float4 forward = metal::all(next < extent) ? delta(next, 1.0F) : float4(0.0F);
            return forward.w > 0.0F ? forward : metal::all(pixel >= axis) ? delta(pixel - axis, -1.0F) : float4(0.0F);
        };
        return {point.xyz, step(uint2(1U, 0U)).xyz, step(uint2(0U, 1U)).xyz};
    };
    return point.w > 0.0F && present(point) ? sampled() : Surface_location{};
}

namespace shading {

static inline auto surface_delta(const metal::texture2d<float, metal::access::read> positions, const uint2 position, const float3 center, const int2 offset) -> float3 {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
    const float4 next = clamped(positions, int2(position) + offset);
    const float4 previous = clamped(positions, int2(position) - offset);
    const float3 forward = next.xyz - center;
    const float3 backward = center - previous.xyz;
    const float2 squared(metal::length_squared(forward), metal::length_squared(backward));
    const float2 span = metal::select(float2(INFINITY), squared, float2(next.w, previous.w) > 0.0F && squared > 0.0F);
    return metal::isfinite(metal::min(span.x, span.y)) ? (span.x <= span.y ? forward : backward) : float3(0.0F);
}

}

#endif
